// -----------------------------------------------------------------------------
// Input bridge firmware: USB HID keyboard *or* gamepad -> UART -> FPGA NES core.
//
// Target: ESP32-S3, two USB-C ports
//           "COM"  port -> FTDI/CH340 UART: powers the board + log console
//           "USB"  port -> native USB OTG (GPIO19/20): put the HID device here.
//         ESP-IDF 5.4 + `usb_host_hid` managed component.
//
// ⚠ The OTG port does NOT source 5 V on most S3 dev boards.  Feed the device
//   through a **self-powered USB hub** (what this project uses), or wire 5 V into
//   the port's VBUS.
//
// v2: autodetect keyboard vs gamepad from the HID report descriptor and decode
//     accordingly.  The first version decoded every HID report as a gamepad,
//     which made a keyboard appear to "sort of" work (only the 5th/6th keycode
//     bytes of the report landed on button bits).
//
// KEYBOARD MAPPING (what you actually press):
//     arrows / WASD        -> D-pad
//     Z  or  K             -> NES B      (left hand)
//     X  or  J             -> NES A      (right hand)
//     Enter                -> START
//     Right Shift / Space  -> SELECT
//     (that is the classic NES-emulator layout: Z=B, X=A)
//
// GAMEPAD MAPPING (DInput/HID pad, e.g. Flydigi / Machenike switched to DInput):
//     D-pad / hat -> D-pad,  A->A,  B or Y->B,  Start->START,  Back->SELECT
//
// UART frame to the FPGA (same protocol as rtl/input/uart_btn.v), 60 Hz:
//     0xA5 | buttons[7:0] | {4'b0,buttons[11:8]} | lo^hi^0x5A
//     buttons: [0]B [1]Y [2]SELECT [3]START [4]UP [5]DOWN [6]LEFT [7]RIGHT [8]A [9]X [10]L [11]R
//
// v3: the console UART0 (the same "COM" port the PC already uses for the log)
//     doubles as a command channel, so a PC can drive the FPGA menu unattended.
//     Newline-terminated ASCII, case-insensitive, answered with a line that
//     starts with "ACK:" (or "ACK: ERR ..." for a rejected line):
//
//         PING                  -> ACK: PONG
//         BTN <hex12>           -> ACK: BTN 0x020          (hold until changed)
//         PRESS <name> [ms]     -> ACK: PRESS down 150     (default 150 ms)
//         SEQ <name>[:ms] ...   -> ACK: SEQ down:150 down:150 start:150
//         CLEAR                 -> ACK: CLEAR
//         STATUS                -> ACK: STATUS tx=0x020 src=0x020 synth=0x020 ...
//         HID ON|OFF            -> ACK: HID OFF
//
//     names: up down left right a b select start   (enter = start; y x l r too)
//     The ACK for a command that moves buttons is only sent once the 60 Hz
//     sender has really put the requested vector on the wire, so the PC can use
//     it to synchronise.  Host-side helper: tools/espkeys.sh.
//     Protocol reference + byte-level details: mcu/esp32s3_usb_bridge/CONSOLE.md
//
// v4: **held keys stay held**.  The old 300 ms "no HID report -> release every
//     button" rule (RPT_TIMEOUT_US) is gone, because a keyboard only sends a
//     report when its state changes (this firmware even asks for that with
//     SET_IDLE duration=0), so the rule fired ~300 ms into every legit hold and
//     the NES saw a release: hold Left and the character moved one step.  The
//     stuck-bit bug that rule was added for came from ORing several interfaces
//     of one composite keyboard, and is prevented structurally by "one interface
//     owns the input".  Liveness is now event-driven (DISCONNECTED, `HID OFF`)
//     and lives in main/hid_hold.h, which is unit-tested on the PC.
//
// Wiring: ESP32-S3 GPIO17 (UART1 TX) -> board exter_io1 pin 4 (FPGA ball W17), GND.
//
// Build / flash (no soft reset on this board: hold BOOT, tap RESET, release BOOT
// first):
//     cd mcu/esp32s3_usb_bridge && ./build.sh flash
// Dump raw reports (to learn a pad's layout, or debug enumeration):
//     idf.py -DRPT_DUMP=1 build flash
// -----------------------------------------------------------------------------
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "driver/gpio.h"
#include "driver/uart.h"
#include "esp_log.h"
#include "esp_timer.h"

#include "usb/usb_host.h"
#include "usb/hid_host.h"

// Console command parser (pure C, unit-tested on the host) + the shared button
// vector.  The BTN_* enum lives in bridge_buttons.h so the HID decoders and the
// parser can never disagree about which bit a button is.
#include "bridge_buttons.h"
#include "cmd_parser.h"
#include "hid_hold.h"

static const char *TAG = "bridge";

// ---- wiring / tuning --------------------------------------------------------
#define UART_PORT           UART_NUM_1
#define UART_TX_GPIO        17      // --> FPGA exter_io1 pin 4 (W17)
#define UART_BAUD           115200
#define RESEND_MS           16

#ifndef RPT_DUMP
#define RPT_DUMP            0
#endif

#define VBUS_EN_GPIO        (-1)    // set if your board has an OTG VBUS switch

// A NES game samples the controller once per frame (~16.5 ms at this build's NES
// clock), while the bridge puts a frame on the wire every RESEND_MS = 16 ms.  A
// quick keyboard tap can therefore begin and end between two $4016 reads and
// vanish entirely.  Stretching *every* release by a fixed number of frames fixes
// that tap but wrecks the feel of a real press: the release of every direction
// gets delayed by 2-4 frames, and a game like Super Mario Bros integrates the
// number of frames A/B are held (jump height, run speed), so it becomes mushy.
//
// Therefore only genuine SHORT TAPS are stretched.  `run[]` counts how many
// consecutive sender frames a bit has been high (saturating at TAP_SAMPLES):
//   * run >= TAP_SAMPLES: the press was already >= ~33 ms wide, i.e. it is
//     certain to span a NES sample -> release on the very next frame, so the
//     release lag never exceeds one sender period (16 ms ~ one NES frame);
//   * run 1..2: a real tap (keyboard tap, or `PRESS` shorter than two sender
//     periods) -> keep it asserted for exactly one extra frame, i.e. at least
//     2 periods = ~33 ms = 2 NES frames wide, so it cannot be missed.
//
// This works only because the sender period is genuinely 16 ms: the tick is
// 1 ms (CONFIG_FREERTOS_HZ=1000 in sdkconfig/sdkconfig.defaults), so
// pdMS_TO_TICKS() means milliseconds.  With the ESP-IDF default 100 Hz tick the
// same code ran at ~10 ms/frame and `PRESS <n> ms` was quantised to 10 ms.
#define TAP_SAMPLES         3

// ---- button vector ----------------------------------------------------------
// The BTN_* enum lives in main/bridge_buttons.h, next to the console command
// parser that names the same bits, so the HID decoder and the PC-side command
// channel can never disagree about which bit a button is.

// ---- console (UART0) command channel ----------------------------------------
// UART0 is the "COM" port: ESP-IDF already uses it for the log, and the PC that
// reads the log also writes commands into it.  A *separate* driver instance with
// its own RX ring is installed on it (see console_setup()); the console's own
// output goes through the ROM TX path, so ESP_LOGI keeps working unchanged.
//
// The command task only touches the synthetic button vector and the frame
// counters: it never waits inside the 60 Hz sender or the USB host tasks.
#define CMD_UART            UART_NUM_0
#define CMD_RX_BUF          1024
#define CMD_TASK_STACK      4096
#define CMD_TASK_PRIO       5
#define CMD_READ_TIMEOUT_MS 100     // uart_read_bytes() poll period

// A command that moves buttons answers only after a frame carrying the new
// vector has gone out.  The sender runs every RESEND_MS, so this is generous.
#define TX_ACK_TIMEOUT_MS   250

typedef enum { KIND_UNKNOWN = 0, KIND_KEYBOARD, KIND_GAMEPAD } dev_kind_t;

// Per HID interface state (keyed by the interface number, small and fixed size)
static uint8_t  s_last_rpt[64];
static size_t   s_last_len;
static int64_t  s_last_log_us;

static volatile uint16_t s_buttons;
static volatile bool     s_connected;
static dev_kind_t        s_kind[HID_HOLD_MAX_IFACES];

// The per-interface button cache and the "only one interface owns the input"
// rule live in main/hid_hold.h, which is pure C so host_test/test_hid_hold.c can
// exercise the exact same code on the PC.  It has NO report timeout, and that is
// the point: a keyboard only sends a report when its state changes (the firmware
// even requests SET_IDLE duration=0), so a quiet interface is the normal state
// while a key is held.  An old 300 ms "no report -> release everything" rule
// turned every held key into a one-frame tap.  Liveness comes from events:
// HID_HOST_INTERFACE_EVENT_DISCONNECTED and the console's `HID OFF`.
static hid_hold_t        s_hid;

// ---- shared state between the sender, the HID callbacks and the console -----
// s_synth_buttons   what the PC asked for on UART0; ORed with the HID vector.
//                   Written only by the console task, read by the 60 Hz sender.
// s_hid_enabled     "HID ON|OFF": 0 mutes the USB-HID contribution (the USB host
//                   itself keeps running, so turning it back on is instant).
// s_tx_buttons      button vector of the most recent frame that was sent.
// s_tx_frames       frames sent since boot; bumped *after* the data above, so a
//                   changed counter means fresh data (used to ack a command only
//                   once its effect is on the wire).
// s_tx_hist         the last 4 frames, newest first, for STATUS.
static volatile uint16_t s_synth_buttons;
static volatile bool     s_hid_enabled = true;
static volatile uint16_t s_tx_buttons;
static volatile uint32_t s_tx_frames;
static uint8_t           s_tx_hist[4 * 4];

// -----------------------------------------------------------------------------
// Identify keyboard vs gamepad from the HID report descriptor.
//
// Nearly every HID descriptor starts with
//     05 01   Usage Page (Generic Desktop)
//     09 xx   Usage (0x06 = Keyboard, 0x05 = Game Pad, 0x04 = Joystick)
//     A1 01   Collection (Application)
// so scanning for the first `09 xx` right after `05 01` is enough here.
// -----------------------------------------------------------------------------
static dev_kind_t kind_from_report_descriptor(uint8_t const *d, size_t len)
{
    if (!d) {
        return KIND_UNKNOWN;
    }
    for (size_t i = 0; i + 2 < len; i++) {
        if (d[i] == 0x05 && d[i + 1] == 0x01) {       // Usage Page, Generic Desktop
            for (size_t j = i + 2; j + 1 < len && j < i + 24; j++) {
                if (d[j] == 0x09) {                   // Usage
                    switch (d[j + 1]) {
                    case 0x06: return KIND_KEYBOARD;
                    case 0x05:
                    case 0x04: return KIND_GAMEPAD;
                    default:   break;
                    }
                    break;
                }
                if (d[j] == 0x05) {                   // another usage page: give up
                    break;
                }
            }
        }
    }
    return KIND_UNKNOWN;
}

// Last resort: guess from the report shape.
//
// A boot keyboard report is [modifiers][reserved=0][6 x HID keycode], where every
// keycode byte is 0 (no key) or a plausible HID usage ID (0x04..0xA4) and the
// reserved byte is 0.  An *idle* keyboard therefore sends eight zero bytes, which
// still matches - so this must only be used when the descriptor and the interface
// class tell us nothing.
static dev_kind_t guess_kind_from_report(const uint8_t *r, size_t len)
{
    if (len == 8 && r[1] == 0) {
        bool plausible = true;
        for (int i = 2; i < 8; i++) {
            if (r[i] != 0 && (r[i] < 0x04 || r[i] > 0xA4)) {
                plausible = false;
                break;
            }
        }
        if (plausible) {
            return KIND_KEYBOARD;
        }
    }
    return KIND_GAMEPAD;
}

// ---- HID keyboard -----------------------------------------------------------
// HID usage IDs for the keys we care about.
enum {
    K_A = 0x04, K_D = 0x07, K_S = 0x16, K_W = 0x1A, K_J = 0x0D, K_K = 0x0E,
    K_X = 0x1B, K_Z = 0x1D, K_ENTER = 0x28, K_SPACE = 0x2C,
    K_RIGHT = 0x4F, K_LEFT = 0x50, K_DOWN = 0x51, K_UP = 0x52,
};

static uint16_t decode_keyboard(const uint8_t *r, size_t len)
{
    // Boot-protocol report: [modifiers][reserved][key0..key5].
    // Some keyboards prefix a report ID; if the length is 9 we assume that.
    size_t off = 0;
    if (len == 9) {
        off = 1;
    } else if (len < 8) {
        return 0;
    }

    uint8_t mods = r[off];
    uint16_t b = 0;

    // modifier-based Select (Right Shift 0x20, Right Ctrl 0x10, Left Ctrl 0x01)
    if (mods & 0x20) b |= BTN_SELECT;
    if (mods & 0x10) b |= BTN_SELECT;
    if (mods & 0x01) b |= BTN_SELECT;

    for (size_t i = off + 2; i < len && i < off + 8; i++) {
        switch (r[i]) {
        case 0: break;                                  // no key
        // directions
        case K_UP:   case K_W: b |= BTN_UP;    break;
        case K_DOWN: case K_S: b |= BTN_DOWN;  break;
        case K_LEFT: case K_A: b |= BTN_LEFT;  break;
        case K_RIGHT:case K_D: b |= BTN_RIGHT; break;
        // action
        case K_Z: case K_K: b |= BTN_B;     break;      // Z / K  -> NES B
        case K_X: case K_J: b |= BTN_A;     break;      // X / J  -> NES A
        case K_ENTER:       b |= BTN_START; break;
        case K_SPACE:       b |= BTN_SELECT; break;
        default: break;
        }
    }
    return b;
}

// ---- HID gamepad (generic DInput) -------------------------------------------
static uint16_t decode_gamepad(const uint8_t *r, size_t len)
{
    if (len < 8) {
        return 0;
    }
    uint16_t b = 0;

    uint8_t hat = r[6] & 0x0F;
    switch (hat) {
    case 0: b |= BTN_UP; break;
    case 1: b |= BTN_UP | BTN_RIGHT; break;
    case 2: b |= BTN_RIGHT; break;
    case 3: b |= BTN_DOWN | BTN_RIGHT; break;
    case 4: b |= BTN_DOWN; break;
    case 5: b |= BTN_DOWN | BTN_LEFT; break;
    case 6: b |= BTN_LEFT; break;
    case 7: b |= BTN_UP | BTN_LEFT; break;
    default: break;
    }

    uint8_t b0 = r[7];
    uint8_t b1 = (len > 8) ? r[8] : 0;
    if (b0 & 0x01) b |= BTN_A;
    if (b0 & 0x02) b |= BTN_B;
    if (b0 & 0x04) b |= BTN_X;
    if (b0 & 0x08) b |= BTN_Y;
    if (b0 & 0x10) b |= BTN_L;
    if (b0 & 0x20) b |= BTN_R;
    if (b0 & 0x40) b |= BTN_SELECT;
    if (b0 & 0x80) b |= BTN_START;
    if (b1 & 0x01) b |= BTN_L;
    if (b1 & 0x02) b |= BTN_R;
    return b;
}

// ---- UART sender ------------------------------------------------------------
static void uart_setup(void)
{
    const uart_config_t cfg = {
        .baud_rate  = UART_BAUD,
        .data_bits  = UART_DATA_8_BITS,
        .parity     = UART_PARITY_DISABLE,
        .stop_bits  = UART_STOP_BITS_1,
        .flow_ctrl  = UART_HW_FLOWCTRL_DISABLE,
        .source_clk = UART_SCLK_DEFAULT,
    };
    ESP_ERROR_CHECK(uart_driver_install(UART_PORT, 256, 256, 0, NULL, 0));
    ESP_ERROR_CHECK(uart_param_config(UART_PORT, &cfg));
    ESP_ERROR_CHECK(uart_set_pin(UART_PORT, UART_TX_GPIO, UART_PIN_NO_CHANGE,
                                 UART_PIN_NO_CHANGE, UART_PIN_NO_CHANGE));
}

static uint16_t hid_buttons(void)
{
    // No report timeout: see the comment on s_hid (a held key sends no reports).
    return hid_hold_vector(&s_hid, s_hid_enabled);
}

// The vector the FPGA will see (before the per-bit tap stretching): the USB
// HID decoder and the UART0 command channel ORed together.  Keeping the two
// sources merged here is what makes a synthesised press indistinguishable from a
// real key press to the rest of the firmware - it goes through the same 60 Hz
// sender, the same hold stretching and the same UART frame.
static uint16_t merged_buttons(void)
{
    return (uint16_t)(hid_buttons() | s_synth_buttons);
}

static void uart_task(void *arg)
{
    (void)arg;
    uint8_t frame[4];
    // Consecutive frames each bit has been high (saturating): see TAP_SAMPLES.
    uint8_t run[12] = {0};

    while (true) {
        uint16_t now = merged_buttons();
        uint16_t out = 0;

        for (int i = 0; i < 12; i++) {
            if (now & (1u << i)) {
                if (run[i] < TAP_SAMPLES) {
                    run[i]++;
                }
                out |= (1u << i);                 // still pressed: pass it through
            } else if (run[i] != 0 && run[i] < TAP_SAMPLES) {
                run[i] = 0;                       // genuine tap: stretch one frame
                out |= (1u << i);
            } else {
                run[i] = 0;                       // long press ended: release now
            }
        }

        uint8_t lo = out & 0xFF;
        uint8_t hi = (out >> 8) & 0x0F;
        frame[0] = 0xA5;
        frame[1] = lo;
        frame[2] = hi;
        frame[3] = lo ^ hi ^ 0x5A;
        uart_write_bytes(UART_PORT, frame, sizeof(frame));

        // Publish what actually went on the wire, so the console task can ack a
        // command only once its effect has been transmitted (and STATUS can show
        // the last frames).  s_tx_frames is bumped last: a changed counter means
        // the data above is fresh.
        s_tx_buttons = out;
        memmove(&s_tx_hist[4], &s_tx_hist[0], sizeof(s_tx_hist) - 4);
        memcpy(&s_tx_hist[0], frame, 4);
        s_tx_frames++;

        vTaskDelay(pdMS_TO_TICKS(RESEND_MS));
    }
}

// ---- console command channel (UART0) ----------------------------------------
// The PC talks to the firmware on the same UART it uses to read the log: the
// command set is in the file header, the byte-level protocol in
// mcu/esp32s3_usb_bridge/CONSOLE.md, and tools/espkeys.sh drives it.
static void console_setup(void)
{
    const uart_config_t cfg = {
        .baud_rate  = UART_BAUD,
        .data_bits  = UART_DATA_8_BITS,
        .parity     = UART_PARITY_DISABLE,
        .stop_bits  = UART_STOP_BITS_1,
        .flow_ctrl  = UART_HW_FLOWCTRL_DISABLE,
        .source_clk = UART_SCLK_DEFAULT,
    };
    ESP_ERROR_CHECK(uart_param_config(CMD_UART, &cfg));

    // NOTE: no uart_set_pin() here.  Boot already routed UART0 to the "COM"
    // USB-C port; re-routing it would silence the log.  ESP_LOGI keeps working
    // after this install because the console writes through the ROM TX path,
    // which neither needs nor fights this driver.  TX buffer 0 = never blocks.
    esp_err_t e = uart_driver_install(CMD_UART, CMD_RX_BUF, 0, 0, NULL, 0);
    if (e == ESP_ERR_INVALID_STATE) {
        ESP_LOGW(TAG, "UART0 already has a driver, reusing it for commands");
    } else {
        ESP_ERROR_CHECK(e);
    }
    ESP_LOGI(TAG, "console commands on UART0 @ %d 8N1 (PING / BTN / PRESS / SEQ /"
                  " CLEAR / STATUS / HID)", UART_BAUD);
}

// Reply on UART0.  The leading '\n' starts the reply on a line boundary even if
// a log line was being written at the same time, so the PC just looks for
// "ACK:" and ignores every other line.  One uart_write_bytes() keeps the line
// contiguous in the common case.
static void console_ack(const char *fmt, ...)
{
    char body[160];

    va_list ap;
    va_start(ap, fmt);
    vsnprintf(body, sizeof(body), fmt, ap);
    va_end(ap);

    char out[224];
    int n = snprintf(out, sizeof(out), "\nACK: %s\n", body);
    if (n > 0) {
        uart_write_bytes(CMD_UART, out, (size_t)n);
    }
}

// Wait until the 60 Hz sender has transmitted a frame *newer than this call*
// whose button vector satisfies
//     (tx & want_set) == want_set   and   (tx & want_clear) == 0
// Requiring a fresh generation (instead of just looking at the last frame)
// closes the race with a sender that sampled merged_buttons() just before we
// changed s_synth_buttons.  Returns false on timeout; never blocks the sender.
static bool wait_tx_mask(uint16_t want_set, uint16_t want_clear, int timeout_ms)
{
    uint32_t gen      = s_tx_frames;
    int64_t  deadline = esp_timer_get_time() + (int64_t)timeout_ms * 1000;

    for (;;) {
        if (s_tx_frames != gen) {
            gen = s_tx_frames;
            uint16_t tx = s_tx_buttons;
            if ((tx & want_set) == want_set && (tx & want_clear) == 0) {
                return true;
            }
        }
        if (esp_timer_get_time() > deadline) {
            return false;
        }
        vTaskDelay(1);      // one tick (10 ms); a frame goes out every 16 ms
    }
}

// Assert `bits` for `ms`, then release, and only report success once both the
// press and the release have really been transmitted.  Without the first wait a
// sub-frame press could start and end between two 60 Hz frames and be lost;
// without the second one the *next* command could start while the tap
// stretching still has the button asserted, which would swallow its edge.
static bool do_press(uint16_t bits, uint16_t ms)
{
    if (bits == 0) {
        return true;
    }

    uint16_t held   = s_synth_buttons;                // "BTN" hold bits stay put
    s_synth_buttons = (uint16_t)(held | bits);

    bool ok = wait_tx_mask(bits, 0, TX_ACK_TIMEOUT_MS);

    uint32_t ticks = (uint32_t)pdMS_TO_TICKS(ms);
    vTaskDelay(ticks ? ticks : 1);                    // at least one tick (10 ms)

    s_synth_buttons = held;                           // release
    uint16_t released = (uint16_t)(bits & ~held);
    if (released) {
        // The sender may keep a tapped bit asserted for one more frame.
        ok = wait_tx_mask(0, released, RESEND_MS + TX_ACK_TIMEOUT_MS) && ok;
    }
    return ok;
}

// ---- command execution ------------------------------------------------------
static void console_exec(const cmd_t *cmd)
{
    char body[176];

    switch (cmd->id) {
    case CMD_PING:
        cmd_ack_text(cmd, body, sizeof(body));
        console_ack("%s", body);
        break;

    case CMD_CLEAR: {
        uint16_t old    = s_synth_buttons;
        s_synth_buttons = 0;
        if (old && !wait_tx_mask(0, old, RESEND_MS + TX_ACK_TIMEOUT_MS)) {
            console_ack("ERR CLEAR: no frame with the buttons released");
            break;
        }
        cmd_ack_text(cmd, body, sizeof(body));
        console_ack("%s", body);
        break;
    }

    case CMD_BTN: {
        uint16_t old     = s_synth_buttons;
        uint16_t added   = (uint16_t)(cmd->bits & ~old);
        uint16_t removed = (uint16_t)(old & ~cmd->bits);
        s_synth_buttons  = cmd->bits;
        if (!wait_tx_mask(added, removed, RESEND_MS + TX_ACK_TIMEOUT_MS)) {
            console_ack("ERR BTN 0x%03X: frame not sent (sender stalled?)",
                        (unsigned)cmd->bits);
            break;
        }
        cmd_ack_text(cmd, body, sizeof(body));
        console_ack("%s", body);
        break;
    }

    case CMD_HID:
        if (!cmd->hid_on) {
            // Muting drops every cached HID vector, so a key that happens to be
            // physically down when HID is muted cannot come back as a stuck
            // button on `HID ON` (a keyboard only reports on change).
            hid_hold_forget_all(&s_hid);
        }
        s_hid_enabled = cmd->hid_on;                  // USB host keeps running
        // Two frames: the first one may have been sampled before this change.
        wait_tx_mask(0, 0, TX_ACK_TIMEOUT_MS);
        wait_tx_mask(0, 0, TX_ACK_TIMEOUT_MS);
        cmd_ack_text(cmd, body, sizeof(body));
        console_ack("%s", body);
        break;

    case CMD_PRESS: {
        bool ok = do_press(cmd->step[0].bits, cmd->step[0].ms);
        cmd_ack_text(cmd, body, sizeof(body));
        if (ok) {
            console_ack("%s", body);
        } else {
            console_ack("ERR %s: frame not sent (sender stalled?)", body);
        }
        break;
    }

    case CMD_SEQ: {
        char seq[192];
        cmd_ack_text(cmd, seq, sizeof(seq));
        bool ok = true;
        for (uint8_t i = 0; i < cmd->nsteps; i++) {
            if (i) {
                vTaskDelay(pdMS_TO_TICKS(CMD_SEQ_GAP_MS));   // gap between steps
            }
            if (!do_press(cmd->step[i].bits, cmd->step[i].ms)) {
                console_ack("ERR %s: step %u not sent (sender stalled?)",
                            seq, (unsigned)(i + 1));
                ok = false;
                break;
            }
        }
        if (ok) {
            console_ack("%s", seq);
        }
        break;
    }

    case CMD_STATUS: {
        // tx   = button vector of the last frame that went out (post-stretch)
        // src  = vector the sender is currently sampling (HID | synth)
        // synth= what the PC asked for;  hist = last 4 whole frames, newest first
        const uint8_t *h = s_tx_hist;
        console_ack("STATUS tx=0x%03X src=0x%03X synth=0x%03X hid=%s frames=%u "
                    "hist=%02X%02X%02X%02X/%02X%02X%02X%02X/"
                    "%02X%02X%02X%02X/%02X%02X%02X%02X",
                    (unsigned)s_tx_buttons, (unsigned)merged_buttons(),
                    (unsigned)s_synth_buttons, s_hid_enabled ? "on" : "off",
                    (unsigned)s_tx_frames,
                    h[0], h[1], h[2], h[3], h[4],  h[5],  h[6],  h[7],
                    h[8], h[9], h[10], h[11], h[12], h[13], h[14], h[15]);
        break;
    }

    default:
        console_ack("ERR unhandled command");
        break;
    }
}

// ---- console reader task ----------------------------------------------------
// Assembles newline-terminated lines from UART0 and executes them one at a time.
// A line that is not printable ASCII is swallowed silently (binary junk on the
// console must not produce noise); a line that is simply too long is answered,
// because that is a genuine host/operator mistake.
static void console_task(void *arg)
{
    (void)arg;

    uint8_t rx[64];
    char    line[CMD_LINE_MAX];
    size_t  len   = 0;
    bool    junk  = false;      // last line had a non-printable byte: drop it
    bool    toolong = false;    // last line did not fit in `line`: report it
    char    err[64];

    for (;;) {
        int n = uart_read_bytes(CMD_UART, rx, sizeof(rx),
                                pdMS_TO_TICKS(CMD_READ_TIMEOUT_MS));

        // No bytes for a whole poll period: whatever partial line state we are
        // holding is abandoned.  Without this, one stray non-printable byte
        // (pin noise while the board resets, leftover bytes from flashing) would
        // keep `junk` set and silently swallow the *next* real command, because
        // that command is discarded together with the "line" it ended.
        if (n <= 0) {
            junk    = false;
            toolong = false;
            len     = 0;
            continue;
        }

        for (int i = 0; i < n; i++) {
            char ch = (char)rx[i];

            if (ch == '\n' || ch == '\r') {
                if (junk) {
                    junk    = false;               // ignore the whole line
                    toolong = false;
                    len     = 0;
                    continue;
                }
                if (len == 0 && !toolong) {
                    continue;                      // blank line: nothing to do
                }
                if (toolong) {
                    toolong = false;
                    len     = 0;
                    console_ack("ERR line too long (max %u bytes)",
                                (unsigned)CMD_LINE_MAX);
                    continue;
                }
                line[len] = '\0';
                len = 0;

                cmd_t cmd;
                cmd_parse_rc_t rc = cmd_parse(line, strlen(line), &cmd,
                                              err, sizeof(err));
                if (rc == CMD_PARSE_OK) {
                    ESP_LOGD(TAG, "cmd: %s", line);
                    console_exec(&cmd);
                } else {
                    // UNKNOWN and BADARG both get an ack, so the host never has
                    // to guess whether its command arrived.
                    console_ack("ERR %s", err);
                }
            } else if (ch == '\b' || ch == 0x7F) {
                if (len) {
                    len--;
                }
            } else if (ch >= 0x20 && ch <= 0x7E) {
                if (len < sizeof(line)) {
                    line[len++] = ch;
                } else {
                    toolong = true;
                }
            } else {
                junk = true;                       // binary junk: drop the line
            }
        }
    }
}

// ---- HID host callbacks -----------------------------------------------------
static void hid_interface_cb(hid_host_device_handle_t h,
                             const hid_host_interface_event_t event,
                             void *arg)
{
    (void)arg;
    hid_host_dev_params_t params;
    uint8_t data[64] = {0};
    size_t  len = 0;

    if (hid_host_device_get_params(h, &params) != ESP_OK) {
        return;
    }
    uint8_t ifc = params.iface_num & (HID_HOLD_MAX_IFACES - 1);

    switch (event) {
    case HID_HOST_INTERFACE_EVENT_INPUT_REPORT:
        if (hid_host_device_get_raw_input_report_data(h, data, sizeof(data), &len) == ESP_OK) {
            // "HID OFF" from the console: keep consuming reports (the device
            // stays open and re-enabling is instant) but contribute nothing and
            // keep the log quiet, so an automated run sees no key echo at all.
            // The cache was emptied when HID was switched off, and anything that
            // arrives while muted is ignored, so no stale bit can come back on
            // `HID ON`.
            if (!s_hid_enabled) {
                return;
            }
#if RPT_DUMP
            printf("rpt[%u/%s](%2u):", ifc,
                   s_kind[ifc] == KIND_KEYBOARD ? "kbd" :
                   s_kind[ifc] == KIND_GAMEPAD  ? "pad" : "?", (unsigned)len);
            for (size_t i = 0; i < len; i++) {
                printf(" %02X", data[i]);
            }
            printf("\n");
#endif
            // Diagnostic: log every *changed* report (max 12/s) together with the
            // decoded kind, so an unrecognised layout can be decoded by hand.
            int64_t now = esp_timer_get_time();
            bool changed = (len != s_last_len) || memcmp(data, s_last_rpt,
                                                         len < sizeof(s_last_rpt) ? len : sizeof(s_last_rpt));
            if (changed && (now - s_last_log_us > 80000)) {
                s_last_log_us = now;
                s_last_len    = len;
                memcpy(s_last_rpt, data, len < sizeof(s_last_rpt) ? len : sizeof(s_last_rpt));
                char line[200];
                int n = snprintf(line, sizeof(line), "rpt[%u/%s](%2u):", ifc,
                                 s_kind[ifc] == KIND_KEYBOARD ? "kbd" :
                                 s_kind[ifc] == KIND_GAMEPAD  ? "pad" : "???",
                                 (unsigned)len);
                for (size_t i = 0; i < len && n < (int)sizeof(line) - 4; i++) {
                    n += snprintf(line + n, sizeof(line) - n, " %02X", data[i]);
                }
                // ESP_LOGD, not ESP_LOGI: this runs on the task that has to
                // re-submit the USB IN transfer, and a ~60-byte line at 115200
                // is ~5 ms of blocking, i.e. visible input latency.  Raise the
                // log level (idf.py monitor / esp_log_level_set) to see it.
                ESP_LOGD(TAG, "%s", line);
            }

            // Last-resort classification from the report shape.  Only reports
            // that are large enough to be a boot keyboard (8) or a gamepad (8+)
            // may decide it: a keyboard sends nothing until a key is pressed,
            // while a combo receiver's mouse (3-5 B) or consumer-control (2-3 B)
            // interface reports first, and since this guess never answers
            // UNKNOWN it would latch GAMEPAD for the mouse and leave the real
            // keyboard dead until replug.
            if (s_kind[ifc] == KIND_UNKNOWN && s_hid.active_ifc < 0 && len >= 8) {
                s_kind[ifc] = guess_kind_from_report(data, len);
                ESP_LOGI(TAG, "iface %u: no usable descriptor, latched %s from report shape",
                         ifc, s_kind[ifc] == KIND_KEYBOARD ? "KEYBOARD" : "GAMEPAD");
            }
            // Only a keyboard or a gamepad may own the input source; a mouse
            // interface (or a vendor page we cannot decode) is never selected.
            if (s_kind[ifc] != KIND_KEYBOARD && s_kind[ifc] != KIND_GAMEPAD) {
                return;
            }
            bool was_active = (s_hid.active_ifc == ifc);
            if (!hid_hold_select(&s_hid, ifc)) {
                return;      // ignore every other interface of a composite device
            }
            if (!was_active) {
                ESP_LOGI(TAG, "iface %u selected as the input source", ifc);
            }

            switch (s_kind[ifc]) {
            case KIND_KEYBOARD:
                // A boot-protocol report is [modifiers][reserved][6 keycodes],
                // optionally with a 1-byte report ID in front.  Anything else
                // (e.g. an NKRO bitmap report) has a different layout, and
                // decoding it as if it were a boot report invents button
                // presses, so keep the previous vector instead.
                if (len == 8 || len == 9) {
                    hid_hold_set(&s_hid, ifc, decode_keyboard(data, len));
                }
                break;
            case KIND_GAMEPAD:  hid_hold_set(&s_hid, ifc, decode_gamepad(data, len));  break;
            default:            hid_hold_set(&s_hid, ifc, 0); break;
            }
            s_buttons = merged_buttons();
        }
        break;

    case HID_HOST_INTERFACE_EVENT_DISCONNECTED:
        ESP_LOGI(TAG, "HID disconnected (iface %u)", ifc);
        hid_host_device_close(h);
        hid_hold_forget_iface(&s_hid, ifc);
        s_buttons = merged_buttons();
        s_connected = false;
        break;

    case HID_HOST_INTERFACE_EVENT_TRANSFER_ERROR:
        ESP_LOGW(TAG, "HID transfer error (iface %u)", ifc);
        break;

    default:
        break;
    }
}

static void hid_device_cb(hid_host_device_handle_t h,
                          const hid_host_driver_event_t event,
                          void *arg)
{
    (void)arg;
    if (event != HID_HOST_DRIVER_EVENT_CONNECTED) {
        return;
    }

    hid_host_dev_params_t params;
    ESP_ERROR_CHECK(hid_host_device_get_params(h, &params));
    uint8_t ifc = params.iface_num & (HID_HOLD_MAX_IFACES - 1);

    s_kind[ifc] = KIND_UNKNOWN;
    hid_hold_set(&s_hid, ifc, 0);
    size_t dlen = 0;
    uint8_t *desc = NULL;
    dev_kind_t kind = KIND_UNKNOWN;

    // Diagnostic: the first bytes of the HID report descriptor identify the
    // device unambiguously (05 01 09 06 = keyboard, 05 01 09 05 = gamepad).
    ESP_LOGI(TAG, "HID iface=%u subclass=%u proto=%u desc=%u bytes -> %s",
             params.iface_num, params.sub_class, params.proto, (unsigned)dlen,
             kind == KIND_KEYBOARD ? "KEYBOARD" :
             kind == KIND_GAMEPAD  ? "GAMEPAD"  : "UNKNOWN");
    ESP_LOGI(TAG, "  report descriptor: %s", desc ? "available" : "NOT AVAILABLE");
    if (desc && dlen) {
        char line[160];
        int n = snprintf(line, sizeof(line), "  descriptor[%u]:", (unsigned)dlen);
        for (size_t i = 0; i < dlen && i < 40 && n < (int)sizeof(line) - 4; i++) {
            n += snprintf(line + n, sizeof(line) - n, " %02X", desc[i]);
        }
        ESP_LOGI(TAG, "%s", line);
    }

    const hid_host_device_config_t dev_cfg = {
        .callback     = hid_interface_cb,
        .callback_arg = NULL,
    };

    // NOTE: opened unconditionally.  The upstream esp-idf "hid" example adds
    // `if (params.proto != HID_PROTOCOL_NONE)`, which skips gamepads (proto 0).
    ESP_ERROR_CHECK(hid_host_device_open(h, &dev_cfg));

    // Ask for the descriptor *after* opening: on this component the descriptor is
    // only cached once the interface is open (before that it returns NULL, which
    // is what made the first version misclassify everything).
    desc = hid_host_get_report_descriptor(h, &dlen);
    kind = desc ? kind_from_report_descriptor(desc, dlen) : KIND_UNKNOWN;

    // Fall back to the interface class fields: bInterfaceSubClass 1 = boot,
    // bInterfaceProtocol 1 = keyboard, 2 = mouse.
    if (kind == KIND_UNKNOWN && params.sub_class == 1) {
        if (params.proto == 1) {
            kind = KIND_KEYBOARD;
        } else if (params.proto == 2) {
            kind = KIND_UNKNOWN;   // mouse: none of our button bits apply
        }
    }

    if (kind == KIND_UNKNOWN) {
        ESP_LOGW(TAG, "iface %u: kind still unknown (desc=%s subclass=%u proto=%u), "
                      "will infer from the first report",
                 params.iface_num, desc ? "read" : "NULL", params.sub_class, params.proto);
    }
    s_kind[ifc] = kind;

    // Boot protocol gives keyboards the plain 8-byte report; harmless if the
    // request is refused (non-boot interfaces just ignore it).
    if (s_kind[ifc] == KIND_KEYBOARD && params.sub_class == 1) {
        esp_err_t e = hid_class_request_set_protocol(h, HID_REPORT_PROTOCOL_BOOT);
        if (e != ESP_OK) {
            ESP_LOGW(TAG, "set boot protocol failed: %s", esp_err_to_name(e));
        }
        hid_class_request_set_idle(h, 0, 0);
    }

    ESP_ERROR_CHECK(hid_host_device_start(h));
    s_connected = true;
}

// ---- USB host bring-up ------------------------------------------------------
static void usb_lib_task(void *arg)
{
    const usb_host_config_t host_cfg = {
        .skip_phy_setup = false,
        .intr_flags     = ESP_INTR_FLAG_LOWMED,
    };
    ESP_ERROR_CHECK(usb_host_install(&host_cfg));

    const hid_host_driver_config_t hid_cfg = {
        .create_background_task = true,
        .task_priority          = 5,
        .stack_size             = 4096,
        .core_id                = 0,
        .callback               = hid_device_cb,
        .callback_arg           = NULL,
    };
    ESP_ERROR_CHECK(hid_host_install(&hid_cfg));

    while (true) {
        uint32_t flags = 0;
        usb_host_lib_handle_events(portMAX_DELAY, &flags);
        if (flags & USB_HOST_LIB_EVENT_FLAGS_NO_CLIENTS) {
            ESP_LOGI(TAG, "no USB clients left");
        }
    }
}

void app_main(void)
{
    hid_hold_init(&s_hid);
    for (int i = 0; i < HID_HOLD_MAX_IFACES; i++) {
        s_kind[i] = KIND_UNKNOWN;
    }

#if VBUS_EN_GPIO >= 0
    gpio_config_t io = {
        .pin_bit_mask = 1ULL << VBUS_EN_GPIO,
        .mode         = GPIO_MODE_OUTPUT,
    };
    gpio_config(&io);
    gpio_set_level(VBUS_EN_GPIO, 1);
#endif

    uart_setup();
    console_setup();                    // UART0 command channel (before the tasks
                                        // that use it, so PING works immediately)
    xTaskCreate(uart_task, "uart_tx", 3072, NULL, 6, NULL);
    xTaskCreate(console_task, "console", CMD_TASK_STACK, NULL, CMD_TASK_PRIO, NULL);
    xTaskCreate(usb_lib_task, "usb_lib", 4096, NULL, 5, NULL);

    // Heartbeat.  `usb_devices` is the number of USB devices the host has
    // enumerated at all, which separates the two failure modes:
    //   0  -> nothing on the port (no power on VBUS, or nothing plugged in)
    //   >0 but link -- -> a device is there but no HID interface was claimed
    //                     (typical for an XInput-only gamepad)
    while (true) {
        uint8_t addrs[8];
        int     ndev = 0;
        if (usb_host_device_addr_list_fill(sizeof(addrs), addrs, &ndev) != ESP_OK) {
            ndev = -1;
        }
        ESP_LOGI(TAG, "link %s, buttons=0x%03X, synth=0x%03X, hid=%s, usb_devices=%d",
                 s_connected ? "up" : "--", merged_buttons(), s_synth_buttons,
                 s_hid_enabled ? "on" : "off", ndev);

        // Note: usb_device_info_t carries no device descriptor and needs a
        // device handle, so per-device VID/PID cannot be read here without
        // opening the device (which would fight the HID client).  The count plus
        // the HID mount line above is enough:
        //   0 devices                -> nothing on the port / no VBUS
        //   1 and it is a hub        -> keyboard behind the hub did not enumerate
        //   1 and link --            -> device present but no HID interface (XInput)
        //   2 (hub + keyboard) + link up -> normal
        vTaskDelay(pdMS_TO_TICKS(2000));
    }
}
