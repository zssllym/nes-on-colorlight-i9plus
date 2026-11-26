// -----------------------------------------------------------------------------
// sim_main.cpp - headless Verilator testbench for the vendored NESTang NES core.
//
// Toggles the 21.477272 MHz master clock, lets the ROM loader fill the
// behavioural SDRAM model, then reconstructs 256x240 frames by sampling the
// PPU's `color` output at (scanline, cycle) and writes them as binary PPM (P6)
// files using the NES 2C02 palette from ref/nestang/src/nes2hdmi.sv.
//
// Every frame gets an FNV-1a checksum over its palette indices so frames from
// different runs / builds / ROMs can be compared exactly.
//
// Build with the Makefile; see README.md for usage.
// -----------------------------------------------------------------------------
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <cerrno>
#include <string>
#include <vector>
#include <chrono>
#include <sys/stat.h>

#include "Vsim_top.h"
#include "verilated.h"

#ifdef TRACE_VCD
#include "verilated_vcd_c.h"
#endif

#include "nes_palette.h"

// ---------------------------------------------------------------------------
// NES video geometry
// ---------------------------------------------------------------------------
static const int H_RES = 256;
static const int V_RES = 240;
static const int FRAME_PIXELS = H_RES * V_RES;

// SDRAM byte address of cart RAM / $6000-$7FFF for the MMC1/MMC0-style mappers
// (prg_ram = {9'b11_1100_000, prg_ain[12:0]}, see mappers/MMC1.sv).
static const uint32_t CART_RAM_ADDR = 0x3C0000;

// ---------------------------------------------------------------------------
// Options
// ---------------------------------------------------------------------------
struct PressEvent {
    long long frame;
    uint8_t   mask;
};

static long long  opt_max_cycles   = 8000000LL;  // master clock cycles (~22 frames)
static long long  opt_max_frames   = 0;          // stop after N captured frames (0 = no limit)
static long long  opt_skip_frames  = 0;          // frames to run before capturing
static std::string opt_outdir      = "frames";
static bool       opt_write_ppm    = true;
static bool       opt_verbose      = false;      // per-frame one-liner
static bool       opt_dump_cartram = false;      // dump $6000 text buffer each 10th frame
static bool       opt_quiet        = false;
static std::vector<PressEvent> opt_press;
static uint8_t    opt_idle_buttons = 0x00;

#ifdef TRACE_VCD
static bool       opt_trace        = false;
static long long  opt_trace_start  = 0;
static long long  opt_trace_len    = 2000000;
static VerilatedVcdC *g_trace      = nullptr;
#endif

static void usage(const char *argv0) {
    printf(
"Usage: %s [options]\n"
"  -c <n>        max master-clock cycles to simulate (default %lld)\n"
"  -n <n>        stop after n captured frames (0 = only limited by -c)\n"
"  -s <n>        skip n frames before capturing (default 0)\n"
"  -o <dir>      output directory for frame_NNNN.ppm (default frames)\n"
"  -p            print a line per captured frame\n"
"  -q            quiet: no progress lines\n"
"  -b <mask>     idle joypad1 buttons, hex (default 0); bit=1 = pressed:\n"
"                bit0=A bit1=B bit2=Select bit3=Start bit4=Up bit5=Down\n"
"                bit6=Left bit7=Right\n"
"  -P <frame>:<mask>  press buttons <mask> starting at frame <frame>\n"
"                     (may be repeated; frames are sim frames incl. skipped)\n"
"  --cartram     dump the $6000 test-output text buffer every 10th frame\n"
"  --no-ppm      do not write PPM files (checksums only; much faster)\n"
"  --peak <addr>:<len>  hex+ascii dump of SDRAM bytes (default: none)\n"
"  -h            this help\n", argv0, opt_max_cycles);
}

// ---------------------------------------------------------------------------
// Frame buffer
// ---------------------------------------------------------------------------
static uint8_t  g_idx[FRAME_PIXELS];      // palette index per pixel (0 for never-written)
static bool     g_seen[FRAME_PIXELS];     // pixel written this frame?
static int      g_written = 0;            // number of pixels written this frame

static uint64_t fnv1a(const uint8_t *p, size_t n) {
    uint64_t h = 1469598103934665603ULL;
    for (size_t i = 0; i < n; i++) {
        h ^= p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static bool mkdir_p(const std::string &path) {
    if (path.empty()) return false;
    std::string cur;
    for (size_t i = 0; i < path.size(); i++) {
        cur += path[i];
        if (path[i] == '/' || i + 1 == path.size()) {
            if (cur == "/" || cur.empty()) continue;
            if (mkdir(cur.c_str(), 0755) != 0 && errno != EEXIST)
                return false;
        }
    }
    return true;
}

static void write_ppm(const std::string &path) {
    FILE *f = fopen(path.c_str(), "wb");
    if (!f) {
        fprintf(stderr, "error: cannot write %s: %s\n", path.c_str(), strerror(errno));
        return;
    }
    fprintf(f, "P6\n%d %d\n255\n", H_RES, V_RES);
    std::vector<uint8_t> rgb(FRAME_PIXELS * 3);
    for (int i = 0; i < FRAME_PIXELS; i++) {
        uint8_t ci = g_idx[i];
        uint32_t c = (ci < 64) ? NES_PALETTE[ci] : 0x000000u;
        rgb[i * 3 + 0] = (c >> 16) & 0xff;
        rgb[i * 3 + 1] = (c >>  8) & 0xff;
        rgb[i * 3 + 2] =  c        & 0xff;
    }
    fwrite(rgb.data(), 1, rgb.size(), f);
    fclose(f);
}

// ---------------------------------------------------------------------------
// SDRAM peek helpers
// ---------------------------------------------------------------------------
static void peek_dump(Vsim_top *top, uint32_t addr, uint32_t len) {
    printf("  peek %06x-%06x:\n", addr, addr + len - 1);
    for (uint32_t base = 0; base < len; base += 16) {
        char line[128];
        int n = 0;
        n += snprintf(line + n, sizeof(line) - n, "    %06x: ", addr + base);
        char ascii[17];
        for (uint32_t i = 0; i < 16 && base + i < len; i++) {
            top->dbg_addr = addr + base + i;
            top->eval();
            uint8_t v = top->dbg_dout & 0xff;
            n += snprintf(line + n, sizeof(line) - n, "%02x ", v);
            ascii[i] = (v >= 0x20 && v < 0x7f) ? (char)v : '.';
        }
        ascii[16] = 0;
        printf("%s |%s|\n", line, ascii);
    }
}

// blargg's test ROMs write a progress/result string at $6000; print it compactly
static void cartram_text(Vsim_top *top, uint32_t addr, int len) {
    char buf[256];
    int n = 0;
    for (int i = 0; i < len; i++) {
        top->dbg_addr = addr + i;
        top->eval();
        uint8_t v = top->dbg_dout & 0xff;
        if (n < (int)sizeof(buf) - 1) {
            buf[n++] = (v >= 0x20 && v < 0x7f) ? (char)v : '.';
        }
    }
    buf[n] = 0;
    // trim trailing filler
    while (n > 0 && (buf[n-1] == '.' || buf[n-1] == ' ')) buf[--n] = 0;
    printf("  $6000: \"%s\"\n", buf);
}

// ---------------------------------------------------------------------------
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);

    uint32_t peek_addr = 0, peek_len = 0;

    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        auto need = [&](const char *opt) -> const char * {
            if (i + 1 >= argc) {
                fprintf(stderr, "error: %s needs an argument\n", opt);
                exit(2);
            }
            return argv[++i];
        };
        if (!strcmp(a, "-c"))            opt_max_cycles = strtoll(need("-c"), nullptr, 0);
        else if (!strcmp(a, "-n"))       opt_max_frames = strtoll(need("-n"), nullptr, 0);
        else if (!strcmp(a, "-s"))       opt_skip_frames = strtoll(need("-s"), nullptr, 0);
        else if (!strcmp(a, "-o"))       opt_outdir = need("-o");
        else if (!strcmp(a, "-p"))       opt_verbose = true;
        else if (!strcmp(a, "-q"))       opt_quiet = true;
        else if (!strcmp(a, "-b"))       opt_idle_buttons = (uint8_t)strtoul(need("-b"), nullptr, 0);
        else if (!strcmp(a, "-P")) {
            const char *v = need("-P");
            char *end = nullptr;
            long long fr = strtoll(v, &end, 0);
            if (!end || (*end != ':' && *end != '=')) {
                fprintf(stderr, "error: -P expects <frame>:<mask>\n");
                exit(2);
            }
            PressEvent e;
            e.frame = fr;
            e.mask  = (uint8_t)strtoul(end + 1, nullptr, 0);
            opt_press.push_back(e);
        }
        else if (!strcmp(a, "--cartram")) opt_dump_cartram = true;
        else if (!strcmp(a, "--no-ppm"))  opt_write_ppm = false;
        else if (!strcmp(a, "--peak")) {
            const char *v = need("--peak");
            char *end = nullptr;
            peek_addr = (uint32_t)strtoul(v, &end, 16);
            peek_len  = (end && *end) ? (uint32_t)strtoul(end + 1, nullptr, 0) : 0;
        }
#ifdef TRACE_VCD
        else if (!strcmp(a, "-t"))        opt_trace = true;
        else if (!strcmp(a, "-T"))        opt_trace_start = strtoll(need("-T"), nullptr, 0);
        else if (!strcmp(a, "-L"))        opt_trace_len = strtoll(need("-L"), nullptr, 0);
#endif
        else if (!strcmp(a, "-h") || !strcmp(a, "--help")) { usage(argv[0]); return 0; }
        else {
            // Unrecognised options may be Verilator plusargs (+rom=..., etc.)
            if (a[0] != '+') { fprintf(stderr, "unknown option: %s\n", a); usage(argv[0]); return 2; }
        }
    }

    if (opt_write_ppm && !mkdir_p(opt_outdir)) {
        fprintf(stderr, "error: cannot create output dir %s\n", opt_outdir.c_str());
        return 1;
    }

    auto *top = new Vsim_top;

#ifdef TRACE_VCD
    if (opt_trace) {
        Verilated::traceEverOn(true);
        g_trace = new VerilatedVcdC;
        top->trace(g_trace, 5);
        g_trace->open("waveform.vcd");
        printf("tracing to waveform.vcd from cycle %lld for %lld cycles\n",
               opt_trace_start, opt_trace_len);
    }
#endif

    top->sys_clk      = 0;
    top->joy1_buttons = opt_idle_buttons;
    top->dbg_addr     = 0;
    top->eval();

    memset(g_idx, 0, sizeof(g_idx));

    long long master_cycles   = 0;
    long long frames_done     = 0;   // all frames, including skipped
    long long frames_captured = 0;
    long long max_samples     = 0;   // pixels written in one frame (sanity check)
    int       last_scan = -1, last_cyc = -1;
    bool      saw_loading     = false;
    bool      loader_reported = false;
    uint64_t  fnv = 0;

    auto t_start = std::chrono::steady_clock::now();

    auto buttons_for_frame = [&](long long f) -> uint8_t {
        uint8_t m = opt_idle_buttons;
        for (const auto &e : opt_press)
            if (f >= e.frame) m = e.mask;   // later events win
        return m;
    };

    while (true) {
        if (opt_max_cycles > 0 && master_cycles >= opt_max_cycles)
            break;
        if (opt_max_frames > 0 && frames_captured >= opt_max_frames)
            break;

        // ---- rising edge ----
        top->sys_clk = 1;
        top->eval();

        long long fnum = frames_done;
        top->joy1_buttons = buttons_for_frame(fnum);

        if (top->loading && !saw_loading) saw_loading = true;
        if (top->loading) loader_reported = false;

#ifdef TRACE_VCD
        if (g_trace && master_cycles >= opt_trace_start &&
            master_cycles < opt_trace_start + opt_trace_len)
            g_trace->dump((vluint64_t)(master_cycles * 2 + 1));
#endif

        // ---- sample the PPU output ----
        // A PPU pixel lasts 4 master clocks, so (scanline, cycle) persists for
        // several samples.  Only act on transitions, otherwise the frame
        // boundary below would fire once per master clock.
        int sl = top->scanline & 0x1ff;
        int cy = top->cycle & 0x1ff;
        bool pos_changed = (sl != last_scan || cy != last_cyc);
        if (pos_changed) {
            last_scan = sl;
            last_cyc  = cy;
            if (sl < V_RES && cy < H_RES) {
                int p = sl * H_RES + cy;
                g_idx[p] = top->color & 0x3f;
                if (!g_seen[p]) { g_seen[p] = true; g_written++; }
            }
        }

        // ---- frame boundary: start of vblank (once per frame) ----
        if (pos_changed && sl == V_RES && cy == 0) {
            // finish previous frame if it had any content
            int written = g_written;
            if (written > 0) {
                fnv = fnv1a(g_idx, FRAME_PIXELS);
                bool capture = frames_done >= opt_skip_frames;
                if (opt_verbose || (capture && !opt_quiet)) {
                    int ncolors = 0;
                    bool hist[64] = {false};
                    for (int i = 0; i < FRAME_PIXELS; i++)
                        if (!hist[g_idx[i] & 0x3f]) { hist[g_idx[i] & 0x3f] = true; ncolors++; }
                    printf("frame %04lld cycles %lld fnv %016llx px %d colors %d\n",
                           frames_done, master_cycles,
                           (unsigned long long)fnv, written, ncolors);
                    fflush(stdout);
                }
                if (capture) {
                    if (opt_write_ppm) {
                        char path[512];
                        snprintf(path, sizeof(path), "%s/frame_%04lld.ppm",
                                 opt_outdir.c_str(), frames_captured);
                        write_ppm(path);
                    }
                    if (opt_dump_cartram && (frames_captured % 10 == 0))
                        cartram_text(top, CART_RAM_ADDR, 128);
                    if (peek_len) peek_dump(top, peek_addr, peek_len);
                    frames_captured++;
                }
                if (written > max_samples) max_samples = written;
            }
            frames_done++;

            // reset the frame buffer
            memset(g_idx, 0, sizeof(g_idx));
            memset(g_seen, 0, sizeof(g_seen));
            g_written = 0;
        }

        // ---- falling edge ----
        top->sys_clk = 0;
        top->eval();

        master_cycles++;
    }

    auto t_end = std::chrono::steady_clock::now();
    double secs = std::chrono::duration<double>(t_end - t_start).count();

    if (!opt_quiet) {
        printf("\n--- summary ---\n");
        printf("master cycles : %lld (%.3f s of NES time @ 21.477272 MHz)\n",
               master_cycles, master_cycles / 21477272.0);
        printf("frames        : %lld total, %lld captured (skipped %lld)\n",
               frames_done, frames_captured, opt_skip_frames);
        printf("wall time     : %.2f s\n", secs);
        printf("speed         : %.0f master cycles/s, %.2f NES frames/s\n",
               secs > 0 ? master_cycles / secs : 0.0,
               secs > 0 ? frames_done / secs : 0.0);
        printf("rom_loaded    : %d, loader_error: %d, mapper: %llu\n",
               (int)top->rom_loaded, (int)top->loader_error,
               (unsigned long long)(top->mapper_flags & 0xff));
        if (frames_captured == 0)
            printf("WARNING: no frames captured - increase -c (cycle budget)\n");
    }

#ifdef TRACE_VCD
    if (g_trace) { g_trace->close(); delete g_trace; }
#endif

    top->final();
    delete top;
    return 0;
}
