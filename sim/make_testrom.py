#!/usr/bin/env python3
"""Generate the harness' own minimal NES ROM: a joypad/backdrop test.

Why: blargg's test ROMs are great for proving that CPU+PPU+MMC1 work, but they
take hundreds of frames before they react to anything.  This 24 KB NROM
(mapper 0) program is aimed at the harness:

  * it boots in ~5 frames, needs no CHR data (rendering stays off),
  * it programs palette entry 0 ($3F00, the backdrop colour) from the state of
    joypad 1's A button and re-polls forever,
  * so a harness sampling the PPU's `color` output sees a *flat* screen whose
    palette index is 0x12 (no A) or 0x16 (A "pressed" as the core sees it).

That makes it a fast, fully reproducible test for
  - CPU reset/vectors/branches (read $2002, poll vblank),
  - PPU $2006/$2007 palette writes and backdrop output,
  - the joypad shift-register path in the harness (sim_top.sv) end to end,
  - the golden-frame checksum machinery in sim_main.cpp.

The init sequence is deliberately the canonical one (wait two vblanks before
touching $2000/$2001).  Writing PPUMASK in the first few cycles after reset is
dropped by this core, and because PaletteRam has non-zero power-on defaults
(palette[1]=$2C ...) that leaves rendering enabled and shows garbage instead of
the backdrop - which is exactly how this ROM was debugged.

Polarity note: on the CPU data bus a pressed NES button reads as 1 ($4016
bit0; the console inverts the pad's raw active-low output), which is exactly
what the harness' active-high `joy1_buttons` mask feeds into nestang's joypad
shift register.  So the core reports 1 for a button the harness marks as
pressed: with `-b 0x01` this ROM shows palette 0x16, with no buttons 0x12.

Usage:  make_testrom.py [output.nes]      (default: ../roms/joypad_test.nes)
"""

import sys

BASE = 0x8000

# ---------------------------------------------------------------------------
# tiny two-pass assembler for the handful of instructions used here
# ---------------------------------------------------------------------------
class Asm:
    def __init__(self):
        self.items = []      # list of (mnemonic, operand, label)
        self.labels = {}
        self.pc = 0

    def label(self, name):
        self.labels[name] = self.pc

    def emit(self, size, data, mnem=None):
        self.items.append((bytes(data), size))
        self.pc += size

    # instructions ---------------------------------------------------------
    def sei(self):   self.emit(1, [0x78])
    def cld(self):   self.emit(1, [0xD8])
    def txs(self):   self.emit(1, [0x9A])
    def clc(self):   self.emit(1, [0x18])
    def asl_a(self): self.emit(1, [0x0A])
    def pha(self):   self.emit(1, [0x48])
    def pla(self):   self.emit(1, [0x68])
    def ldx_imm(self, v): self.emit(2, [0xA2, v & 0xFF])
    def lda_imm(self, v): self.emit(2, [0xA9, v & 0xFF])
    def and_imm(self, v): self.emit(2, [0x29, v & 0xFF])
    def adc_imm(self, v): self.emit(2, [0x69, v & 0xFF])
    def sta_abs(self, a): self.emit(3, [0x8D, a & 0xFF, (a >> 8) & 0xFF])
    def lda_abs(self, a): self.emit(3, [0xAD, a & 0xFF, (a >> 8) & 0xFF])
    def bit_abs(self, a): self.emit(3, [0x2C, a & 0xFF, (a >> 8) & 0xFF])
    def cmp_zp(self, a):   self.emit(2, [0xC5, a & 0xFF])
    def sta_zp(self, a):   self.emit(2, [0x85, a & 0xFF])

    def beq(self, label):
        self.items.append((('beq', label), 2))
        self.pc += 2

    def bpl(self, label):
        # relative branch, patched in pass 2
        self.items.append((('bpl', label), 2))
        self.pc += 2

    def jmp(self, label):
        self.items.append((('jmp', label), 3))
        self.pc += 3

    def assemble(self):
        out = bytearray()
        for data, size in self.items:
            if isinstance(data, bytes):
                out += data
            elif data[0] in ('bpl', 'beq'):
                opcode = 0x10 if data[0] == 'bpl' else 0xF0
                target = BASE + self.labels[data[1]]
                pc_next = BASE + len(out) + 2
                rel = target - pc_next
                assert -128 <= rel <= 127, f"branch out of range: {rel}"
                out += bytes([opcode, rel & 0xFF])
            elif data[0] == 'jmp':
                target = BASE + self.labels[data[1]]
                out += bytes([0x4C, target & 0xFF, (target >> 8) & 0xFF])
            else:
                raise AssertionError(data)
        return out


def build_program() -> bytes:
    a = Asm()
    a.sei()
    a.cld()
    a.ldx_imm(0xFF)
    a.txs()

    # canonical NES init: wait for two vblanks before touching $2000/$2001
    a.label('wait1')
    a.bit_abs(0x2002)
    a.bpl('wait1')
    a.label('wait2')
    a.bit_abs(0x2002)
    a.bpl('wait2')

    a.lda_imm(0x00)
    a.sta_abs(0x2000)          # PPUCTRL  = 0, NMI off
    a.sta_abs(0x2001)          # PPUMASK  = 0, rendering off -> backdrop only

    a.label('loop')
    # strobe joypad 1 and shift out the A button
    a.lda_imm(0x01)
    a.sta_abs(0x4016)          # strobe high
    a.lda_imm(0x00)
    a.sta_abs(0x4016)          # strobe low -> latch
    a.lda_abs(0x4016)          # first bit shifted out = A
    a.and_imm(0x01)
    a.asl_a()
    a.asl_a()                  # 0 or 4
    a.clc()
    a.adc_imm(0x12)            # $12 (not pressed) or $16 (pressed)
    a.cmp_zp(0x00)             # unchanged since last write?
    a.beq('loop')              # yes -> leave PPUADDR alone (see note below)
    a.sta_zp(0x00)             # remember what we displayed

    a.pha()
    a.lda_imm(0x00)
    a.sta_abs(0x2000)
    a.sta_abs(0x2001)          # keep rendering off, even if something poked it
    a.lda_imm(0x3F)
    a.sta_abs(0x2006)          # PPUADDR high
    a.lda_imm(0x00)
    a.sta_abs(0x2006)          # PPUADDR low = $3F00 (palette entry 0, backdrop)
    a.pla()
    a.sta_abs(0x2007)          # palette[0] = colour
    # Point PPUADDR back at the nametable.  Not cosmetic: with rendering off
    # this core takes the backdrop colour from palette[PPUADDR[4:0]] whenever
    # PPUADDR is in $3Fxx (see README "Defects"), so leaving it at $3F01 after
    # the write would display palette[1] ($2C) instead of the backdrop.
    a.lda_imm(0x00)
    a.sta_abs(0x2006)
    a.sta_abs(0x2006)
    a.jmp('loop')
    return a.assemble()


def build_rom() -> bytes:
    code = build_program()
    PRG = bytearray(0x4000)
    PRG[0:len(code)] = code
    # 6502 vectors at $FFFA..$FFFF live at PRG offset 0x3FFA..0x3FFF
    PRG[0x3FFA:0x4000] = bytes([
        0x00, 0x80,   # NMI      -> $8000 (unused, NMI disabled)
        0x00, 0x80,   # RESET    -> $8000
        0x00, 0x80,   # IRQ/BRK  -> $8000
    ])

    CHR = bytearray(0x2000)          # CHR ROM, unused (rendering stays off)

    header = bytes([
        0x4E, 0x45, 0x53, 0x1A,   # "NES\x1a"
        1,                        # 1 x 16 KB PRG
        1,                        # 1 x 8 KB CHR
        0x00,                     # flags6: mapper 0, horizontal mirroring
        0x00,                     # flags7
    ] + [0x00] * 8)

    return header + bytes(PRG) + bytes(CHR)


def main() -> int:
    dst = sys.argv[1] if len(sys.argv) > 1 else "../roms/joypad_test.nes"
    out = build_rom()
    with open(dst, "wb") as f:
        f.write(out)
    print(f"wrote {dst}: {len(out)} bytes "
          f"(16 header + 16384 PRG + 8192 CHR), mapper 0")
    print(f"  program: {len(build_program())} bytes at $8000")
    print(f"  verilator -DINES_BYTES={len(out)}")
    print("  expected: flat screen, palette index 0x12 with no buttons, "
          "0x16 with A pressed (-b 0x01 or -P <frame>:0x01)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
