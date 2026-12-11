#!/usr/bin/env python3
"""Simulate the ORIGINAL OpenGL engine's screen appearance for one grass
block's TOP face and FRONT/BACK face, using the game's exact camera math
(yaw -90, pitch -51.6deg like the glyph-test run), and compare with the
PORT's Vulkan pipeline. Both pipelines place the 4 quad corners on screen;
we map which FILE tile-corner (blue dot = file top-left, magenta = file
top-right) lands at which screen corner, and whether the F reads
normally/mirrored/upside-down on screen.

Expected file->screen mapping pipeline:
  texture(u, v) = file(1 - u, v)     (the pg.transform.flip(flip_x=True))
  GL:  v=0 -> first data row (file top row). VK: same.
"""
import numpy as np

FOV = 0.8726646259971648
ASPECT = 16 / 9
NEAR, FAR = 0.1, 2000.0
W, H = 1600.0, 900.0

def perspective(gl):
    f = 1.0 / np.tan(FOV * 0.5)
    m = np.zeros((4, 4))
    m[0, 0] = f / ASPECT
    m[1, 1] = f if gl else -f
    m[2, 2] = -(FAR + NEAR) / (FAR - NEAR) if gl else FAR / (NEAR - FAR)
    m[2, 3] = -2 * FAR * NEAR / (FAR - NEAR) if gl else NEAR * FAR / (NEAR - FAR)
    m[3, 2] = -1
    return m

def camera_vectors(yaw, pitch):
    # camera.mojo update_vectors(): forward = (cy*cp, sp, sy*cp)
    cy, sy, cp, sp = np.cos(yaw), np.sin(yaw), np.cos(pitch), np.sin(pitch)
    forward = np.array([cy * cp, sp, sy * cp])
    right = np.cross(forward, [0, 1, 0]); right /= np.linalg.norm(right)
    up = np.cross(right, forward)
    return forward, right, up

def look_at(eye, forward, right, up):
    # camera.mojo mat4_look_at(position, position + forward, up)
    m = np.eye(4)
    m[0, :3] = right
    m[1, :3] = up
    m[2, :3] = -forward
    m[0, 3] = -np.dot(right, eye)
    m[1, 3] = -np.dot(up, eye)
    m[2, 3] = np.dot(forward, eye)
    return m

def screen_px(ndc, gl_screen):
    """GL: y measured from bottom (y-up). VK: y measured from top (y-down)."""
    x = (ndc[0] + 1) / 2 * W
    y = (ndc[1] + 1) / 2 * H
    return (x, y if gl_screen else H - y)

def corner_uv_top():
    # from the builder + uv tables (even face): v0=(x,z)->(0,1), v1=(x+1,z)->(1,1),
    # v2=(x+1,z+1)->(1,0), v3=(x,z+1)->(0,0)
    return {(0, 0): (0, 1), (1, 0): (1, 1), (1, 1): (1, 0), (0, 1): (0, 0)}

def corner_uv_side(which):
    # FRONT(+Z, face 5, odd): v0=(x,y,z+1)->(1,1) v1=(x,y+1,z+1)->(1,0)
    #   v2=(x+1,y+1,z+1)->(0,0) v3=(x+1,y,z+1)->(0,1)
    # BACK(-Z, face 4, even): v0=(x,y,z)->(0,1) v1=(x,y+1,z)->(0,0)
    #   v2=(x+1,y+1,z)->(1,0) v3=(x+1,y,z)->(1,1)
    if which == 'front':
        return {(0, 0): (1, 1), (0, 1): (1, 0), (1, 1): (0, 0), (1, 0): (0, 1)}
    else:
        return {(0, 0): (0, 1), (0, 1): (0, 0), (1, 1): (1, 0), (1, 0): (1, 1)}

def analyze(label, corners_uv, eye, yaw, pitch):
    fwd, right, up = camera_vectors(yaw, pitch)
    mv = look_at(eye, fwd, right, up)
    print(f"\n== {label} (eye={eye.tolist()}, yaw={np.degrees(yaw):.1f}, "
          f"pitch={np.degrees(pitch):.1f}) ==")
    for gl in (True, False):
        tag = 'ORIG GL ' if gl else 'PORT VK '
        proj = perspective(gl)
        pts = {}
        for (dx, dz), (u, v) in corners_uv.items():
            world = np.array([eye[0] - 0.5 + dx, 0.0, eye[2] - 3.5 + dz])  # block near eye
            clip = proj @ (mv @ np.append(world, 1.0))
            ndc = clip[:2] / clip[3]
            px = screen_px(ndc, gl)
            # file content shown at this corner: file(1-u, v)
            fa, fb = 1 - u, v
            desc = []
            desc.append('file-left' if fa < 0.5 else 'file-right')
            desc.append('file-top' if fb < 0.5 else 'file-bottom')
            pts[(dx, dz)] = (px, '/'.join(desc))
        # screen position descriptions
        xs = {k: p[0][0] for k, p in pts.items()}
        ys = {k: p[0][1] for k, p in pts.items()}
        # both pipelines return y in the "larger = higher on screen" convention
        left_k = min(xs, key=xs.get); right_k = max(xs, key=xs.get)
        bot_k = min(ys, key=ys.get); top_k = max(ys, key=ys.get)
        print(f"  {tag} screen-LEFT corner shows {pts[left_k][1]:14s} "
              f"| screen-RIGHT shows {pts[right_k][1]}")
        print(f"  {tag} screen-TOP  corner shows {pts[top_k][1]:14s} "
              f"| screen-BOTTOM shows {pts[bot_k][1]}")

# the glyph-test camera: spawn eye, yaw -90deg, pitch -0.9 rad (-51.6deg)
# eye above and south of the block (looking north-down at it)
eye = np.array([0.5, 1.62, 3.5])
yaw, pitch = np.radians(-90), -0.9

analyze('TOP face', corner_uv_top(), eye, yaw, pitch)
analyze('FRONT(+Z) side face', corner_uv_side('front'), eye, yaw, pitch)
analyze('BACK(-Z) side face', corner_uv_side('back'), eye, yaw, pitch)

print("""
Reading key: 'file-left/file-top' = the BLUE dot corner of the tile.
If screen-LEFT shows file-left AND screen-TOP shows file-top -> tile reads
normally.  screen-RIGHT showing file-left -> mirrored horizontally, etc.""")
