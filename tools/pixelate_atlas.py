#!/usr/bin/env python3
"""pixelate_atlas.py -- regenerate the game's textures as crisp 16x16
pixel art (v7).

WHY: the Vulkan sampler was already NEAREST/NEAREST with maxLod=0 (see
shim/vk_shim.c create_descriptor_objects), so sampling could not blur
anything -- the blur was in the ART itself: the shipped tiles were
smooth 128x128 images (photographic gradients, ~600-3000 unique colors
per tile). "Change the texture filter to nearest to eliminate blurred
textures" therefore meant making the *source art* crisp: each 128x128
tile is box-filtered down to 16x16 texels (Minecraft's native block
resolution), quantized to a small hand-picked palette (median-cut, no
dithering) and magnified back up with NEAREST. The in-game NEAREST
sampler then renders hard-edged, unblurred pixel art at any distance.

Idempotent: re-running on already-pixelated tiles is a no-op (16x16
content upscaled 8x stays 16x16 content).

Usage:  python3 tools/pixelate_atlas.py [project root]
"""
import sys
import os

from PIL import Image

TILE = 128      # tile size in the atlas PNGs
PIX = 16        # target pixel-art resolution (Minecraft block textures)
COLORS = 12     # palette entries per tile


def pixelate(tile: Image.Image) -> Image.Image:
    small = tile.resize((PIX, PIX), Image.BOX)
    rgb = small.convert("RGB").quantize(
        colors=COLORS, method=Image.MEDIANCUT, dither=Image.Dither.NONE
    ).convert("RGB")
    rgba = rgb.convert("RGBA")
    # keep the original per-texel alpha (fully opaque for block tiles)
    sp = small.load()
    dp = rgba.load()
    for y in range(PIX):
        for x in range(PIX):
            r, g, b, _ = dp[x, y]
            dp[x, y] = (r, g, b, sp[x, y][3])
    return rgba.resize((TILE, TILE), Image.NEAREST)


def pixelate_atlas(path: str):
    im = Image.open(path).convert("RGBA")
    w, h = im.size
    changed = 0
    for ty in range(0, h, TILE):
        for tx in range(0, w, TILE):
            tile = im.crop((tx, ty, tx + TILE, ty + TILE))
            if tile.getextrema()[3][1] == 0:
                continue  # empty placeholder tile (layer 0 is unused)
            new = pixelate(tile)
            if list(tile.getdata()) != list(new.getdata()):
                im.paste(new, (tx, ty))
                changed += 1
    if changed:
        im.save(path)
    return changed


def pixelate_plain(path: str):
    im = Image.open(path).convert("RGBA")
    new = pixelate(im)
    if list(im.getdata()) != list(new.getdata()):
        new.save(path)
        return 1
    return 0


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    a = pixelate_atlas(os.path.join(root, "assets", "tex_array_0.png"))
    b = pixelate_plain(os.path.join(root, "assets", "water.png"))
    print(f"tex_array_0.png: {a} tiles pixelated")
    print(f"water.png:      {b} (0 = already crisp)")


if __name__ == "__main__":
    main()
