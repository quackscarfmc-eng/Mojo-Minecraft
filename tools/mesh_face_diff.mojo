# tools/mesh_face_diff.mojo -- pinpoint where the padded-neighborhood
# mesher and the original mesher disagree, face by face, on one chunk.
#
# Run:  mojo build tools/mesh_face_diff.mojo -I src -Xlinker build/*.o ...
#       (see build.sh; needs the same link line as the game)

from settings import (
    SEED, CHUNK_SIZE, CHUNK_AREA, CHUNK_VOL,
    WORLD_W, WORLD_H, WORLD_D, WORLD_AREA,
)
from noise import NoiseState
from world import World
from glm import pymod
from meshes.chunk_mesh_builder import build_chunk_mesh
from vk import vke_malloc_u8, vke_free, vke_free_u32


def orig_is_void(world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                 local_x: Int, local_y: Int, local_z: Int,
                 wx: Int, wy: Int, wz: Int) -> Int:
    var cx = wx // CHUNK_SIZE
    var cy = wy // CHUNK_SIZE
    var cz = wz // CHUNK_SIZE
    if not ((0 <= cx and cx < WORLD_W) and (0 <= cy and cy < WORLD_H)
            and (0 <= cz and cz < WORLD_D)):
        return 0
    var chunk_index = cx + WORLD_W * cz + WORLD_AREA * cy
    var voxel_index = (
        pymod(local_x, CHUNK_SIZE)
        + pymod(local_z, CHUNK_SIZE) * CHUNK_SIZE
        + pymod(local_y, CHUNK_SIZE) * CHUNK_AREA
    )
    if Int(world_voxels[unsafe_offset=chunk_index * CHUNK_VOL + voxel_index]) != 0:
        return 0
    return 1


comptime PAD = CHUNK_SIZE + 2
comptime PAD_AREA = PAD * PAD
comptime OUT_OF_WORLD = 255


def fetch_world_voxel(world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                      wx: Int, wy: Int, wz: Int) -> UInt8:
    if wx < 0 or wy < 0 or wz < 0:
        return UInt8(OUT_OF_WORLD)
    if wx >= (WORLD_W << 5) or wy >= (WORLD_H << 5):
        return UInt8(OUT_OF_WORLD)
    if wz >= (WORLD_D << 5):
        return UInt8(OUT_OF_WORLD)
    var ci = (wx >> 5) + WORLD_W * (wz >> 5) + WORLD_AREA * (wy >> 5)
    return world_voxels[
        unsafe_offset=ci * CHUNK_VOL
        + (wx & 31) + CHUNK_SIZE * (wz & 31)
        + CHUNK_AREA * (wy & 31)
    ]


def main() raises:
    print("building world ...")
    var state = NoiseState(SEED)
    var world = World()
    world.build_chunks(state)

    # find the first chunk where the vertex counts differ
    var target = -1
    var tpx = 0
    var tpy = 0
    var tpz = 0
    for i in range(len(world.chunks)):
        var c = world.chunks[i]
        if c.is_empty:
            continue
        var px = Int(c.position[0])
        var py = Int(c.position[1])
        var pz = Int(c.position[2])
        var (n_count, n_cave_count, cave_buf) = build_chunk_mesh(
            world.voxels, world.heightmap, i, px, py, pz
        )
        n_count += n_cave_count
        vke_free_u32(cave_buf)
        # old count: count faces the same way the original does
        var o_count = 0
        var base = i * CHUNK_VOL
        for x in range(CHUNK_SIZE):
            for y in range(CHUNK_SIZE):
                for z in range(CHUNK_SIZE):
                    var vid = Int(
                        world.voxels[
                            unsafe_offset=base + x + CHUNK_SIZE * z + CHUNK_AREA * y
                        ]
                    )
                    if vid == 0:
                        continue
                    var wx = x + px * CHUNK_SIZE
                    var wy = y + py * CHUNK_SIZE
                    var wz = z + pz * CHUNK_SIZE
                    if orig_is_void(world.voxels, x, y + 1, z, wx, wy + 1, wz) != 0:
                        o_count += 6
                    if orig_is_void(world.voxels, x, y - 1, z, wx, wy - 1, wz) != 0:
                        o_count += 6
                    if orig_is_void(world.voxels, x + 1, y, z, wx + 1, wy, wz) != 0:
                        o_count += 6
                    if orig_is_void(world.voxels, x - 1, y, z, wx - 1, wy, wz) != 0:
                        o_count += 6
                    if orig_is_void(world.voxels, x, y, z - 1, wx, wy, wz - 1) != 0:
                        o_count += 6
                    if orig_is_void(world.voxels, x, y, z + 1, wx, wy, wz + 1) != 0:
                        o_count += 6
        if n_count != o_count:
            target = i
            tpx = px
            tpy = py
            tpz = pz
            print(
                "first count mismatch: chunk ", i, " (", px, ",", py, ",", pz,
                ") new=", n_count, " old=", o_count, sep="",
            )
            break
    if target == -1:
        print("no count mismatch found - only ordering differs")
        return

    # ---- rebuild the padded neighborhood for the target chunk ----
    var voxels = world.voxels
    var base = target * CHUNK_VOL
    var wx0 = tpx << 5
    var wy0 = tpy << 5
    var wz0 = tpz << 5
    var padp = _pad_fill(voxels, base, wx0, wy0, wz0)

    # ---- per-face comparison ----
    var shown = 0
    var diffs = 0
    for y in range(CHUNK_SIZE):
        for z in range(CHUNK_SIZE):
            for x in range(CHUNK_SIZE):
                var c = (x + 1) + PAD * (z + 1) + PAD_AREA * (y + 1)
                var vid = Int(padp[unsafe_offset=c])
                var wx = wx0 + x
                var wy = wy0 + y
                var wz = wz0 + z
                # (dx, dy, dz, padded-delta, face name)
                if vid != 0:
                    # top
                    var old_e = orig_is_void(voxels, x, y + 1, z, wx, wy + 1, wz)
                    var new_e = Int(padp[unsafe_offset=c + PAD_AREA] == 0)
                    if old_e != new_e:
                        diffs += 1
                        if shown < 30:
                            _report("top", x, y, z, vid, old_e, new_e,
                                    fetch_world_voxel(voxels, wx, wy + 1, wz))
                            shown += 1
                    # bottom
                    old_e = orig_is_void(voxels, x, y - 1, z, wx, wy - 1, wz)
                    new_e = Int(padp[unsafe_offset=c - PAD_AREA] == 0)
                    if old_e != new_e:
                        diffs += 1
                        if shown < 30:
                            _report("bottom", x, y, z, vid, old_e, new_e,
                                    fetch_world_voxel(voxels, wx, wy - 1, wz))
                            shown += 1
                    # right
                    old_e = orig_is_void(voxels, x + 1, y, z, wx + 1, wy, wz)
                    new_e = Int(padp[unsafe_offset=c + 1] == 0)
                    if old_e != new_e:
                        diffs += 1
                        if shown < 30:
                            _report("right", x, y, z, vid, old_e, new_e,
                                    fetch_world_voxel(voxels, wx + 1, wy, wz))
                            shown += 1
                    # left
                    old_e = orig_is_void(voxels, x - 1, y, z, wx - 1, wy, wz)
                    new_e = Int(padp[unsafe_offset=c - 1] == 0)
                    if old_e != new_e:
                        diffs += 1
                        if shown < 30:
                            _report("left", x, y, z, vid, old_e, new_e,
                                    fetch_world_voxel(voxels, wx - 1, wy, wz))
                            shown += 1
                    # back
                    old_e = orig_is_void(voxels, x, y, z - 1, wx, wy, wz - 1)
                    new_e = Int(padp[unsafe_offset=c - PAD] == 0)
                    if old_e != new_e:
                        diffs += 1
                        if shown < 30:
                            _report("back", x, y, z, vid, old_e, new_e,
                                    fetch_world_voxel(voxels, wx, wy, wz - 1))
                            shown += 1
                    # front
                    old_e = orig_is_void(voxels, x, y, z + 1, wx, wy, wz + 1)
                    new_e = Int(padp[unsafe_offset=c + PAD] == 0)
                    if old_e != new_e:
                        diffs += 1
                        if shown < 30:
                            _report("front", x, y, z, vid, old_e, new_e,
                                    fetch_world_voxel(voxels, wx, wy, wz + 1))
                            shown += 1
    print("face-emission diffs on this chunk: ", diffs, sep="")


def _report(face: String, x: Int, y: Int, z: Int, vid: Int,
            old_e: Int, new_e: Int, nb: UInt8):
    print(
        "DIFF ", face, " at local (", x, ",", y, ",", z, ") vid=", vid,
        " old_emit=", old_e, " new_emit=", new_e,
        " world-neighbor-byte=", Int(nb), sep="",
    )


def _pad_fill(voxels: Pointer[UInt8, MutUntrackedOrigin],
              base: Int, wx0: Int, wy0: Int, wz0: Int) raises
              -> Pointer[UInt8, MutUntrackedOrigin]:
    var padp = vke_malloc_u8(PAD * PAD * PAD)
    for y in range(CHUNK_SIZE):
        var wrow0 = base + CHUNK_AREA * y
        var prow0 = PAD_AREA * (y + 1) + PAD + 1
        for z in range(CHUNK_SIZE):
            var wrow = wrow0 + CHUNK_SIZE * z
            var prow = prow0 + PAD * z
            for x in range(CHUNK_SIZE):
                padp[unsafe_offset=prow + x] = voxels[unsafe_offset=wrow + x]
    for a in range(-1, CHUNK_SIZE + 1):
        for b in range(-1, CHUNK_SIZE + 1):
            padp[unsafe_offset=0 + PAD * (b + 1) + PAD_AREA * (a + 1)] = \
                fetch_world_voxel(voxels, wx0 - 1, wy0 + a, wz0 + b)
            padp[unsafe_offset=(CHUNK_SIZE + 1) + PAD * (b + 1)
                + PAD_AREA * (a + 1)] = \
                fetch_world_voxel(voxels, wx0 + CHUNK_SIZE, wy0 + a, wz0 + b)
            padp[unsafe_offset=(a + 1) + PAD * (b + 1) + 0] = \
                fetch_world_voxel(voxels, wx0 + a, wy0 - 1, wz0 + b)
            padp[unsafe_offset=(a + 1) + PAD * (b + 1)
                + PAD_AREA * (CHUNK_SIZE + 1)] = \
                fetch_world_voxel(voxels, wx0 + a, wy0 + CHUNK_SIZE, wz0 + b)
            padp[unsafe_offset=(a + 1) + PAD * 0 + PAD_AREA * (b + 1)] = \
                fetch_world_voxel(voxels, wx0 + a, wy0 + b, wz0 - 1)
            padp[unsafe_offset=(a + 1) + PAD * (CHUNK_SIZE + 1)
                + PAD_AREA * (b + 1)] = \
                fetch_world_voxel(voxels, wx0 + a, wy0 + b, wz0 + CHUNK_SIZE)
    return padp
