// -----------------------------------------------------------------------------
// hid_hold.h - per-interface HID button cache: policy, without a clock.
//
// The bridge has to remember the button vector of the HID report it decoded, for
// two reasons:
//   * a keyboard sends a report only when its state CHANGES (and this firmware
//     even asks for that explicitly with SET_IDLE duration=0), so between a
//     press and the matching release there is *nothing* on the bus - the cached
//     vector is the only truth we have;
//   * DECODED reports are 12-bit button vectors, not the raw report, so a bit
//     cannot be re-derived from the last report without decoding it twice.
//
// ⚠ THERE IS DELIBERATELY NO TIMEOUT IN THIS MODULE.  A quiet HID interface does
//   NOT mean "the key was released": for a keyboard, quiet is the *normal* state
//   while a key is held.  A "no report for N ms -> release everything" rule
//   therefore turns every held key into a single 1-frame tap: hold Left and the
//   character takes one step and stops.  That rule was in this firmware once
//   (RPT_TIMEOUT_US = 300 ms) as a guard against the composite-device stuck-bit
//   bug; that bug is really caused by ORing several HID interfaces of one
//   keyboard together, and is fixed for good by the "only one interface is the
//   input source" rule below.  Liveness is handled by events instead of a
//   clock: HID_HOST_INTERFACE_EVENT_DISCONNECTED (unplug / device gone) and the
//   console's `HID OFF` both call hid_hold_forget_*().
//
// The struct is a plain C value type with no ESP-IDF dependency, so the exact
// code that runs on the ESP32-S3 is also compiled and exercised on the PC by
// host_test/test_hid_hold.c - including the "a held vector never expires" test,
// which is possible precisely because no function here takes a timestamp.
// -----------------------------------------------------------------------------
#ifndef HID_HOLD_H
#define HID_HOLD_H

#include <stdbool.h>
#include <stdint.h>

#include "bridge_buttons.h"

// One slot per HID interface.  Keyboards/pads expose 1-2; a composite device
// can expose up to 4 (keyboard + consumer control + vendor ...), and the low
// bits of bInterfaceNumber index this array.
#define HID_HOLD_MAX_IFACES 4

typedef struct {
    uint16_t btn[HID_HOLD_MAX_IFACES];  // last decoded vector, per interface
    int      active_ifc;               // the ONE source, or -1 for "none yet"
} hid_hold_t;

static inline void hid_hold_init(hid_hold_t *s)
{
    for (int i = 0; i < HID_HOLD_MAX_IFACES; i++) {
        s->btn[i] = 0;
    }
    s->active_ifc = -1;
}

static inline bool hid_hold_iface_valid(int ifc)
{
    return ifc >= 0 && ifc < HID_HOLD_MAX_IFACES;
}

// The vector the USB side contributes to the 60 Hz frame.
//
// `enabled` is the console's HID ON/OFF switch.  Note what is *not* here: any
// notion of "the last report was long ago".  A held key stays held until a
// report says otherwise, the interface disconnects, or HID is switched off.
static inline uint16_t hid_hold_vector(const hid_hold_t *s, bool enabled)
{
    if (!enabled || !hid_hold_iface_valid(s->active_ifc)) {
        return 0;
    }
    return s->btn[s->active_ifc];
}

// Offer `ifc` as the input source.  Returns true if it is (or just became) the
// active interface; false if another interface already owns the input and this
// one must be ignored.  This single-winner rule is what makes a composite
// keyboard safe: an auxiliary interface (consumer control, vendor page) can
// latch a bogus bit in its own slot and it simply never reaches the NES.
static inline bool hid_hold_select(hid_hold_t *s, int ifc)
{
    if (!hid_hold_iface_valid(ifc)) {
        return false;
    }
    if (s->active_ifc < 0) {
        s->active_ifc = ifc;
    }
    return s->active_ifc == ifc;
}

// Store the decoded vector for an interface (called only for the active one).
static inline void hid_hold_set(hid_hold_t *s, int ifc, uint16_t vec)
{
    if (hid_hold_iface_valid(ifc)) {
        s->btn[ifc] = vec;
    }
}

// The interface went away (unplug): drop its buttons and free the slot so the
// next device that reports can become the input source.
static inline void hid_hold_forget_iface(hid_hold_t *s, int ifc)
{
    if (!hid_hold_iface_valid(ifc)) {
        return;
    }
    s->btn[ifc] = 0;
    if (s->active_ifc == ifc) {
        s->active_ifc = -1;
    }
}

// Console `HID OFF`: forget every cached vector (the USB host keeps running).
// Without this, a key that was down when HID was muted could reappear as a
// stuck button on `HID ON`, because a keyboard will not repeat it until its
// state changes again.
static inline void hid_hold_forget_all(hid_hold_t *s)
{
    for (int i = 0; i < HID_HOLD_MAX_IFACES; i++) {
        s->btn[i] = 0;
    }
}

#endif // HID_HOLD_H
