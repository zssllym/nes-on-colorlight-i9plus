// -----------------------------------------------------------------------------
// bridge_buttons.h - the 12-bit button vector shared by the HID decoders and the
//                    UART0 command parser.
//
// Pure C on purpose (no ESP-IDF headers): the command parser is compiled on the
// host for unit tests (see host_test/), so the *same* enum decides what a button
// name means on the wire and what the HID decoder emits in the 60 Hz UART frame.
//
// SNES order, active high.  Must match rtl/input/uart_btn.v and docs/input-bridge.md:
//
//     [0] B   [1] Y   [2] SELECT  [3] START   [4] UP   [5] DOWN
//     [6] LEFT  [7] RIGHT  [8] A   [9] X       [10] L  [11] R
//
// The FPGA frame is  0xA5 | vec[7:0] | {4'b0, vec[11:8]} | lo^hi^0x5A.
// -----------------------------------------------------------------------------
#ifndef BRIDGE_BUTTONS_H
#define BRIDGE_BUTTONS_H

#include <stdint.h>

enum {
    BTN_B      = 1u << 0,
    BTN_Y      = 1u << 1,
    BTN_SELECT = 1u << 2,
    BTN_START  = 1u << 3,
    BTN_UP     = 1u << 4,
    BTN_DOWN   = 1u << 5,
    BTN_LEFT   = 1u << 6,
    BTN_RIGHT  = 1u << 7,
    BTN_A      = 1u << 8,
    BTN_X      = 1u << 9,
    BTN_L      = 1u << 10,
    BTN_R      = 1u << 11,
    BTN_ALL    = 0xFFFu,
};

#endif // BRIDGE_BUTTONS_H
