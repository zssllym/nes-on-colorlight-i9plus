// -----------------------------------------------------------------------------
// cmd_parser.h - line protocol accepted on the ESP32-S3 console UART0, so a PC
//                can inject button presses into the FPGA without a human.
//
// This module is deliberately *pure C*: it only turns one NUL-free text line
// into a `cmd_t` (and a `cmd_t` back into the canonical ack text).  Everything
// that needs a UART, a timer or the 60 Hz frame sender lives in
// usb_bridge_main.c, which means the parser can be unit-tested on a PC
// (host_test/) without ESP-IDF.
//
// Wire format: newline ('\n' or '\r') terminated ASCII lines, case-insensitive,
// tokens separated by spaces/tabs.  Every accepted line is answered with
//
//     \nACK: <body>\n
//
// on UART0 at 115200 8N1, e.g.  "ACK: PRESS down 150".  A rejected line answers
// "ACK: ERR <reason>".  Bytes that are not printable ASCII make the whole line
// be silently dropped (never answered), so binary junk on the console cannot
// wedge the command task.
//
//   PING                     -> ACK: PONG
//   BTN <hex12>              -> ACK: BTN 0x020      (hold until changed)
//   PRESS <name> [ms]        -> ACK: PRESS down 150 (default 150 ms)
//   SEQ <name>[:ms] ...      -> ACK: SEQ down down enter
//   CLEAR                    -> ACK: CLEAR
//   STATUS                   -> ACK: STATUS tx=... hist=...
//   HID ON|OFF               -> ACK: HID OFF
//
// Names: up down left right a b select start  (+ enter = start, + y x l r)
// -----------------------------------------------------------------------------
#ifndef CMD_PARSER_H
#define CMD_PARSER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "bridge_buttons.h"

// Longest accepted command line, excluding the line terminator.  Anything longer
// is dropped (and answered with one "ERR line too long").
#define CMD_LINE_MAX        96

// Maximum number of steps in one SEQ.
#define CMD_MAX_STEPS       8

// Default / allowed press durations.
#define CMD_PRESS_MS_DEFAULT 150u
#define CMD_PRESS_MS_MIN     1u
#define CMD_PRESS_MS_MAX     10000u

// Gap inserted between two SEQ steps (fixed).
#define CMD_SEQ_GAP_MS       150u

typedef enum {
    CMD_PING = 0,
    CMD_BTN,
    CMD_PRESS,
    CMD_SEQ,
    CMD_CLEAR,
    CMD_STATUS,
    CMD_HID,
} cmd_id_t;

typedef struct {
    uint16_t bits;      // button vector for this step (one bit for named steps)
    uint16_t ms;        // how long to assert it
} cmd_step_t;

typedef struct {
    cmd_id_t   id;
    uint16_t   bits;    // CMD_BTN: the vector to hold
    bool       hid_on;  // CMD_HID: new state of the USB-HID input path
    uint8_t    nsteps;  // CMD_PRESS: 1, CMD_SEQ: 1..CMD_MAX_STEPS
    cmd_step_t step[CMD_MAX_STEPS];
} cmd_t;

typedef enum {
    CMD_PARSE_OK = 0,   // *out is filled, execute it
    CMD_PARSE_UNKNOWN,  // not a command word at all  -> reply ERR
    CMD_PARSE_BADARG,   // known command, bad arguments -> reply ERR
} cmd_parse_rc_t;

// Parse one line (len bytes, no terminator).  On CMD_PARSE_UNKNOWN /
// CMD_PARSE_BADARG a human-readable reason is placed in err (may be NULL).
cmd_parse_rc_t cmd_parse(const char *line, size_t len, cmd_t *out,
                         char *err, size_t errlen);

// Canonical body of the ack for commands with fixed text (everything except
// CMD_STATUS, which needs live counters and is formatted by the firmware).
// Returns the number of characters written (as snprintf).
int cmd_ack_text(const cmd_t *c, char *buf, size_t buflen);

// "down" -> BTN_DOWN.  Returns 0 for an unknown name.
uint16_t btn_from_name(const char *name, size_t len);

// BTN_DOWN -> "down" (canonical spelling).  Returns "?" for 0 or a combination.
const char *btn_to_name(uint16_t bits);

#endif // CMD_PARSER_H
