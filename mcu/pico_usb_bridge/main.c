// -----------------------------------------------------------------------------
// Input bridge firmware: USB gamepad/keyboard -> UART -> FPGA NES core.
//
// Target: Raspberry Pi Pico (RP2040) or Pico 2 (RP2350), Pico SDK + TinyUSB host
//         + Pico-PIO-USB (gives a USB host port on any two GPIOs).
//
//   git clone https://github.com/sekigon-gonnoc/Pico-PIO-USB
//   # put it in your pico-sdk project as a submodule/CMake add_subdirectory
//
// Why Pico rather than ESP32-S3: the TinyUSB host HID API is one callback
// (`tuh_hid_report_received_cb`) whereas ESP-IDF's usb_host API needs a task, a
// client registration and a descriptor walk.  Both work; this is just far less
// code.  (ESP32-S3 is the better choice if you later want BLE controllers.)
//
// What this does
//   1. enumerates the pad as a USB HID device (both the Flydigi Vader 4 Pro and
//      Machenike pads expose a standard HID gamepad in **DInput** mode - see
//      docs/input-bridge.md for how to switch them),
//   2. turns its report into the 12-bit SNES-order vector the FPGA expects,
//   3. streams 4-byte frames at 60 Hz over UART0 TX (GP0), 115200 8N1.
//
// Wire:  Pico GP0 (TX) --> board exter_io1 pin 4 (FPGA ball W17), plus GND.
//        Do NOT power the Pico from the board; use its own USB.
//
// Frame (identical to rtl/input/uart_btn.v):
//   0xA5 | buttons[7:0] | {4'b0,buttons[11:8]} | lo^hi^0x5A
//   buttons: [0]B [1]Y [2]SELECT [3]START [4]UP [5]DOWN [6]LEFT [7]RIGHT [8]A [9]X [10]L [11]R
//
// Modes
//   -DRPT_DUMP=1   print every HID report as hex instead of sending UART.  Use
//                  this first to learn your pad's layout, then fix remap_report().
// -----------------------------------------------------------------------------
#include <stdio.h>
#include <string.h>

#include "pico/stdlib.h"
#include "hardware/uart.h"
#include "pico/multicore.h"
#include "pio_usb.h"
#include "tusb.h"

#ifndef RPT_DUMP
#define RPT_DUMP 0
#endif

// ---- button vector, SNES order ---------------------------------------------
enum {
    BTN_B = 1u << 0,  BTN_Y = 1u << 1,  BTN_SELECT = 1u << 2, BTN_START = 1u << 3,
    BTN_UP = 1u << 4, BTN_DOWN = 1u << 5, BTN_LEFT = 1u << 6, BTN_RIGHT = 1u << 7,
    BTN_A = 1u << 8,  BTN_X = 1u << 9,  BTN_L = 1u << 10,     BTN_R = 1u << 11,
};

static volatile uint16_t g_buttons = 0;   // last decoded state
static volatile bool     g_connected = false;

// -----------------------------------------------------------------------------
// Report -> button vector.
//
// This is the part that depends on the pad.  It assumes the very common generic
// HID gamepad layout that DInput pads use:
//
//   byte 0..1  X axis      (0..255 or -32768..32767, we handle 8-bit here)
//   byte 2..3  Y axis
//   ...
//   byte 6     hat switch  (0=N 1=NE 2=E ... 7=NW, 8 or 0xF = centred)
//   byte 7..   buttons, bit0 = first button
//
// Run with -DRPT_DUMP=1, press every button one at a time, and adjust to match.
// -----------------------------------------------------------------------------
static uint16_t remap_report(uint8_t const *r, uint16_t len) {
    uint16_t b = 0;

    if (len < 8) return 0;   // not a gamepad-shaped report

    // hat switch -> d-pad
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
        default: break;      // centred
    }

    // buttons: typical DInput order is 1,2,3,4,L1,R1,L2,R2,Select,Start,...
    uint8_t b0 = r[7], b1 = (len > 8) ? r[8] : 0;
    if (b0 & 0x01) b |= BTN_A;        // 1
    if (b0 & 0x02) b |= BTN_B;        // 2
    if (b0 & 0x04) b |= BTN_X;        // 3
    if (b0 & 0x08) b |= BTN_Y;        // 4
    if (b0 & 0x10) b |= BTN_L;        // 5 / L1
    if (b0 & 0x20) b |= BTN_R;        // 6 / R1
    if (b0 & 0x40) b |= BTN_SELECT;   // 7
    if (b0 & 0x80) b |= BTN_START;    // 8
    if (b1 & 0x01) b |= BTN_L;        // 9  / L2
    if (b1 & 0x02) b |= BTN_R;        // 10 / R2
    return b;
}

// ---- TinyUSB host callbacks -------------------------------------------------
void tuh_hid_mount_cb(uint8_t dev_addr, uint8_t instance, uint8_t const *desc_report, uint16_t desc_len) {
    (void)desc_report; (void)desc_len;
    g_connected = true;
    printf("HID mounted dev=%d inst=%d\n", dev_addr, instance);
    tuh_hid_receive_report(dev_addr, instance);
}

void tuh_hid_umount_cb(uint8_t dev_addr, uint8_t instance) {
    (void)dev_addr; (void)instance;
    g_connected = false;
    g_buttons   = 0;
    printf("HID unmounted\n");
}

void tuh_hid_report_received_cb(uint8_t dev_addr, uint8_t instance, uint8_t const *report, uint16_t len) {
#if RPT_DUMP
    printf("rpt(%2u):", len);
    for (uint16_t i = 0; i < len; i++) printf(" %02X", report[i]);
    printf("\n");
#else
    g_buttons = remap_report(report, len);
#endif
    tuh_hid_receive_report(dev_addr, instance);
}

// ---- UART frame -------------------------------------------------------------
static void send_frame(uint16_t b) {
    uint8_t lo  = b & 0xFF;
    uint8_t hi  = (b >> 8) & 0x0F;
    uint8_t chk = lo ^ hi ^ 0x5A;
    uart_putc_raw(uart0, 0xA5);
    uart_putc_raw(uart0, lo);
    uart_putc_raw(uart0, hi);
    uart_putc_raw(uart0, chk);
}

// ---- core 0: UART sender, 60 Hz resend so the FPGA link never times out -----
static void uart_task(void) {
    uart_init(uart0, 115200);
    gpio_set_function(0, GPIO_FUNC_UART);   // TX on GP0
    uart_set_format(uart0, 8, 1, UART_PARITY_NONE);
    uart_set_fifo_enabled(uart0, false);

    while (true) {
        send_frame(g_buttons);
        sleep_ms(16);
    }
}

int main(void) {
    stdio_init_all();

    // Pico-PIO-USB uses GP16/GP17 for D+/D- in this configuration.
    pio_usb_configuration_t pio_cfg = PIO_USB_DEFAULT_CONFIG;
    pio_cfg.pin_dp = 16;
    tuh_configure(0, TUH_CFGID_RPI_PIO_USB_CONFIGURATION, &pio_cfg);
    tuh_init(0);

    multicore_reset_core1();
    multicore_launch_core1(uart_task);      // UART runs on core 1

    while (true) {
        tuh_task();                         // USB host on core 0
    }
}
