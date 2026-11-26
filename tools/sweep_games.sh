#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# sweep_games.sh - unattended regression sweep of EVERY game on the SD card.
#
# For each menu entry 0..N-1 this:
#   1. SRAM-loads the bitstream (a ~9 s fast reset; the SPI flash is untouched),
#   2. waits until the "NES SD LOADER" menu is really on screen (OCR of a
#      capture - not a blind sleep),
#   3. presses Down the right number of times (one `press` command per step, so
#      boot_ctrl's ~400 ms auto-repeat can never add or swallow a step),
#   4. captures + OCRs the menu: verifies the highlighted entry is the entry we
#      asked for, and records its name and the size the menu shows for it,
#   5. presses Enter, waits --wait seconds, captures the game screen,
#   6. classifies it as picture / black / error screen / back-at-menu / loading.
#
# The black / not-black decision is measured inside the picture window only (see
# the geometry constants in the Python helper below) and counts non-black pixels
# there: `black` means the window is essentially empty (< 256 non-black pixels
# of 768x672).  It deliberately does NOT use the distinct-colour count of the
# whole 1280x720 frame: that mixes the border colour into the picture evidence,
# and once the borders became pure black (24'h000000, commit 338f67c) a real
# 2-3 colour test ROM landed on the `<= 4 colours => black` rule and was
# misclassified.  The whole-frame colour count is still recorded in the table as
# informational data.
#
# Results are written to /tmp/sweep.md and tools/sweep-results.md; the captures
# go to $outdir (default /tmp/sweep), menu_NN.png + game_NN.png per entry.
#
#   ./tools/sweep_games.sh                  # full sweep (reset before each game)
#   ./tools/sweep_games.sh --discover       # only enumerate the menu, no games
#   ./tools/sweep_games.sh --from 4 --to 4  # a single entry
#   ./tools/sweep_games.sh --wait 8          # games that need longer to boot
#
# Requirements (all present on this rig): a release bitstream in build/game.bit,
# the ESP32-S3 bridge answering tools/espkeys.sh, and the HDMI capture card on
# /dev/video2 (tools/cap.sh).  Re-running is safe; the SPI flash is never
# written, so a power cycle always comes back to the flashed release build.
#
# How the OCR works: osd_text.v draws an 8x8 bitmap font (rtl/osd/font.hex) into
# a 256x240 framebuffer and nes2hdmi_out.sv upscales it to 1280x720 with an
# integer 3x ratio in both axes (256 -> 768 pixels wide, 240 -> 720 lines; the
# top/bottom overscan rows are blanked, the menu only uses rows 16..23 and
# 216..223).  The helper below inverts exactly that mapping, majority-votes each
# framebuffer pixel and matches every 8x8 glyph cell against the font ROM.
# Consequently an 8x8 cell that is not a font glyph - i.e. a real game's
# graphics - decodes as '?', which is also how a game screen is told apart from
# the menu; no OCR library and no guessing is involved.
# -----------------------------------------------------------------------------
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
cd "$ROOT" || exit 1

BIT="${SWEEP_BIT:-build/game.bit}"
OUTDIR="${SWEEP_OUTDIR:-/tmp/sweep}"
BURST=120
GAME_WAIT=6
FROM=0
TO=-1
DISCOVER_ONLY=0
NO_RESET=0
NO_DISCOVER=0
FONT=rtl/osd/font.hex
RESULTS_MD=tools/sweep-results.md
RESULTS_TMP=/tmp/sweep.md
MENU_TITLE="NES SD LOADER"

die() { printf '[sweep] error: %s\n' "$*" >&2; exit 1; }
say() { printf '[sweep] %s\n' "$*" >&2; }

usage() {
    # print the header comment block (line 3 up to its closing separator)
    sed -n '3,/^# -\{10,\}$/p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)     usage 0 ;;
        --outdir)      OUTDIR="${2:?--outdir needs a value}"; shift 2 ;;
        --burst)       BURST="${2:?--burst needs a value}"; shift 2 ;;
        --wait)        GAME_WAIT="${2:?--wait needs a value}"; shift 2 ;;
        --from)        FROM="${2:?--from needs a value}"; shift 2 ;;
        --to)          TO="${2:?--to needs a value}"; shift 2 ;;
        --bit)         BIT="${2:?--bit needs a value}"; shift 2 ;;
        --discover)    DISCOVER_ONLY=1; shift ;;
        --no-reset)    NO_RESET=1; shift ;;
        --no-discover) NO_DISCOVER=1; shift ;;
        *)             die "unknown option '$1' (try --help)" ;;
    esac
done

[ -f "$BIT" ]           || die "no bitstream '$BIT' (build it first)"
[ -f "$FONT" ]          || die "no font '$FONT'"
[ -x tools/espkeys.sh ] || die "tools/espkeys.sh missing"
[ -x tools/cap.sh ]     || die "tools/cap.sh missing"
mkdir -p "$OUTDIR" || die "cannot create $OUTDIR"
OUTDIR="$(cd "$OUTDIR" && pwd)"

# ---------------------------------------------------------------------------
# Python helper, written into $OUTDIR at start-up so this tool stays one file.
#   menuocr.py <png> <font>          OCR a capture -> JSON
#   menuocr.py --colours <png>       distinct colour count only (whole frame)
#   menuocr.py --nonblack <png>      non-black pixel count inside the picture window
#   menuocr.py --merge <windows.jsonl> <out.tsv>   merge scanned menu windows
# ---------------------------------------------------------------------------
PY_HELPER="$OUTDIR/menuocr.py"
cat > "$PY_HELPER" <<'PYEOF'
import json
import os
import sys

import numpy as np
from PIL import Image

# Geometry of the video window, which must match the localparams of the same
# name in rtl/video/nes2hdmi_out.sv (RES_720P branch) - if the upscaler geometry
# changes, change these too or the sampled boxes land on the borders:
#   XSTART   = left edge of the picture window in the 1280-wide raster
#   XWIN     = SRC_W * output scale  (width of the picture window)
#   Y_OFFSET = first source row shown   (0 = all 240 rows, 8 = the -DFULL224 map)
#   SRC_H    = source rows that the vertical accumulator maps to FRAMEH lines
#   Y_TOP/Y_BOT = first/last+1 output line that carries picture, not border
# Current default build: 768x672 picture at exactly 3x in both axes, 256 px
# black pillars either side and 24 black lines top/bottom.
FBW = 256
XSTART = int(os.environ.get('MENU_XSTART', 256))
XWIN = int(os.environ.get('MENU_XWIN', 768))
Y_OFFSET = int(os.environ.get('MENU_Y_OFFSET', 0))
FRAMEH = 720
SRC_H = int(os.environ.get('MENU_SRC_H', 240))
# Default build: source rows 0..7 and 232..239 are blanked at scanout
# (BLANK_LO/BLANK_HI in the RTL), so picture lines are 8*3 .. 232*3 = 24..695.
# With -DFULL224 (Y_OFFSET=8, SRC_H=224) the whole 720 lines are picture, so the
# overrides below are what a sweep of that build should use.
Y_TOP = int(os.environ.get('MENU_Y_TOP', 24))
Y_BOT = int(os.environ.get('MENU_Y_BOT', 696))

# A window pixel counts as "non-black" when its brightest channel is above this.
# The border decodes as exactly (0,0,0) in every capture measured so far (0
# non-black pixels across the pillars/letterbox of all 31 entries), so the margin
# is only insurance against a capture path with a black-level offset.
NONBLACK_MIN = 8


def glyph_index(c):
    c = c.upper()
    if 'A' <= c <= 'Z':
        return ord(c) - 0x40
    if '0' <= c <= '9':
        return 27 + (ord(c) - 0x30)
    return {'.': 37, '/': 38, '-': 39, '>': 40, '_': 41, '+': 42}.get(c, 0)


def load_font(path):
    rows = [l.strip() for l in open(path) if l.strip()]
    assert len(rows) == 512, "font.hex must hold 64 glyphs x 8 rows"
    g = {}
    for c in "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789./->_+":
        g[tuple(int(rows[glyph_index(c) * 8 + r], 2) for r in range(8))] = c
    g[tuple([0] * 8)] = ' '      # space, and any byte without a glyph
    return g


class Menu:
    def __init__(self, path, fontpath):
        a = np.array(Image.open(path).convert('RGB')).astype(int)
        assert a.shape[:2] == (720, 1280), a.shape
        self.lum = a.sum(axis=2)     # white (765) and the red row (166) both > 120
        self.glyphs = load_font(fontpath)

    def on(self, fx, fy):
        """Is framebuffer pixel (fx,fy) text?  Majority vote over the screen box
        the fractional upscaler maps it to, so a 1-pixel rounding drift in the
        capture cannot flip a glyph row."""
        x0 = XSTART + fx * XWIN / FBW
        x1 = XSTART + (fx + 1) * XWIN / FBW
        y0 = (fy - Y_OFFSET) * FRAMEH / SRC_H
        y1 = (fy - Y_OFFSET + 1) * FRAMEH / SRC_H
        xs = range(int(np.floor(x0)), max(int(np.ceil(x1)), int(np.floor(x0)) + 1))
        ys = range(int(np.floor(y0)), max(int(np.ceil(y1)), int(np.floor(y0)) + 1))
        v = [self.lum[y, x] for y in ys for x in xs]
        return sum(1 for t in v if t > 120) * 2 > len(v)

    def cell(self, gx, fy0):
        pat = tuple(sum((1 << (7 - c)) for c in range(8) if self.on(gx * 8 + c, fy0 + r))
                    for r in range(8))
        return self.glyphs.get(pat, '?')

    def text(self, gx, fy0, n):
        return ''.join(self.cell(gx + i, fy0) for i in range(n))


def merge_windows(path, out_path):
    """Merge overlapping menu scans into one indexed list.

    Every scan is the 16 visible rows; scrolling by 16 makes consecutive windows
    overlap by 15 names, which is enough to align them unambiguously (8.3 names
    on one card are unique)."""
    scans = [json.loads(l) for l in open(path) if l.strip()]
    merged = []           # [(name, size)]
    for win in scans:
        win = [(r['name'], r['size']) for r in win if r['name']]
        if not win:
            continue
        if not merged:
            merged = list(win)
            continue
        names = [n for n, _ in merged]
        first = win[0][0]
        if first in names:
            pos = len(names) - 1 - names[::-1].index(first)   # last occurrence
        else:
            pos = len(merged)
        for k, item in enumerate(win):
            if pos + k < len(merged):
                merged[pos + k] = item
            else:
                merged.append(item)
    with open(out_path, 'w') as f:
        for i, (n, s) in enumerate(merged):
            f.write(f"{i}\t{n}\t{s}\n")
    return len(merged)


def window_nonblack(path):
    """Non-black pixels inside the picture window (borders excluded).

    Everything outside the window is border, so it can never contribute picture
    evidence; everything inside is upscaled NES output.  A blank / hung cart
    leaves this window empty, a real picture - even a 2-3 colour test ROM -
    paints at least hundreds of pixels."""
    a = np.array(Image.open(path).convert('RGB')).astype(int)
    assert a.shape[:2] == (FRAMEH, 1280), a.shape
    w = a[Y_TOP:Y_BOT, XSTART:XSTART + XWIN]
    return int((w.max(axis=2) > NONBLACK_MIN).sum())


if __name__ == '__main__':
    if sys.argv[1] == '--colours':
        im = Image.open(sys.argv[2]).convert('RGB')
        print(len(im.getcolors(1 << 22) or []))
    elif sys.argv[1] == '--nonblack':
        print(window_nonblack(sys.argv[2]))
    elif sys.argv[1] == '--merge':
        print(merge_windows(sys.argv[2], sys.argv[3]))
    else:
        m = Menu(sys.argv[1], sys.argv[2])
        out = {'title': m.text(1, 16, 16).rstrip(),
               'footer': m.text(1, 216, 16).rstrip(),
               'rows': []}
        for i in range(16):
            y = 40 + 10 * i
            out['rows'].append({'sel': m.cell(1, y) == '>',
                                'name': m.text(2, y, 16).rstrip(),
                                'size': m.text(27, y, 5).strip()})
        print(json.dumps(out))
PYEOF

ocr()         { python3 "$PY_HELPER" "$1" "$FONT" 2>/dev/null; }
ocr_colours() { python3 "$PY_HELPER" --colours "$1" 2>/dev/null; }
ocr_nonblack(){ python3 "$PY_HELPER" --nonblack "$1" 2>/dev/null; }
jget()        { python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }

cap() { # cap <png> [burst] -> 0 if a capture was written
    local png="$1" b="${2:-$BURST}"
    ./tools/cap.sh "$png" "$b" >/dev/null 2>&1
    [ -s "$png" ]
}

reset_board() {
    say "SRAM-loading $BIT (fast reset, ~9 s)"
    nix develop --command bash -c "cd '$ROOT' && openFPGALoader -c ch347f_jtag -b colorlight-i9+ '$BIT'" \
        >/tmp/sweep_program.log 2>&1
}

wait_menu() {
    local tries="${1:-12}" tmp="$OUTDIR/_wait.png" i d
    for ((i = 0; i < tries; i++)); do
        if cap "$tmp" && d=$(ocr "$tmp") && [ -n "$d" ]; then
            if [ "$(printf '%s' "$d" | jget "d['title']")" = "$MENU_TITLE" ]; then
                return 0
            fi
        fi
        sleep 1
    done
    return 1
}

# One Down press per menu step.  A `press` asserts for ~60 ms plus the firmware's
# ack handshake, far below boot_ctrl's OD_DELAY_MS = 400 ms auto-repeat delay,
# and each step is a separate command, so steps are neither lost nor doubled.
press_downs() {
    local n="$1" i
    for ((i = 0; i < n; i++)); do
        ./tools/espkeys.sh press down 60 >/dev/null || return 1
    done
}

# ---------------------------------------------------------------------------
# Menu discovery: scroll to the bottom, OCR each window, merge by overlap.
# -> writes $OUTDIR/menu.tsv  ("idx<TAB>name<TAB>size") and prints its length
# ---------------------------------------------------------------------------
discover_menu() {
    local tmp="$OUTDIR/_scan.png" wins="$OUTDIR/_windows.jsonl" batch=16
    local pressed=0 prev="" names d
    : > "$wins"

    if ! cap "$tmp"; then say "capture failed"; return 1; fi
    d=$(ocr "$tmp")
    if [ -z "$d" ] || [ "$(printf '%s' "$d" | jget "d['title']")" != "$MENU_TITLE" ]; then
        say "no menu on screen - cannot discover the list"; return 1
    fi
    printf '%s' "$d" | jget "json.dumps(d['rows'])" >> "$wins"
    prev=$(printf '%s' "$d" | jget "';'.join(r['name'] for r in d['rows'] if r['name'])")

    while :; do
        press_downs "$batch" || return 1
        pressed=$((pressed + batch))
        if ! cap "$tmp"; then say "capture failed"; return 1; fi
        d=$(ocr "$tmp")
        printf '%s' "$d" | jget "json.dumps(d['rows'])" >> "$wins"
        names=$(printf '%s' "$d" | jget "';'.join(r['name'] for r in d['rows'] if r['name'])")
        if [ "$names" = "$prev" ]; then
            say "menu bottom reached after $pressed Downs - $(python3 "$PY_HELPER" --merge "$wins" "$OUTDIR/menu.tsv") entries"
            return 0
        fi
        prev="$names"
        if [ "$pressed" -ge 192 ]; then
            say "WARNING: 192 Downs and still scrolling; stopping discovery"
            python3 "$PY_HELPER" --merge "$wins" "$OUTDIR/menu.tsv" >/dev/null
            return 0
        fi
    done
}

# ---------------------------------------------------------------------------
# One game: reset -> menu -> select index -> Enter -> capture -> verdict
# ---------------------------------------------------------------------------
sweep_one() {
    local idx="$1" want_name="$2" want_size="$3"
    local mpng; mpng=$(printf '%s/menu_%02d.png' "$OUTDIR" "$idx")
    local gpng; gpng=$(printf '%s/game_%02d.png' "$OUTDIR" "$idx")
    local d got_name="" got_size="" colours nonblack verdict detail=""

    if [ "$NO_RESET" -eq 0 ]; then
        reset_board || { echo "program-failed"; return; }
        wait_menu || { echo "no-menu"; return; }
    fi
    if ! press_downs "$idx"; then echo "press-failed"; return; fi
    if ! cap "$mpng"; then echo "capture-failed"; return; fi
    d=$(ocr "$mpng")
    if [ -n "$d" ]; then
        got_name=$(printf '%s' "$d" | jget "next((r['name'] for r in d['rows'] if r['sel']), '')")
        got_size=$(printf '%s' "$d" | jget "next((r['size'] for r in d['rows'] if r['sel']), '')")
    fi
    [ -z "$want_name" ] && want_name="$got_name"
    [ -z "$want_size" ] && want_size="$got_size"
    [ "$got_name" != "$want_name" ] && detail+="selection mismatch (menu showed '$got_name'); "

    ./tools/espkeys.sh press enter 150 >/dev/null || detail+="enter failed; "
    sleep "$GAME_WAIT"
    if ! cap "$gpng"; then echo "capture-failed"; return; fi
    colours=$(ocr_colours "$gpng")
    nonblack=$(ocr_nonblack "$gpng")
    d=$(ocr "$gpng")
    local gtitle gfoot
    gtitle=$(printf '%s' "$d" | jget "d['title']" 2>/dev/null)
    gfoot=$(printf '%s' "$d" | jget "d['footer']" 2>/dev/null)

    # Verdict rules.  `black` is decided inside the 768x672 picture window only
    # (x in [XSTART, XSTART+XWIN), y in [Y_TOP, Y_BOT)), never by the distinct
    # colour count of the whole 1280x720 frame: the borders are part of the frame
    # but are not picture, and with the pure black borders (24'h000000, 338f67c)
    # a real 2-3 colour test ROM (entries 11/29/30) produced a 3-colour frame and
    # was called black by the old "<= 4 colours => black" rule.
    #
    # Threshold: fewer than 256 non-black pixels in the 516096-pixel window
    # (0.05 %).  Justification from measurements (all 31 captures of the
    # 2026-11-26 run): a genuinely empty screen has 0 non-black pixels (entry 17,
    # and the pillars/letterbox decode as exactly 0 in every capture), while the
    # smallest real picture in the sweep is 621 (entries 29/30); 256 is also
    # below half of one 8x8 NES tile at 3x (24x24 = 576 px), i.e. any screen with
    # even one tile of content clears it.  Non-black = brightest channel > 8, see
    # NONBLACK_MIN in the helper.  Everything else is classed from the OCR, so
    # error screens / menu / loading behaviour is unchanged.
    if [ "${nonblack:-0}" -lt 256 ]; then
        verdict="black"
    elif [ "$gtitle" = "$MENU_TITLE" ]; then
        case "$gfoot" in
            "CARD ERROR")      verdict="error screen" ;;
            "LOADING...")      verdict="stuck loading" ;;
            "BOOT SD...")      verdict="still booting" ;;
            "UP/DOWN + ENTER") verdict="back at menu" ;;
            *)                 verdict="menu-like" ;;
        esac
    else
        verdict="picture"
    fi
    printf '%d\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$idx" "$want_name" "${want_size:-?}" "$colours" "$nonblack" "$verdict" "$detail"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
say "output dir: $OUTDIR"
./tools/espkeys.sh ping >/dev/null || die "ESP32 bridge not answering (tools/espkeys.sh ping)"
./tools/espkeys.sh hid off >/dev/null 2>&1
./tools/espkeys.sh clear  >/dev/null 2>&1

MENU_TSV="$OUTDIR/menu.tsv"
if [ "$NO_DISCOVER" -eq 0 ] || [ ! -s "$MENU_TSV" ]; then
    say "discovering the menu list (this scrolls to the bottom once)"
    [ "$NO_RESET" -eq 0 ] && { reset_board || die "programming failed"; wait_menu || die "menu never appeared"; }
    discover_menu || die "menu discovery failed"
fi
[ -s "$MENU_TSV" ] || die "empty menu list"
N=$(wc -l < "$MENU_TSV")
say "card lists $N games"
cat "$MENU_TSV" | sed 's/\t/ | /g' | sed 's/^/    /'

if [ "$DISCOVER_ONLY" -eq 1 ]; then
    say "--discover only: stopping here"
    exit 0
fi

[ "$TO" -lt 0 ] && TO=$((N - 1))
[ "$FROM" -gt "$TO" ] && die "--from $FROM > --to $TO"

RAW="$OUTDIR/results.tsv"
: > "$RAW"
STARTED=$(date +%s)
for ((idx = FROM; idx <= TO; idx++)); do
    want_name=$(awk -F'\t' -v i="$idx" '$1 == i {print $2}' "$MENU_TSV")
    want_size=$(awk -F'\t' -v i="$idx" '$1 == i {print $3}' "$MENU_TSV")
    say "=== [$((idx + 1))/$N] index $idx: $want_name ${want_size:-?} ==="
    row=$(sweep_one "$idx" "$want_name" "$want_size")
    printf '%s\n' "$row" | tee -a "$RAW"
    say "    -> $row"
done
ELAPSED=$(( $(date +%s) - STARTED ))

# ---- write the markdown tables ---------------------------------------------
python3 - "$RAW" "$RESULTS_TMP" "$RESULTS_MD" "$N" "$ELAPSED" "$(md5sum "$BIT" | cut -d' ' -f1)" <<'PYEOF'
import sys

raw, out_tmp, out_md, n, elapsed, bit_md5 = sys.argv[1:7]
rows = []
for line in open(raw):
    line = line.rstrip("\n")
    if not line:
        continue
    f = line.split("\t")
    if len(f) < 6:
        continue
    rows.append(dict(idx=int(f[0]), name=f[1], size=f[2], colours=f[3],
                     nonblack=f[4], verdict=f[5], detail=(f[6] if len(f) > 6 else "")))

kinds = {}
for r in rows:
    kinds[r['verdict']] = kinds.get(r['verdict'], 0) + 1

lines = []
lines.append("# NES SD loader game sweep")
lines.append("")
lines.append(f"- bitstream: `build/game.bit` md5 `{bit_md5}` (release build)")
lines.append(f"- menu entries on the card: **{n}**")
lines.append(f"- swept: {len(rows)} entries in {int(elapsed) // 60} min {int(elapsed) % 60} s")
lines.append("- probe: SRAM-load (reset) -> menu -> Down x index -> Enter -> "
             "wait -> capture -> verdict")
lines.append("- verdict rule: `black` = fewer than 256 non-black pixels in the "
             "768x672 picture window (x 256..1023, y 24..695); otherwise the "
             "menu OCR decides error screen / loading / back-at-menu / picture")
lines.append("- verdicts: " + ", ".join(f"{k}: {v}" for k, v in sorted(kinds.items())))
lines.append("")
lines.append("| # | game (menu name) | size | distinct colours (whole frame) | "
             "non-black px (picture window) | verdict | notes |")
lines.append("| --- | --- | --- | --- | --- | --- | --- |")
for r in rows:
    lines.append(f"| {r['idx']} | {r['name']} | {r['size']} | {r['colours']} | "
                 f"{r['nonblack']} | {r['verdict']} | {r['detail'].strip()} |")
text = "\n".join(lines) + "\n"
open(out_tmp, "w").write(text)
open(out_md, "w").write(text)
print(f"[sweep] wrote {out_tmp} and {out_md}")
PYEOF

# Leave the bridge the way a human expects to find it.
./tools/espkeys.sh clear >/dev/null 2>&1
./tools/espkeys.sh hid on >/dev/null 2>&1
say "done in $((ELAPSED / 60)) min $((ELAPSED % 60)) s - results in $RESULTS_TMP and $RESULTS_MD"
