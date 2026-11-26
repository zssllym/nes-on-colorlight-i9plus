// -----------------------------------------------------------------------------
// cmd_parser.c - pure-C parser for the UART0 console protocol (see cmd_parser.h).
//
// No ESP-IDF, no malloc, no I/O: `cmd_parse()` maps one text line to a `cmd_t`
// and `cmd_ack_text()` maps it back to the canonical ack text.  The firmware
// decides what to *do* with a command; this file only decides what it *means*.
// -----------------------------------------------------------------------------
#include "cmd_parser.h"

#include <stdarg.h>
#include <stdio.h>
#include <string.h>

// ---- tiny tokenizer ---------------------------------------------------------
typedef struct {
    const char *p;
    const char *end;
} cursor_t;

static int is_space(char c)
{
    return c == ' ' || c == '\t';
}

// Return the next whitespace-separated token, or 0 when the line is exhausted.
static int cur_next(cursor_t *c, const char **tok, size_t *tlen)
{
    const char *p = c->p;

    while (p < c->end && is_space(*p)) {
        p++;
    }
    if (p >= c->end) {
        c->p = p;
        return 0;
    }

    const char *s = p;
    while (p < c->end && !is_space(*p)) {
        p++;
    }
    *tok  = s;
    *tlen = (size_t)(p - s);
    c->p  = p;
    return 1;
}

// Case-insensitive compare of an (s, n) token against a NUL-terminated literal.
static int ci_eq(const char *s, size_t n, const char *lit)
{
    size_t i;
    for (i = 0; i < n; i++) {
        char a = s[i];
        char b = lit[i];
        if (a >= 'A' && a <= 'Z') {
            a = (char)(a - 'A' + 'a');
        }
        if (b == '\0' || a != b) {
            return 0;
        }
    }
    return lit[n] == '\0';
}

// ---- number parsing ---------------------------------------------------------
static int parse_udec(const char *s, size_t n, unsigned max, unsigned *out)
{
    unsigned v = 0;
    if (n == 0) {
        return 0;
    }
    for (size_t i = 0; i < n; i++) {
        if (s[i] < '0' || s[i] > '9') {
            return 0;
        }
        v = v * 10u + (unsigned)(s[i] - '0');
        if (v > max) {
            return 0;
        }
    }
    *out = v;
    return 1;
}

static int hex_digit(char c)
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

// Accept 1..3 hex digits (a 12-bit vector) with an optional 0x / 0X prefix.
static int parse_hex12(const char *s, size_t n, unsigned *out)
{
    if (n > 2 && s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) {
        s += 2;
        n -= 2;
    }
    if (n == 0 || n > 3) {
        return 0;
    }
    unsigned v = 0;
    for (size_t i = 0; i < n; i++) {
        int d = hex_digit(s[i]);
        if (d < 0) {
            return 0;
        }
        v = (v << 4) | (unsigned)d;
    }
    if (v > (unsigned)BTN_ALL) {
        return 0;
    }
    *out = v;
    return 1;
}

// ---- button names -----------------------------------------------------------
// Canonical names, in bit order.  This table is the single place where a name
// maps to a bit of the vector the FPGA sees.
static const struct {
    const char *name;
    uint16_t    bits;
} k_canon[] = {
    { "b",      BTN_B      },
    { "y",      BTN_Y      },
    { "select", BTN_SELECT },
    { "start",  BTN_START  },
    { "up",     BTN_UP     },
    { "down",   BTN_DOWN   },
    { "left",   BTN_LEFT   },
    { "right",  BTN_RIGHT  },
    { "a",      BTN_A      },
    { "x",      BTN_X      },
    { "l",      BTN_L      },
    { "r",      BTN_R      },
};

#define K_CANON_N (sizeof k_canon / sizeof k_canon[0])

// Extra spellings that are accepted but never echoed back.
static const struct {
    const char *name;
    uint16_t    bits;
} k_alias[] = {
    { "enter", BTN_START },   // a PC keyboard says "Enter", the pad says START
};

#define K_ALIAS_N (sizeof k_alias / sizeof k_alias[0])

uint16_t btn_from_name(const char *name, size_t len)
{
    if (!name || len == 0) {
        return 0;
    }
    for (size_t i = 0; i < K_CANON_N; i++) {
        if (ci_eq(name, len, k_canon[i].name)) {
            return k_canon[i].bits;
        }
    }
    for (size_t i = 0; i < K_ALIAS_N; i++) {
        if (ci_eq(name, len, k_alias[i].name)) {
            return k_alias[i].bits;
        }
    }
    return 0;
}

const char *btn_to_name(uint16_t bits)
{
    for (size_t i = 0; i < K_CANON_N; i++) {
        if (k_canon[i].bits == bits) {
            return k_canon[i].name;
        }
    }
    return "?";
}

// ---- error helpers ----------------------------------------------------------
static cmd_parse_rc_t fail(cmd_parse_rc_t rc, char *err, size_t errlen,
                           const char *fmt, ...)
{
    if (err && errlen) {
        va_list ap;
        va_start(ap, fmt);
        vsnprintf(err, errlen, fmt, ap);
        va_end(ap);
    }
    return rc;
}

// ---- PRESS / SEQ step -------------------------------------------------------
// A step token is "name" or "name:ms".
static cmd_parse_rc_t parse_step(const char *tok, size_t tlen, cmd_step_t *out,
                                 char *err, size_t errlen)
{
    const char *colon = (const char *)memchr(tok, ':', tlen);
    size_t nlen       = colon ? (size_t)(colon - tok) : tlen;

    uint16_t bits = btn_from_name(tok, nlen);
    if (bits == 0) {
        return fail(CMD_PARSE_BADARG, err, errlen, "unknown button '%.*s'",
                    (int)(nlen > 16 ? 16 : nlen), tok);
    }

    unsigned ms = CMD_PRESS_MS_DEFAULT;
    if (colon) {
        const char *mp = colon + 1;
        size_t      mn = tlen - nlen - 1;
        if (!parse_udec(mp, mn, CMD_PRESS_MS_MAX, &ms) || ms < CMD_PRESS_MS_MIN) {
            return fail(CMD_PARSE_BADARG, err, errlen,
                        "bad duration (1..%u ms)", (unsigned)CMD_PRESS_MS_MAX);
        }
    }

    out->bits = bits;
    out->ms   = (uint16_t)ms;
    return CMD_PARSE_OK;
}

// ---- the actual parser ------------------------------------------------------
cmd_parse_rc_t cmd_parse(const char *line, size_t len, cmd_t *out,
                         char *err, size_t errlen)
{
    if (err && errlen) {
        err[0] = '\0';
    }
    if (!out) {
        return CMD_PARSE_UNKNOWN;
    }
    memset(out, 0, sizeof *out);

    if (!line || len == 0) {
        return fail(CMD_PARSE_UNKNOWN, err, errlen, "empty line");
    }

    // Only printable ASCII (plus tab) may reach a command; anything else means
    // this "line" was not a command, so the caller drops it.
    for (size_t i = 0; i < len; i++) {
        unsigned char ch = (unsigned char)line[i];
        if ((ch < 0x20 || ch > 0x7E) && ch != '\t') {
            return fail(CMD_PARSE_UNKNOWN, err, errlen, "non-printable byte");
        }
    }

    cursor_t    c = { line, line + len };
    const char *tok = NULL;
    size_t      tlen = 0;

    if (!cur_next(&c, &tok, &tlen)) {
        return fail(CMD_PARSE_UNKNOWN, err, errlen, "empty line");
    }

    // ---- PING / CLEAR / STATUS: no arguments --------------------------------
    if (ci_eq(tok, tlen, "ping")) {
        if (cur_next(&c, &tok, &tlen)) {
            return fail(CMD_PARSE_BADARG, err, errlen, "PING takes no arguments");
        }
        out->id = CMD_PING;
        return CMD_PARSE_OK;
    }
    if (ci_eq(tok, tlen, "clear")) {
        if (cur_next(&c, &tok, &tlen)) {
            return fail(CMD_PARSE_BADARG, err, errlen, "CLEAR takes no arguments");
        }
        out->id = CMD_CLEAR;
        return CMD_PARSE_OK;
    }
    if (ci_eq(tok, tlen, "status")) {
        if (cur_next(&c, &tok, &tlen)) {
            return fail(CMD_PARSE_BADARG, err, errlen, "STATUS takes no arguments");
        }
        out->id = CMD_STATUS;
        return CMD_PARSE_OK;
    }

    // ---- BTN <hex12> --------------------------------------------------------
    if (ci_eq(tok, tlen, "btn")) {
        unsigned v;
        if (!cur_next(&c, &tok, &tlen)) {
            return fail(CMD_PARSE_BADARG, err, errlen,
                        "BTN needs a 12-bit hex value, e.g. BTN 020");
        }
        if (!parse_hex12(tok, tlen, &v)) {
            return fail(CMD_PARSE_BADARG, err, errlen,
                        "BTN: bad hex value '%.*s' (1..3 hex digits)",
                        (int)(tlen > 16 ? 16 : tlen), tok);
        }
        if (cur_next(&c, &tok, &tlen)) {
            return fail(CMD_PARSE_BADARG, err, errlen, "BTN takes exactly one value");
        }
        out->id   = CMD_BTN;
        out->bits = (uint16_t)v;
        return CMD_PARSE_OK;
    }

    // ---- HID ON|OFF ---------------------------------------------------------
    if (ci_eq(tok, tlen, "hid")) {
        if (!cur_next(&c, &tok, &tlen)) {
            return fail(CMD_PARSE_BADARG, err, errlen, "HID needs ON or OFF");
        }
        if (ci_eq(tok, tlen, "on")) {
            out->hid_on = true;
        } else if (ci_eq(tok, tlen, "off")) {
            out->hid_on = false;
        } else {
            return fail(CMD_PARSE_BADARG, err, errlen,
                        "HID: expected ON or OFF, got '%.*s'",
                        (int)(tlen > 12 ? 12 : tlen), tok);
        }
        if (cur_next(&c, &tok, &tlen)) {
            return fail(CMD_PARSE_BADARG, err, errlen, "HID takes exactly one argument");
        }
        out->id = CMD_HID;
        return CMD_PARSE_OK;
    }

    // ---- PRESS <name> [ms] --------------------------------------------------
    if (ci_eq(tok, tlen, "press")) {
        if (!cur_next(&c, &tok, &tlen)) {
            return fail(CMD_PARSE_BADARG, err, errlen,
                        "PRESS needs a button, e.g. PRESS down [ms]");
        }
        cmd_parse_rc_t rc = parse_step(tok, tlen, &out->step[0], err, errlen);
        if (rc != CMD_PARSE_OK) {
            return rc;
        }
        out->nsteps = 1;

        // Optional separate duration token; not allowed together with name:ms.
        bool step_had_ms = (memchr(tok, ':', tlen) != NULL);
        if (cur_next(&c, &tok, &tlen)) {
            unsigned ms;
            if (step_had_ms) {
                // "name:ms" plus another token is ambiguous.
                return fail(CMD_PARSE_BADARG, err, errlen,
                            "PRESS: use either <name>:<ms> or <name> <ms>");
            }
            if (!parse_udec(tok, tlen, CMD_PRESS_MS_MAX, &ms) ||
                ms < CMD_PRESS_MS_MIN) {
                return fail(CMD_PARSE_BADARG, err, errlen,
                            "PRESS: bad duration '%.*s' (1..%u ms)",
                            (int)(tlen > 12 ? 12 : tlen), tok,
                            (unsigned)CMD_PRESS_MS_MAX);
            }
            out->step[0].ms = (uint16_t)ms;
            if (cur_next(&c, &tok, &tlen)) {
                return fail(CMD_PARSE_BADARG, err, errlen,
                            "PRESS takes at most <name> [ms]");
            }
        }
        out->id = CMD_PRESS;
        return CMD_PARSE_OK;
    }

    // ---- SEQ <name>[:ms] ... ------------------------------------------------
    if (ci_eq(tok, tlen, "seq")) {
        uint8_t n = 0;
        while (cur_next(&c, &tok, &tlen)) {
            if (n >= CMD_MAX_STEPS) {
                return fail(CMD_PARSE_BADARG, err, errlen,
                            "SEQ: too many steps (max %u)", (unsigned)CMD_MAX_STEPS);
            }
            cmd_parse_rc_t rc = parse_step(tok, tlen, &out->step[n], err, errlen);
            if (rc != CMD_PARSE_OK) {
                return rc;
            }
            n++;
        }
        if (n == 0) {
            return fail(CMD_PARSE_BADARG, err, errlen,
                        "SEQ needs at least one button, e.g. SEQ down down enter");
        }
        out->nsteps = n;
        out->id     = CMD_SEQ;
        return CMD_PARSE_OK;
    }

    return fail(CMD_PARSE_UNKNOWN, err, errlen, "unknown command '%.*s'",
                (int)(tlen > 20 ? 20 : tlen), tok);
}

// ---- ack text ---------------------------------------------------------------
static int append(char *buf, size_t buflen, int n, const char *fmt, ...)
{
    if (n < 0) {
        return n;
    }
    if ((size_t)n >= buflen) {
        return n;
    }
    va_list ap;
    va_start(ap, fmt);
    int w = vsnprintf(buf + n, buflen - (size_t)n, fmt, ap);
    va_end(ap);
    return (w < 0) ? w : n + w;
}

int cmd_ack_text(const cmd_t *c, char *buf, size_t buflen)
{
    if (!buf || buflen == 0) {
        return 0;
    }
    buf[0] = '\0';
    if (!c) {
        return 0;
    }

    switch (c->id) {
    case CMD_PING:
        return append(buf, buflen, 0, "PONG");

    case CMD_CLEAR:
        return append(buf, buflen, 0, "CLEAR");

    case CMD_BTN:
        return append(buf, buflen, 0, "BTN 0x%03X", (unsigned)c->bits);

    case CMD_HID:
        return append(buf, buflen, 0, "HID %s", c->hid_on ? "ON" : "OFF");

    case CMD_PRESS:
        return append(buf, buflen, 0, "PRESS %s %u",
                      btn_to_name(c->step[0].bits), (unsigned)c->step[0].ms);

    case CMD_SEQ: {
        int n = append(buf, buflen, 0, "SEQ");
        for (uint8_t i = 0; i < c->nsteps && i < CMD_MAX_STEPS; i++) {
            n = append(buf, buflen, n, " %s:%u",
                       btn_to_name(c->step[i].bits), (unsigned)c->step[i].ms);
        }
        return n;
    }

    case CMD_STATUS:
        return append(buf, buflen, 0, "STATUS");

    default:
        return 0;
    }
}
