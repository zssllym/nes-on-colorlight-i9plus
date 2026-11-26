# Derived timing numbers for the NES->HDMI framebuffer (read-only analysis).
# Constants read from the RTL:
#   rtl/board/clk_gen.v              : PLL integer plan (VCO, divides)
#   rtl/vendor/nestang/hdmi2/hdmi.sv : frame_width/frame_height per VIDEO_ID_CODE
#   rtl/vendor/nestang/nes.v         : div_ppu_n = 5'd4  (PPU dot = clk_nes/4)
#   rtl/vendor/nestang/ppu.v         : ClockGen 262 lines x 341 dots (341/340 on odd frames)
from fractions import Fraction as F

REF = F(25, 1)                       # MHz reference on K4
DOTS_PER_FRAME = F(893415, 10)       # (262*341 + 262*341 - 1)/2 = 89341.5 dots (short-frame average)

def plan(name, mult, div_nes, div_pix, vid, fw, fh):
    vco     = REF * mult
    clk_nes = vco / div_nes
    clk_pix = vco / div_pix
    to      = F(fw * fh, 1) / clk_pix                      # output frame period, us
    ts      = DOTS_PER_FRAME * 4 / clk_nes                 # source frame period, us (dot = 4 clk_nes)
    ro, rs  = 1 / to * 1e6, 1 / ts * 1e6
    print(f"--- {name} ---")
    print(f"  VCO {float(vco):9.3f} MHz   clk_nes {float(clk_nes):9.6f} MHz   clk_pixel {float(clk_pix):9.6f} MHz")
    print(f"  raster {fw} x {fh} = {fw*fh} px  (VIDEO_ID_CODE={vid})")
    print(f"  To  = {fw*fh} / {float(clk_pix):.6f} MHz = {float(to):10.4f} us -> {float(ro):.6f} Hz")
    print(f"  Ts  = {float(DOTS_PER_FRAME)} dots x 4 / {float(clk_nes):.6f} MHz = {float(ts):10.4f} us -> {float(rs):.6f} Hz")
    print(f"  output - source = {float(ro-rs):+.6f} Hz ; 1 frame slip every {float(1/abs(ro-rs)):.3f} s")
    print(f"  Ts/To = {float(ts/to):.9f}  (writer frames per reader frame)")
    return float(to), float(ts), float(ro), float(rs)

plan("720p  (-DRES_720P, VIDEO_ID_CODE=4)", 45, 52, 15, 4, 1650, 750)
plan("480p  (default,     VIDEO_ID_CODE=1)", 35, 41, 35, 1,  800, 525)

# canonical NTSC for comparison with the '1.97 s' claim in the brief
tcanon = float(DOTS_PER_FRAME * 4 / F(21477272, 1000000))
print(f"\ncanonical NTSC (NES master 21.477272 MHz): {1/tcanon:.4f} Hz "
      f"(period {tcanon:.4f} us)")
print(f"  720p 60.606061 Hz vs canonical 60.0988 Hz -> beat {1/abs(60.6060606-1/tcanon):.3f} s  <- the 1.97 s figure")
print(f"  720p 60.606061 Hz vs THIS design's {float(1/(DOTS_PER_FRAME*4)/(1125/52)*1e6):.4f} Hz -> beat "
      f"{1/abs(60.6060606-float(1/(DOTS_PER_FRAME*4)/(1125/52)*1e6)):.3f} s")

# vertical mapping: which source rows are actually displayed
for name, fh, sh, xwin, xres in [("720p", 750, 720, 960, 1280), ("480p", 525, 480, 640, 640)]:
    yy = (224 * (sh - 1)) // fh
    print(f"{name}: active lines 0..{sh-1} -> yy 0..{yy} -> source rows 8..{8+yy} "
          f"(rows {9+yy}..231 never displayed); x: {xwin}/{xres} px active, 256 src cols")
