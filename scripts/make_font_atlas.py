#!/usr/bin/env python3
"""Generate the settings-menu font atlas (assets/font_atlas.png).

A monospace glyph grid consumed by src/ui.mojo + shaders/ui.frag:
  * 16 x 6 cells of FONT_CELL x FONT_CELL pixels (ASCII 32..126)
  * white glyphs on a transparent background (ui.frag multiplies the
    per-vertex color by the glyph alpha)
  * each glyph is centered horizontally and vertically inside its cell

NOTE: the C shim's texture loader flips images horizontally
(vke_texture_create replicates the original's pygame flip), so the atlas
is pre-mirrored here and the double flip cancels out -- the engine's UV
math treats (col, row) as a plain left-to-right grid.
"""

from PIL import Image, ImageDraw, ImageFont

FONT_PATH = "/usr/share/fonts/truetype/liberation/LiberationMono-Bold.ttf"
OUT_PATH = "/home/z/my-project/Mojo-Minecraft/assets/font_atlas.png"

COLS, ROWS = 16, 6          # must match FONT_COLS / FONT_ROWS in ui.mojo
CELL = 24                   # must match FONT_CELL in ui.mojo
FIRST, LAST = 32, 126       # must match FONT_FIRST / FONT_LAST in ui.mojo
FONT_SIZE = 17              # fits ascent+descent inside the 24px cell


def main() -> None:
    atlas_w, atlas_h = COLS * CELL, ROWS * CELL
    img = Image.new("RGBA", (atlas_w, atlas_h), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)
    font = ImageFont.truetype(FONT_PATH, FONT_SIZE)

    for code in range(FIRST, LAST + 1):
        cell = code - FIRST
        col, row = cell % COLS, cell // COLS
        ch = chr(code)
        if ch == " ":
            continue
        # tight bbox -> center the glyph inside the cell
        l, t, r, b = font.getbbox(ch)
        gw, gh = r - l, b - t
        if gw <= 0 or gh <= 0:
            continue
        x = col * CELL + (CELL - gw) // 2 - l
        y = row * CELL + (CELL - gh) // 2 - t
        draw.text((x, y), ch, fill=(255, 255, 255, 255), font=font)

    # cancel the shim's horizontal flip (see module docstring)
    atlas = img.transpose(Image.FLIP_LEFT_RIGHT)
    atlas.save(OUT_PATH)
    print(f"wrote {OUT_PATH} ({atlas_w}x{atlas_h}, "
          f"{LAST - FIRST + 1} glyphs, cell {CELL}px)")


if __name__ == "__main__":
    main()
