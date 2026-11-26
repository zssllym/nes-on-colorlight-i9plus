// -----------------------------------------------------------------------------
// test_cmd_parser.c - host-side unit test for the console command parser.
//
// The parser (main/cmd_parser.c) is pure C, so it can be compiled and exercised
// on the PC - no ESP32, no UART, no FPGA.  This is the "cannot flash" safety net:
// it proves the byte-level line protocol before the lead agent flashes anything.
//
// Run it with:   ./host_test/run.sh
// -----------------------------------------------------------------------------
#include <stdio.h>
#include <string.h>

#include "cmd_parser.h"

static int g_fail;
static int g_pass;

#define CHECK(cond)                                                            \
    do {                                                                       \
        if (cond) {                                                            \
            g_pass++;                                                          \
        } else {                                                               \
            g_fail++;                                                          \
            printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);              \
        }                                                                      \
    } while (0)

// Parse `line` and require it to be accepted, returning the resulting command id.
static cmd_id_t expect_ok(const char *line, cmd_t *out)
{
    char err[96] = { 0 };
    cmd_parse_rc_t rc = cmd_parse(line, strlen(line), out, err, sizeof err);
    if (rc != CMD_PARSE_OK) {
        g_fail++;
        printf("FAIL: '%s' -> rc=%d err='%s' (expected OK)\n", line, (int)rc, err);
        return (cmd_id_t)-1;
    }
    g_pass++;
    return out->id;
}

static void expect_rc(const char *line, cmd_parse_rc_t want)
{
    cmd_t c;
    char err[96] = { 0 };
    cmd_parse_rc_t rc = cmd_parse(line, strlen(line), &c, err, sizeof err);
    if (rc != want) {
        g_fail++;
        printf("FAIL: '%s' -> rc=%d (want %d) err='%s'\n", line, (int)rc, (int)want, err);
        return;
    }
    if (want != CMD_PARSE_OK && err[0] == '\0') {
        g_fail++;
        printf("FAIL: '%s' produced no error text\n", line);
        return;
    }
    g_pass++;
}

static void expect_ack(const char *line, const char *want)
{
    cmd_t c;
    char err[96] = { 0 };
    char ack[128] = { 0 };
    cmd_parse_rc_t rc = cmd_parse(line, strlen(line), &c, err, sizeof err);
    if (rc != CMD_PARSE_OK) {
        g_fail++;
        printf("FAIL: '%s' -> rc=%d err='%s'\n", line, (int)rc, err);
        return;
    }
    cmd_ack_text(&c, ack, sizeof ack);
    if (strcmp(ack, want) != 0) {
        g_fail++;
        printf("FAIL: '%s' ack='%s' want='%s'\n", line, ack, want);
        return;
    }
    g_pass++;
}

int main(void)
{
    cmd_t c;

    // ---- PING / CLEAR / STATUS ---------------------------------------------
    CHECK(expect_ok("PING", &c) == CMD_PING);
    CHECK(expect_ok("ping", &c) == CMD_PING);
    CHECK(expect_ok("  PiNg  ", &c) == CMD_PING);          // padded + mixed case
    CHECK(expect_ok("\tping\t", &c) == CMD_PING);
    CHECK(expect_ok("CLEAR", &c) == CMD_CLEAR);
    CHECK(expect_ok("clear", &c) == CMD_CLEAR);
    CHECK(expect_ok("STATUS", &c) == CMD_STATUS);

    // ---- BTN ---------------------------------------------------------------
    CHECK(expect_ok("BTN 020", &c) == CMD_BTN);
    CHECK(c.bits == BTN_DOWN);
    CHECK(expect_ok("btn 020", &c) == CMD_BTN);
    CHECK(c.bits == BTN_DOWN);
    CHECK(expect_ok("BTN 2FF", &c) == CMD_BTN);
    CHECK(c.bits == 0x2FF);
    CHECK(expect_ok("BTN 0", &c) == CMD_BTN);
    CHECK(c.bits == 0);
    CHECK(expect_ok("BTN 0x010", &c) == CMD_BTN);
    CHECK(c.bits == BTN_UP);
    CHECK(expect_ok("BTN FFF", &c) == CMD_BTN);
    CHECK(c.bits == BTN_ALL);

    expect_rc("BTN", CMD_PARSE_BADARG);          // missing value
    expect_rc("BTN 1000", CMD_PARSE_BADARG);     // 4 digits > 12 bits
    expect_rc("BTN zz", CMD_PARSE_BADARG);
    expect_rc("BTN 020 001", CMD_PARSE_BADARG);  // one value only
    expect_rc("BTN -1", CMD_PARSE_BADARG);

    // ---- PRESS -------------------------------------------------------------
    CHECK(expect_ok("PRESS down", &c) == CMD_PRESS);
    CHECK(c.nsteps == 1 && c.step[0].bits == BTN_DOWN && c.step[0].ms == 150);
    CHECK(expect_ok("press DOWN 200", &c) == CMD_PRESS);
    CHECK(c.step[0].bits == BTN_DOWN && c.step[0].ms == 200);
    CHECK(expect_ok("PRESS enter", &c) == CMD_PRESS);
    CHECK(c.step[0].bits == BTN_START);
    CHECK(expect_ok("PRESS start 40", &c) == CMD_PRESS);
    CHECK(c.step[0].bits == BTN_START && c.step[0].ms == 40);
    CHECK(expect_ok("PRESS down:120", &c) == CMD_PRESS);
    CHECK(c.step[0].ms == 120);
    CHECK(expect_ok("PRESS a 1", &c) == CMD_PRESS);
    CHECK(c.step[0].bits == BTN_A && c.step[0].ms == 1);
    CHECK(expect_ok("PRESS select 10000", &c) == CMD_PRESS);
    CHECK(c.step[0].ms == 10000);
    // every name maps to exactly one enum bit
    CHECK(btn_from_name("up", 2) == BTN_UP);
    CHECK(btn_from_name("right", 5) == BTN_RIGHT);
    CHECK(btn_from_name("b", 1) == BTN_B);
    CHECK(btn_from_name("y", 1) == BTN_Y);
    CHECK(btn_from_name("x", 1) == BTN_X);
    CHECK(btn_from_name("l", 1) == BTN_L);
    CHECK(btn_from_name("r", 1) == BTN_R);
    CHECK(btn_from_name("nope", 4) == 0);
    CHECK(strcmp(btn_to_name(BTN_SELECT), "select") == 0);
    CHECK(strcmp(btn_to_name(BTN_START), "start") == 0);   // enter -> start
    CHECK(strcmp(btn_to_name(0), "?") == 0);

    expect_rc("PRESS", CMD_PARSE_BADARG);
    expect_rc("PRESS foo", CMD_PARSE_BADARG);
    expect_rc("PRESS down 0", CMD_PARSE_BADARG);       // 0 ms not allowed
    expect_rc("PRESS down abc", CMD_PARSE_BADARG);
    expect_rc("PRESS down 10001", CMD_PARSE_BADARG);   // over the cap
    expect_rc("PRESS down down 100", CMD_PARSE_BADARG);
    expect_rc("PRESS down:100 200", CMD_PARSE_BADARG);

    // ---- SEQ ---------------------------------------------------------------
    CHECK(expect_ok("SEQ down down enter", &c) == CMD_SEQ);
    CHECK(c.nsteps == 3);
    CHECK(c.step[0].bits == BTN_DOWN && c.step[0].ms == 150);
    CHECK(c.step[1].bits == BTN_DOWN && c.step[1].ms == 150);
    CHECK(c.step[2].bits == BTN_START && c.step[2].ms == 150);
    CHECK(expect_ok("seq up:80 down:90 start:40", &c) == CMD_SEQ);
    CHECK(c.nsteps == 3 && c.step[0].ms == 80 && c.step[1].ms == 90 && c.step[2].ms == 40);
    CHECK(expect_ok("SEQ up", &c) == CMD_SEQ);
    CHECK(c.nsteps == 1);
    // 8 steps is fine, 9 is not
    CHECK(expect_ok("SEQ up down left right a b select start", &c) == CMD_SEQ);
    CHECK(c.nsteps == CMD_MAX_STEPS);
    expect_rc("SEQ up down left right a b select start enter", CMD_PARSE_BADARG);
    expect_rc("SEQ", CMD_PARSE_BADARG);
    expect_rc("SEQ down:", CMD_PARSE_BADARG);
    expect_rc("SEQ down:0", CMD_PARSE_BADARG);

    // ---- HID ---------------------------------------------------------------
    CHECK(expect_ok("HID ON", &c) == CMD_HID && c.hid_on == true);
    CHECK(expect_ok("hid off", &c) == CMD_HID && c.hid_on == false);
    CHECK(expect_ok("HID On", &c) == CMD_HID && c.hid_on == true);
    expect_rc("HID", CMD_PARSE_BADARG);
    expect_rc("HID yes", CMD_PARSE_BADARG);
    expect_rc("HID ON OFF", CMD_PARSE_BADARG);

    // ---- junk / unknown ----------------------------------------------------
    expect_rc("PONG", CMD_PARSE_UNKNOWN);
    expect_rc("HELLO", CMD_PARSE_UNKNOWN);
    expect_rc("", CMD_PARSE_UNKNOWN);
    expect_rc("PING extra", CMD_PARSE_BADARG);
    expect_rc("CLEAR now", CMD_PARSE_BADARG);
    {
        // non-printable byte anywhere on the line -> garbage, dropped
        char junk[] = { 'P', 'I', (char)0x00, 'G' };
        expect_rc(junk, CMD_PARSE_UNKNOWN);
        const char *bin = "BTN \xA5\x20";
        cmd_t cc;
        char err[64];
        CHECK(cmd_parse(bin, strlen(bin), &cc, err, sizeof err) == CMD_PARSE_UNKNOWN);
    }

    // ---- ack text goldens (what the host looks for after "ACK: ") ----------
    expect_ack("PING", "PONG");
    expect_ack("CLEAR", "CLEAR");
    expect_ack("BTN 020", "BTN 0x020");
    expect_ack("BTN FFF", "BTN 0xFFF");
    expect_ack("HID off", "HID OFF");
    expect_ack("PRESS down", "PRESS down 150");
    expect_ack("PRESS enter 200", "PRESS start 200");
    expect_ack("SEQ down down enter", "SEQ down:150 down:150 start:150");

    printf("%s: %d passed, %d failed\n", g_fail ? "FAILED" : "PASSED", g_pass, g_fail);
    return g_fail ? 1 : 0;
}
