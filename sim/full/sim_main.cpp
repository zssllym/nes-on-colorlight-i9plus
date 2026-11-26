// -----------------------------------------------------------------------------
// Full-design Verilator test bench for the NES port.
//
// Unlike sim/ (which drives the vendored NES core against the upstream SDRAM
// model), this one instantiates the *real* top level: rom_feeder -> GameLoader ->
// cart_mem (BRAM cartridge), the NES core with all mappers, pad_input, and the
// 256x240 -> 640x480p60 HDMI video path.  It is the end-to-end check that the
// port as built into the bitstream actually boots a cartridge and produces a
// picture.
//
// Clocks: under -DSIMULATION clk_gen.v replaces the MMCM with behavioural
// oscillators, so nothing has to be driven from here; `eval()` in --timing mode
// advances simulation time from event to event.  The bench samples the video
// path's pixel stream on every rising clk_pixel edge, rebuilds the 640x480
// active frame from the HDMI encoder's own cx/cy counters, and writes PPM frames
// plus a per-frame FNV-1a checksum.
//
// Usage:
//   ./Vtop_sim [--frames N] [--max-ms T] [--out DIR] [--quiet]
// Exit status 0 on success; it fails loudly if the video timing is not the
// expected CEA-861 640x480p60 shape.
// -----------------------------------------------------------------------------
#include "Vtop.h"
#include "verilated.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <string>
#include <vector>

namespace {

// Output raster.  Defaults to the 640x480 build; the -DRES_720P build passes
//   -DFRAME_W=1280 -DFRAME_H=720 -DRASTER_W=1650 -DRASTER_H=750
#ifndef FRAME_W
#define FRAME_W 640
#endif
#ifndef FRAME_H
#define FRAME_H 480
#endif
#ifndef RASTER_W
#define RASTER_W 800
#endif
#ifndef RASTER_H
#define RASTER_H 525
#endif

constexpr int FRAME_W_C = FRAME_W;
constexpr int FRAME_H_C = FRAME_H;

struct Options {
    int         frames   = 8;       // stop after this many complete frames
    double      max_ms   = 4000.0;  // ... or after this much simulated time
    std::string out      = "sim/full/frames";
    bool        quiet    = false;
    bool        verbose  = false;
};

uint64_t fnv1a(const std::vector<uint8_t> &v) {
    uint64_t h = 1469598103934665603ULL;
    for (uint8_t b : v) {
        h ^= b;
        h *= 1099511628211ULL;
    }
    return h;
}

bool write_ppm(const std::string &path, const std::vector<uint8_t> &rgb) {
    FILE *f = std::fopen(path.c_str(), "wb");
    if (!f) return false;
    std::fprintf(f, "P6\n%d %d\n255\n", FRAME_W_C, FRAME_H_C);
    std::fwrite(rgb.data(), 1, rgb.size(), f);
    std::fclose(f);
    return true;
}

} // namespace

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);

    Options opt;
    for (int i = 1; i < argc; i++) {
        if (!std::strcmp(argv[i], "--frames") && i + 1 < argc) {
            opt.frames = std::atoi(argv[++i]);
        } else if (!std::strcmp(argv[i], "--max-ms") && i + 1 < argc) {
            opt.max_ms = std::atof(argv[++i]);
        } else if (!std::strcmp(argv[i], "--out") && i + 1 < argc) {
            opt.out = argv[++i];
        } else if (!std::strcmp(argv[i], "--quiet")) {
            opt.quiet = true;
        } else if (!std::strcmp(argv[i], "--verbose")) {
            opt.verbose = true;
        } else if (!std::strcmp(argv[i], "--help")) {
            std::printf("usage: %s [--frames N] [--max-ms T] [--out DIR] "
                        "[--quiet] [--verbose]\n", argv[0]);
            return 0;
        }
    }

    // Verilator --timing: eval() only drains the events scheduled at the current
    // time; the wrapper has to walk the model's own time wheel forward.
    VerilatedContext *ctx = new VerilatedContext;
    ctx->commandArgs(argc, argv);
    auto *top = new Vtop{ctx};

    // Quiet inputs: all four board keys released (active low), no gamepad.
    top->clk25    = 0;
    top->key      = 0xF;
    top->pad_data    = 1;
    top->uart_btn_rx = 1;   // idle high (no bridge MCU attached)

    std::vector<uint8_t> frame((size_t)FRAME_W_C * FRAME_H_C * 3, 0);
    std::vector<uint8_t> next((size_t)FRAME_W_C * FRAME_H_C * 3, 0);

    int      frames_done   = 0;
    int      prev_cy       = -1;
    int      prev_pixclk   = -1;
    long     pixels_seen   = 0;
    long     active_pixels = 0;
    long     evals         = 0;
    uint64_t max_pix_x     = 0;
    uint64_t max_pix_y     = 0;

    // CEA-861 640x480p60 sanity: 800x525 total, 640x480 active.
    bool saw_cx_overflow  = false;
    bool saw_cy_overflow  = false;

    // VerilatedContext::time() counts in the design's finest timeprecision, which
    // is 1 ps here (`timescale 1ns/1ps` in clk_gen.v), so 1 ms == 1e9 ticks.
    constexpr double TICKS_PER_MS = 1e9;
    const double time_limit = opt.max_ms * TICKS_PER_MS;

    while (true) {
        top->eval();
        evals++;
        if (!top->eventsPending()) {
            std::printf("no more scheduled events at %.3f ms\n",
                        Verilated::time() / TICKS_PER_MS);
            break;
        }
        ctx->time(top->nextTimeSlot());

        const int pixclk = top->dbg_pix_clk;

        // rising edge of the pixel clock
        if (pixclk && !prev_pixclk) {
            const int cx = (int)top->dbg_cx;
            const int cy = (int)top->dbg_cy;

            if (cx >= RASTER_W) saw_cx_overflow = true;
            if (cy >= RASTER_H) saw_cy_overflow = true;
            if ((uint64_t)cx > max_pix_x) max_pix_x = (uint64_t)cx;
            if ((uint64_t)cy > max_pix_y) max_pix_y = (uint64_t)cy;

            if (top->dbg_active) {
                if (cx < FRAME_W_C && cy < FRAME_H_C) {
                    size_t o = ((size_t)cy * FRAME_W_C + cx) * 3;
                    next[o + 0] = (uint8_t)((top->dbg_rgb >> 16) & 0xFF);
                    next[o + 1] = (uint8_t)((top->dbg_rgb >> 8) & 0xFF);
                    next[o + 2] = (uint8_t)(top->dbg_rgb & 0xFF);
                }
                active_pixels++;
            }
            pixels_seen++;

            // frame boundary: cy wrapped back to 0
            if (prev_cy > 0 && cy == 0) {
                frame.swap(next);
                std::fill(next.begin(), next.end(), (uint8_t)0);

                char name[512];
                std::snprintf(name, sizeof(name), "%s/frame_%04d.ppm",
                              opt.out.c_str(), frames_done);
                const uint64_t sum = fnv1a(frame);
                if (!write_ppm(name, frame)) {
                    std::fprintf(stderr, "error: cannot write %s\n", name);
                    return 1;
                }
                if (!opt.quiet) {
                    std::printf("frame %4d  t=%9.3f ms  fnv1a=%016llx  "
                                "status=%d%d%d%d  active_px=%ld\n",
                                frames_done, Verilated::time() / TICKS_PER_MS,
                                (unsigned long long)sum,
                                (top->dbg_status >> 3) & 1,
                                (top->dbg_status >> 2) & 1,
                                (top->dbg_status >> 1) & 1,
                                top->dbg_status & 1,
                                active_pixels);
                    std::fflush(stdout);
                }
                active_pixels = 0;
                frames_done++;
                if (frames_done >= opt.frames) break;
            }
            prev_cy = cy;
        }
        prev_pixclk = pixclk;

        if (Verilated::time() > time_limit) {
            if (!opt.quiet)
                std::printf("time limit reached (%.3f ms) after %d frames\n",
                            Verilated::time() / TICKS_PER_MS, frames_done);
            break;
        }
        if (opt.verbose && evals % 500000 == 0)
            std::fprintf(stderr, "  %9.3f ms, %ld evals, %d frames\n",
                         Verilated::time() / TICKS_PER_MS, evals, frames_done);
    }

    const double sim_ms = Verilated::time() / TICKS_PER_MS;
    std::printf("\n== summary ==\n");
    std::printf("  simulated      : %.3f ms (%ld eval calls)\n", sim_ms, evals);
    std::printf("  pixel clocks   : %ld\n", pixels_seen);
    std::printf("  max cx / cy    : %llu / %llu  (want %d / %d)\n",
                (unsigned long long)max_pix_x, (unsigned long long)max_pix_y,
                RASTER_W - 1, RASTER_H - 1);
    std::printf("  frames written : %d -> %s/\n", frames_done, opt.out.c_str());

    int rc = 0;
    if (frames_done == 0) {
        std::printf("  FAIL: no complete video frame was produced\n");
        rc = 1;
    }
    if (saw_cx_overflow || saw_cy_overflow) {
        std::printf("  FAIL: pixel counters exceeded the CEA-861 totals "
                    "(beyond the raster totals)\n");
        rc = 1;
    }
    if (max_pix_x != RASTER_W - 1 || max_pix_y != RASTER_H - 1) {
        std::printf("  FAIL: raster is not 800x525 total - HDMI timing is wrong\n");
        rc = 1;
    }
    if (rc == 0)
        std::printf("  PASS: CEA-861 %dx%d raster, %d frames captured\n",
                    FRAME_W_C, FRAME_H_C, frames_done);

    top->final();
    delete top;
    delete ctx;
    return rc;
}
