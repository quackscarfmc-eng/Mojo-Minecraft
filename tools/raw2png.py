#!/usr/bin/env python3
"""Convert raw swapchain dumps (snap_XXXX.raw) to PNG.
Channel order detection is robust: it compares MANY border pixels against
the known sky clear color (the sky is visible somewhere along the top
rows in most shots). A wrong single-pixel read (clouds, terrain) no
longer flips the order. Pass "rgba" or "bgra" as a 4th argument to force
an order."""
import sys
import numpy as np
from PIL import Image

# clear color = BG_COLOR (0.58, 0.83, 0.99)
BG = (148, 212, 253)  # 0.58*255, 0.83*255, 0.99*255 rounded

def main():
    path, w, h = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    forced = sys.argv[4] if len(sys.argv) > 4 else None
    a = np.fromfile(path, dtype=np.uint8).reshape(h, w, 4)

    if forced == "rgba":
        order = "RGBA order (forced)"
    elif forced == "bgra":
        a = a[..., [2, 1, 0, 3]]
        order = "BGRA -> RGBA swapped (forced)"
    else:
        # score both orders over the top 20 rows: the sky dominates there
        top = a[:20, :, :3].astype(int)
        d_rgba = (abs(top[..., 0]-BG[0]) + abs(top[..., 1]-BG[1]) +
                  abs(top[..., 2]-BG[2])).sum()
        d_bgra = (abs(top[..., 2]-BG[0]) + abs(top[..., 1]-BG[1]) +
                  abs(top[..., 0]-BG[2])).sum()
        if d_bgra < d_rgba * 0.98:   # clear win only (ties keep RGBA)
            a = a[..., [2, 1, 0, 3]]
            order = "detected BGRA -> RGBA swapped"
        else:
            order = "RGBA order"
    print(f"{path}: {order}")
    out = path.replace('.raw', '.png')
    Image.fromarray(a[..., :3]).save(out)
    print(f" wrote {out}")

if __name__ == '__main__':
    main()
