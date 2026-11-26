#!/usr/bin/env python3
"""tear_check.py - find the horizontal frame-tear seam in a burst of captures.

Background
----------
The NES core renders at ~60.54 Hz while the HDMI raster runs at
75.000 MHz / (1650 x 750) = 60.606 Hz.  With a single framebuffer the PPU write
pointer therefore drifts through the output frame, so most output frames show the
top part of one source frame and the bottom part of the next one.  The boundary
is a horizontal row where the picture changes discontinuously: the tear line that
is visible on a monitor whenever something moves.

A fixed (multi-buffered) framebuffer shows one complete source frame at a time.
The only remaining artefact is that one source frame is repeated every drift
cycle (~0.1 % of frames), which is invisible as a seam.

Method (per frame)
------------------
The picture window (pillarbox cropped) is turned into luma, then for every
output row y the vertical-neighbour difference

    d(y) = mean_x |L(y, x) - L(y-1, x)|

is computed and smoothed over 4 rows (one NES source row covers ~3.2 output rows
at 720p, so a seam is a 3-4 row band).  A tear makes one band of the picture jump
to a different point in time, so d spikes there.  Ordinary picture edges also
spike, so d is compared against two baselines:

    T(y) = median over the whole burst of d(y)     (suppresses static edges)
    S(y) = median of d in the +/-WIN rows around y (suppresses local texture)

    score(y) = d(y) / max(T(y), S(y), floor)

and the seam is the row with the largest score.

Trajectory (the real discriminator)
-----------------------------------
The seam row moves by one framebuffer row per ~6.2 output frames when the two
rasters drift, i.e. a whole screen height per drift cycle.  A tear therefore
shows up as a *coherent* row-to-row drift across a burst, while noise picks
random rows.  The tool unwraps the seam rows modulo the frame height, fits a
straight line and reports the slope plus the fraction of steps that agree with
the median step.  Verdict:

    coherent drift  ->  tear line present (seam sweeps the picture)
    no coherence    ->  no tear (only isolated noise / scene edges)

usage:
    tools/tear_check.py DIR_OR_GLOB [...] [options]

options:
    --xstart N --xstop N   picture window (default: auto from image width)
    --threshold F          score above which a row counts as a seam (1.6)
    --win N                local-baseline half window in rows (16)
    --csv PATH             also write the per-frame table as CSV
    --min-seam F           min fraction of frames that must show a seam (0.3)

exit code 0 = no coherent tear, 1 = coherent tear (usable in scripts/tests)
"""

import argparse
import glob
import os
import sys

import numpy as np
from PIL import Image

SMOOTH = 4          # output rows per NES source row at 720p (exactly 3 now,
                    # 4 with the old 3.214x fractional vertical map)
DUP_EPS = 0.01      # mean |diff| below which a frame is a duplicate (card not
                    # streaming yet / frozen) and is dropped from the statistics


def picture_window(w, h, xstart, xstop):
    """Default picture window: the 720p build pillarboxes x=256..1023.

    The 256x240 NES raster is scaled into that 768-wide window at exactly 3x
    (rtl/video/nes2hdmi_out.sv: XSTART=256, XWIN=768); the 256 px black pillar
    border either side is cropped so it cannot pollute the statistics.  The
    24-line black letterbox bars top and bottom are left in on purpose: they are
    uniform, so their row-to-row difference is 0 and they can never win the seam
    score.
    """
    if xstart is None or xstop is None:
        if w >= 1000:                      # 1280x720: 768 of 1280 used, centred
            return (w - 768) // 2, (w + 768) // 2
        return 0, w                        # 640x480: full width
    return xstart, xstop


def load_frames(paths, xs, xe):
    """Return (list of name, luma) with duplicate/blank frames removed."""
    out = []
    prev = None
    for p in paths:
        a = np.asarray(Image.open(p).convert("RGB"), dtype=np.float32)[:, xs:xe]
        if prev is not None and np.abs(a - prev).mean() < DUP_EPS:
            prev = a
            continue                        # same picture again: not a new frame
        prev = a
        if a.mean() < 1.0:                  # blanked frame (sink not locked yet)
            continue
        out.append((os.path.basename(p), a.mean(axis=2)))
    return out


def row_diff(luma):
    d = np.abs(np.diff(luma, axis=0)).mean(axis=1)
    k = np.ones(SMOOTH) / SMOOTH
    return np.convolve(d, k, mode="same")


def analyse(frames, win, threshold):
    D = np.array([row_diff(L) for _, L in frames])
    n, h = D.shape
    T = np.median(D, axis=0)                 # per-row temporal baseline
    rows = []
    for i in range(n):
        d = D[i]
        pad = np.pad(d, win, mode="edge")
        S = np.array([np.median(pad[j:j + 2 * win + 1]) for j in range(h)])
        A = d / np.maximum(np.maximum(T, S), 1.0)
        j = int(np.argmax(A))
        rows.append({
            "file": frames[i][0],
            "seam_row": j,
            "row_pct": 100.0 * j / h,
            "score": float(A[j]),
            "abs_diff": float(d[j]),
            "base_t": float(T[j]),
            "base_s": float(S[j]),
            "n_rows": h,
            "seam": bool(A[j] >= threshold),
        })
    return rows


def trajectory(rows, min_seam):
    """Unwrap the seam rows modulo frame height and measure drift coherence."""
    seam = [r for r in rows if r["seam"]]
    if len(seam) < max(3, int(np.ceil(min_seam * len(rows)))):
        return None
    h = seam[0]["n_rows"]
    y = np.array([r["seam_row"] for r in seam], dtype=float)
    # a step larger than a quarter frame in magnitude is a wrap of the sweep
    un = [y[0]]
    for k in range(1, len(y)):
        step = y[k] - y[k - 1]
        if abs(step) > h / 4:
            step = step - h if step > 0 else step + h
        un.append(un[-1] + step)
    un = np.array(un)
    x = np.arange(len(un), dtype=float)
    steps = np.diff(un)
    med = float(np.median(steps))
    coherent = float(np.mean(np.abs(steps - med) <= 3.0)) if steps.size else 0.0
    slope, icpt = np.polyfit(x, un, 1) if len(un) > 1 else (0.0, 0.0)
    pred = slope * x + icpt
    resid = float(np.sqrt(np.mean((un - pred) ** 2)))
    tot = float(un[-1] - un[0])
    return {
        "n_seam": len(seam),
        "slope": float(slope),
        "median_step": med,
        "coherent": coherent,
        "resid": resid,
        "travel": tot,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("paths", nargs="+")
    ap.add_argument("--xstart", type=int, default=None)
    ap.add_argument("--xstop", type=int, default=None)
    ap.add_argument("--threshold", type=float, default=1.6)
    ap.add_argument("--win", type=int, default=16)
    ap.add_argument("--min-seam", type=float, default=0.3)
    ap.add_argument("--csv", default=None)
    ap.add_argument("-q", "--quiet", action="store_true")
    args = ap.parse_args()

    files = []
    for p in args.paths:
        if os.path.isdir(p):
            files += sorted(glob.glob(os.path.join(p, "*.png")))
        else:
            g = sorted(glob.glob(p))
            files += g if g else [p]
    if not files:
        raise SystemExit("tear_check: no input frames")

    im = Image.open(files[0])
    xs, xe = picture_window(im.size[0], im.size[1], args.xstart, args.xstop)
    frames = load_frames(files, xs, xe)
    if len(frames) < 4:
        raise SystemExit(f"tear_check: only {len(frames)} usable frames")

    rows = analyse(frames, args.win, args.threshold)

    print(f"# tear_check: {len(files)} files, {len(frames)} usable frames, "
          f"window x={xs}..{xe}, threshold {args.threshold}")
    if not args.quiet:
        print(f"{'frame':>12}  {'seam':>5}  {'row%':>6}  {'score':>6}  "
              f"{'d':>7}  {'baseT':>7}  {'baseS':>7}  verdict")
        for r in rows:
            print(f"{r['file']:>12}  {r['seam_row']:5d}  {r['row_pct']:5.1f}%  "
                  f"{r['score']:6.2f}  {r['abs_diff']:7.1f}  {r['base_t']:7.2f}  "
                  f"{r['base_s']:7.2f}  {'SEAM' if r['seam'] else '-'}")

    n_seam = sum(r["seam"] for r in rows)
    print(f"\nframes with a seam: {n_seam}/{len(rows)}"
          f" ({100.0 * n_seam / len(rows):.0f}%)")

    tr = trajectory(rows, args.min_seam)
    if tr is None:
        print("trajectory: too few seam frames to fit")
        verdict_tear = False
    else:
        print(f"trajectory over {tr['n_seam']} seam frames: "
              f"median step {tr['median_step']:+.2f} rows/frame, "
              f"slope {tr['slope']:+.2f}, "
              f"coherent steps {100.0 * tr['coherent']:.0f}%, "
              f"fit residual {tr['resid']:.1f} rows, "
              f"travel {tr['travel']:+.0f} rows")
        verdict_tear = (tr["coherent"] >= 0.6 and abs(tr["median_step"]) >= 2.0)
        if verdict_tear:
            print("VERDICT: TEAR - a seam is present and its row drifts "
                  "coherently across the burst (two source frames on screen).")
        else:
            print("VERDICT: no coherent tear - any seam rows are isolated noise.")

    if args.csv:
        with open(args.csv, "w") as fh:
            fh.write("frame,seam_row,row_pct,score,abs_diff,base_t,base_s,seam\n")
            for r in rows:
                fh.write(f"{r['file']},{r['seam_row']},{r['row_pct']:.2f},"
                         f"{r['score']:.3f},{r['abs_diff']:.3f},"
                         f"{r['base_t']:.3f},{r['base_s']:.3f},"
                         f"{int(r['seam'])}\n")
        print(f"wrote {args.csv}")
    return 1 if verdict_tear else 0


if __name__ == "__main__":
    sys.exit(main())
