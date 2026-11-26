// -----------------------------------------------------------------------------
// test_hid_hold.c - host-side unit test for main/hid_hold.h.
//
// The bug this guards against is a *timing* bug ("a held key is released after
// 300 ms"), so the test is written to make an accidental timer re-appearance
// impossible to miss: the shipped code (hid_hold.h) has no time input at all, so
// "sample the vector a million times and it must still be down" is a real
// assertion, not a simulation of the ESP32.  The old rule is also modelled here
// (rpt_timeout_model_*) purely as documentation: it MUST collapse, i.e. it
// reproduces "hold a direction -> the character moves once and stops".
//
//   ./host_test/run.sh          # builds and runs both host tests
// -----------------------------------------------------------------------------
#include <stdio.h>
#include <string.h>

#include "bridge_buttons.h"
#include "hid_hold.h"

static int g_fail;
static int g_pass;

#define CHECK(cond)                                                            \
    do {                                                                       \
        if (cond) {                                                            \
            g_pass++;                                                          \
        } else {                                                               \
            g_fail++;                                                          \
            printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);             \
        }                                                                      \
    } while (0)

// -----------------------------------------------------------------------------
// The rule that used to be in usb_bridge_main.c hid_buttons():
//
//     if (now_us - last_report_us > 300_000) cached_buttons = 0;
//
// Reproduced verbatim (in microseconds, same 300 ms constant) so the test can
// state the old failure mode as an executable fact.
// -----------------------------------------------------------------------------
#define OLD_RPT_TIMEOUT_US (300 * 1000)

typedef struct {
    uint16_t cached;
    int64_t  last_us;
} old_rule_t;

static uint16_t old_rule_sample(old_rule_t *s, int64_t now_us)
{
    if (now_us - s->last_us > OLD_RPT_TIMEOUT_US) {
        s->cached = 0;
    }
    return s->cached;
}

int main(void)
{
    hid_hold_t st;

    // ---- 1. a held vector never expires -----------------------------------
    // A keyboard sends ONE report on press and then nothing until release.
    // The 60 Hz sender keeps sampling the cached vector: it must keep returning
    // the pressed buttons for as long as the key is physically down.
    {
        hid_hold_init(&st);
        CHECK(hid_hold_select(&st, 0));
        hid_hold_set(&st, 0, BTN_LEFT);

        bool still = true;
        for (long i = 0; i < 1000000; i++) {
            if (hid_hold_vector(&st, true) != BTN_LEFT) {
                still = false;
                break;
            }
        }
        CHECK(still);
        // ... and a second held key adds, it does not replace.
        hid_hold_set(&st, 0, BTN_LEFT | BTN_A);
        CHECK(hid_hold_vector(&st, true) == (BTN_LEFT | BTN_A));
    }

    // ---- 2. the old rule really did break it (documentation) --------------
    {
        old_rule_t old = { .cached = BTN_LEFT, .last_us = 0 };
        // t = 0: the press report just arrived, the pad reads "Left".
        CHECK(old_rule_sample(&old, 0) == BTN_LEFT);
        // t = 299 ms: still Left (one step of movement so far).
        CHECK(old_rule_sample(&old, 299000) == BTN_LEFT);
        // t = 301 ms of silence with the key still physically down: collapse.
        CHECK(old_rule_sample(&old, 301000) == 0);
    }

    // ---- 3. only one interface owns the input ----------------------------
    // The composite-keyboard stuck-bit fix must survive: a second interface
    // can never contribute, even if it latched nonsense.
    {
        hid_hold_init(&st);
        CHECK(hid_hold_select(&st, 0));      // keyboard interface wins
        CHECK(!hid_hold_select(&st, 1));     // consumer-control interface loses
        hid_hold_set(&st, 0, 0);             // keyboard: all keys up
        hid_hold_set(&st, 1, BTN_UP);        // aux interface: bogus UP bit
        CHECK(hid_hold_vector(&st, true) == 0);
    }

    // ---- 4. disconnect drops the buttons and frees the slot --------------
    {
        hid_hold_init(&st);
        CHECK(hid_hold_select(&st, 2));
        hid_hold_set(&st, 2, BTN_RIGHT);
        CHECK(hid_hold_vector(&st, true) == BTN_RIGHT);
        hid_hold_forget_iface(&st, 2);       // HID_HOST_INTERFACE_EVENT_DISCONNECTED
        CHECK(hid_hold_vector(&st, true) == 0);
        CHECK(hid_hold_select(&st, 3));      // the next device can take over
        hid_hold_set(&st, 3, BTN_START);
        CHECK(hid_hold_vector(&st, true) == BTN_START);
    }

    // ---- 5. HID OFF is honoured immediately and leaves no stale bits -----
    {
        hid_hold_init(&st);
        CHECK(hid_hold_select(&st, 0));
        hid_hold_set(&st, 0, BTN_DOWN | BTN_B);
        CHECK(hid_hold_vector(&st, false) == 0);   // muted: contributes nothing
        CHECK(hid_hold_vector(&st, true) == (BTN_DOWN | BTN_B));

        hid_hold_forget_all(&st);                  // console `HID OFF`
        CHECK(hid_hold_vector(&st, true) == 0);    // no stuck key on `HID ON`

        // A key pressed *after* muting is still delivered (reports keep coming
        // while muted; they are dropped, and the next one re-arms the cache).
        hid_hold_set(&st, 0, BTN_UP);
        CHECK(hid_hold_vector(&st, true) == BTN_UP);
    }

    // ---- 6. nothing is selected yet --------------------------------------
    {
        hid_hold_init(&st);
        CHECK(hid_hold_vector(&st, true) == 0);
        CHECK(!hid_hold_select(&st, -1));
        CHECK(!hid_hold_select(&st, HID_HOLD_MAX_IFACES));
        hid_hold_set(&st, HID_HOLD_MAX_IFACES, BTN_A);   // out of range: ignored
        CHECK(hid_hold_vector(&st, true) == 0);
    }

    printf("test_hid_hold: %d checks passed, %d failed\n", g_pass, g_fail);
    return g_fail ? 1 : 0;
}
