#!/usr/bin/env python3
"""Create a TEST version of the block atlas (assets/tex_array_0.png) with a
big red letter 'F' + corner dots on every tile of the GRASS layer (2), so a
vision agent can read off the on-screen orientation of the glyphs:
  - a face that reads CORRECTLY shows a readable 'F' and the blue dot on
    the screen-left top corner;
  - a MIRRORED face shows the 'F' mirrored (looks like a backwards F) and
    the blue dot on the top-right corner.
The file itself keeps the glyph READABLE as plain text in the PNG.
"""
import numpy as np
from PIL import Image, ImageDraw

SRC = '/home/z/my-project/download/minecraft-mojo/assets/tex_array_0.png'
DST = '/home/z/my-project/download/minecraft-mojo/assets/tex_array_0_glyph_test.png'

atlas = np.array(Image.open(SRC).convert('RGBA')).copy()
h, w, _ = atlas.shape          # 1024 x 384
num_layers = 3 * h // w         # 8
layer_h = h // num_layers       # 128
tile_w = w // 3                 # 128
L = 2                           # GRASS layer

# work on a PIL image for drawing
img = Image.fromarray(atlas)
d = ImageDraw.Draw(img)

def draw_f(cx, cy, s, color=(255, 0, 0, 255)):
    """Draw a big readable 'F' centered at (cx, cy), stroke width s/8."""
    t = max(6, s // 8)
    # vertical bar (left side)
    d.rectangle([cx - s // 2, cy - s // 2, cx - s // 2 + t, cy + s // 2], fill=color)
    # top arm
    d.rectangle([cx - s // 2, cy - s // 2, cx + s // 2, cy - s // 2 + t], fill=color)
    # middle arm (slightly shorter)
    d.rectangle([cx - s // 2, cy - t // 2 - t, cx + s // 2 - s // 6, cy - t // 2], fill=color)

for tile in range(3):
    x0 = tile * tile_w
    y0 = L * layer_h
    cx, cy = x0 + tile_w // 2, y0 + layer_h // 2
    draw_f(cx, cy, 96)
    # corner dots: file top-left = blue, file top-right = magenta
    d.rectangle([x0 + 4, y0 + 4, x0 + 20, y0 + 20], fill=(0, 80, 255, 255))
    d.rectangle([x0 + tile_w - 20, y0 + 4, x0 + tile_w - 4, y0 + 20], fill=(255, 0, 255, 255))

img.save(DST)
print('wrote', DST)

# also save a magnified single tile for the vision agent reference
tile = np.array(img)[L * layer_h:(L + 1) * layer_h, tile_w:2 * tile_w]
Image.fromarray(tile).resize((256, 256), Image.NEAREST).save('/tmp/glyph_tile_reference.png')
print('wrote /tmp/glyph_tile_reference.png (the side tile as stored in the file)')
