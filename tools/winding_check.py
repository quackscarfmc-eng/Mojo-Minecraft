#!/usr/bin/env python3
"""Corrected: test the actual emitted triangles (v0,v1,v2) of each face of
one voxel under (a) the original OpenGL pipeline and (b) the port's Vulkan
pipeline, for several camera positions.
GL:  perspective m[5]=+f, screen y measured from BOTTOM, frontFace=CCW.
VK:  perspective m[5]=-f, screen y measured from TOP,  frontFace=CLOCKWISE.
Also dump NDC/screen coords for one face to make the sign flow explicit.
"""
import numpy as np

FOV = 0.8726646259971648
ASPECT = 16 / 9
NEAR, FAR = 0.1, 2000.0
W, H = 1600.0, 900.0

def perspective(gl_style):
    f = 1.0 / np.tan(FOV * 0.5)
    m = np.zeros((4, 4))
    m[0, 0] = f / ASPECT
    m[1, 1] = f if gl_style else -f
    if gl_style:
        m[2, 2] = -(FAR + NEAR) / (FAR - NEAR)
        m[2, 3] = -2 * FAR * NEAR / (FAR - NEAR)
    else:
        m[2, 2] = FAR / (NEAR - FAR)
        m[2, 3] = NEAR * FAR / (NEAR - FAR)
    m[3, 2] = -1
    return m

def look_at(eye, center, up=np.array([0, 1, 0.0])):
    f = center - eye
    f = f / np.linalg.norm(f)
    s = np.cross(f, up)
    s = s / np.linalg.norm(s)
    u = np.cross(s, f)
    m = np.eye(4)
    m[0, :3] = s
    m[1, :3] = u
    m[2, :3] = -f
    m[0, 3] = -np.dot(s, eye)
    m[1, 3] = -np.dot(u, eye)
    m[2, 3] = np.dot(f, eye)
    return m

def tri_sarea(pts):
    # signed area x2 of a triangle given as 3 (x,y) screen points
    (x1, y1), (x2, y2), (x3, y3) = pts
    return (x2 - x1) * (y3 - y1) - (x3 - x1) * (y2 - y1)

x, y, z = 10, 20, 30
# the FIRST triangle actually emitted by build_chunk_mesh for each face
# (flip_id = 0 branch)
TRIS = {
    0: ('top',    [(x, y+1, z), (x, y+1, z+1), (x+1, y+1, z+1)]),      # v0,v3,v2
    1: ('bottom', [(x, y, z),   (x+1, y, z+1), (x, y, z+1)]),          # v0,v2,v3
    2: ('right(+X)', [(x+1, y, z),   (x+1, y+1, z),   (x+1, y+1, z+1)]),  # v0,v1,v2
    3: ('left(-X)',  [(x, y, z),     (x, y+1, z+1),   (x, y+1, z)]),      # v0,v2,v1
    4: ('back(-Z)',  [(x, y, z),     (x, y+1, z),     (x+1, y+1, z)]),   # v0,v1,v2
    5: ('front(+Z)', [(x, y, z+1),   (x+1, y+1, z+1), (x, y+1, z+1)]),  # v0,v2,v1
}

def run(eye, center, label):
    print(f"\n===== {label}: eye={eye} center={center} =====")
    mv = look_at(np.array(eye, float), np.array(center, float))
    pgl, pvk = perspective(True), perspective(False)
    for fid in sorted(TRIS):
        name, tri = TRIS[fid]
        out = []
        for tag, proj in (('GL', pgl), ('VK', pvk)):
            ndc = [ (proj @ (mv @ np.array(p + (1.0,), float))) for p in tri ]
            ndc = [(c[0] / c[3], c[1] / c[3]) for c in ndc]
            # GL: y_screen measured from BOTTOM -> visual CCW iff area>0
            # VK: y_screen measured from TOP    -> visual CW  iff area>0
            area = tri_sarea([((n[0] + 1) / 2 * W, (n[1] + 1) / 2 * H) for n in ndc])
            if tag == 'GL':
                front = area > 0
            else:
                front = area > 0
            out.append(f"{tag} area={area:+9.1f} -> {'FRONT' if front else 'back '}")
        print(f"  face {fid} {name:10s} " + " | ".join(out))

run((x + 2.5, y + 1.5, z + 2.5), (x + 0.5, y + 0.5, z + 0.5), 'camera SE of voxel')
run((x + 0.5, y + 0.5, z + 4.0), (x + 0.5, y + 0.5, z + 0.5), 'camera in front of +Z face')
run((x + 4.0, y + 1.0, z + 0.5), (x + 0.5, y + 0.5, z + 0.5), 'camera at +X side')
run((x + 0.5, y + 5.0, z + 2.0), (x + 0.5, y + 0.5, z + 0.5), 'camera above-front (pitched down)')
