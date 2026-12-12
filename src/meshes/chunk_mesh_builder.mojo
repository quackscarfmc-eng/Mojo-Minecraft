# meshes/chunk_mesh_builder.mojo -- padded-neighborhood chunk mesher.
#
# EXTREME-SCALE REWRITE of the 1:1 port (original preserved in git
# history). The ported builder resolved EVERY neighbor lookup through
# is_void(): a chunk-index division, three Python-semantics modulo ops
# and a world-array indirection per call -- 6 calls per voxel for face
# culling plus 8 more per visible face for ambient occlusion. With 27,648
# chunks / ~100M solid voxels that division+modulo traffic dominates the
# whole world build.
#
# This version:
#   1. copies the 32^3 chunk plus its 1-voxel border into a local padded
#      u8 array (34^3) ONCE per mesh build. Border cells are resolved
#      through power-of-two shifts/masks only (CHUNK_SIZE == 32 makes
#      // and % free); out-of-world cells read as solid (255), matching
#      the original is_void() == 0 semantics at world borders;
#   2. does all 6 neighbor checks + 8-tap AO as single flat loads into
#      that array (offsets +-1, +-PAD, +-PAD_AREA) -- no division, no
#      modulo, no cross-chunk math, L1-resident working set;
#   3. emits the exact same packed vertex stream as the original
#      (x:6 y:6 z:6 voxel_id:8 face_id:3 ao_id:2 flip_id:1, same face
#      vertex order and flip logic), so shaders/draws are unchanged.

from settings import (
    CHUNK_SIZE, CHUNK_AREA, CHUNK_VOL, WORLD_W, WORLD_H, WORLD_D,
    WORLD_AREA, CHUNK_SHIFT, CHUNK_MASK, WORLD_BX, WORLD_BZ,
)
from terrain_gen import CAVE_TOP_MARGIN
from vk import vke_scratch_u32, vke_malloc_u32, vke_free_u32, vke_malloc_u8, vke_free

# worst-case vertex words per chunk (like the original's
# np.empty(CHUNK_VOL * 18, dtype='uint32'))
comptime MAX_CHUNK_VERTEX_U32 = CHUNK_VOL * 18
comptime MAX_CHUNK_VERTEX_BYTES = MAX_CHUNK_VERTEX_U32 * 4

# padded neighborhood: local coords -1..CHUNK_SIZE map to 0..PAD-1
comptime PAD = CHUNK_SIZE + 2
comptime PAD_AREA = PAD * PAD
comptime PAD_VOL = PAD * PAD * PAD
# marker for cells outside the world: solid (is_void returned 0 there,
# so the original drew no faces against the world border)
comptime OUT_OF_WORLD = 255


def pack_data(x: Int, y: Int, z: Int, voxel_id: Int, face_id: Int,
              ao_id: Int, flip_id: Int) -> UInt32:
    # x: 6bit  y: 6bit  z: 6bit  voxel_id: 8bit  face_id: 3bit  ao_id: 2bit
    # flip_id: 1bit
    var a = UInt32(x)
    var b = UInt32(y)
    var c = UInt32(z)
    var d = UInt32(voxel_id)
    var e = UInt32(face_id)
    var f = UInt32(ao_id)
    var g = UInt32(flip_id)

    var b_bit = UInt32(6)
    var c_bit = UInt32(6)
    var d_bit = UInt32(8)
    var e_bit = UInt32(3)
    var f_bit = UInt32(2)
    var g_bit = UInt32(1)
    var fg_bit = f_bit + g_bit
    var efg_bit = e_bit + fg_bit
    var defg_bit = d_bit + efg_bit
    var cdefg_bit = c_bit + defg_bit
    var bcdefg_bit = b_bit + cdefg_bit

    return (
        (a << bcdefg_bit)
        | (b << cdefg_bit)
        | (c << defg_bit)
        | (d << efg_bit)
        | (e << fg_bit)
        | (f << g_bit)
        | g
    )


def get_chunk_index(world_voxel_pos_x: Int, world_voxel_pos_y: Int,
                   world_voxel_pos_z: Int) -> Int:
    # still used by the voxel handler (ray cast / edit rebuilds)
    var cx = world_voxel_pos_x >> CHUNK_SHIFT
    var cy = world_voxel_pos_y >> CHUNK_SHIFT
    var cz = world_voxel_pos_z >> CHUNK_SHIFT
    if not ((0 <= cx and cx < WORLD_W) and (0 <= cy and cy < WORLD_H)
            and (0 <= cz and cz < WORLD_D)):
        return -1

    return cx + WORLD_W * cz + WORLD_AREA * cy


def fetch_world_voxel(world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                      wx: Int, wy: Int, wz: Int) -> UInt8:
    # border-cell lookup: world coords -> voxel id (255 outside the world)
    if wx < 0 or wy < 0 or wz < 0:
        return UInt8(OUT_OF_WORLD)
    if wx >= (WORLD_W << CHUNK_SHIFT) or wy >= (WORLD_H << CHUNK_SHIFT):
        return UInt8(OUT_OF_WORLD)
    if wz >= (WORLD_D << CHUNK_SHIFT):
        return UInt8(OUT_OF_WORLD)
    var ci = (wx >> CHUNK_SHIFT) + WORLD_W * (wz >> CHUNK_SHIFT) \
        + WORLD_AREA * (wy >> CHUNK_SHIFT)
    return world_voxels[
        unsafe_offset=ci * CHUNK_VOL
        + (wx & CHUNK_MASK) + CHUNK_SIZE * (wz & CHUNK_MASK)
        + CHUNK_AREA * (wy & CHUNK_MASK)
    ]


def is_void(world_voxels: Pointer[UInt8, MutUntrackedOrigin],
           local_x: Int, local_y: Int, local_z: Int,
           wx: Int, wy: Int, wz: Int) -> Int:
    # kept for reference parity with the original port (unused by the
    # mesher; 1 = air, 0 = solid / out-of-world)
    var v = Int(fetch_world_voxel(world_voxels, wx, wy, wz))
    if v != 0:
        return 0
    return 1


def add_data6(vertex_data: Pointer[UInt32, MutUntrackedOrigin], index: Int,
             v0: UInt32, v1: UInt32, v2: UInt32,
             v3: UInt32, v4: UInt32, v5: UInt32) -> Int:
    vertex_data[unsafe_offset=index] = v0
    vertex_data[unsafe_offset=index + 1] = v1
    vertex_data[unsafe_offset=index + 2] = v2
    vertex_data[unsafe_offset=index + 3] = v3
    vertex_data[unsafe_offset=index + 4] = v4
    vertex_data[unsafe_offset=index + 5] = v5
    return index + 6


def ao_tap(pad: Pointer[UInt8, MutUntrackedOrigin], i: Int) -> Int:
    # 1 when the cell is void (air), 0 when solid/out-of-world
    if pad[unsafe_offset=i] == 0:
        return 1
    return 0


def _is_sky(heightmap: Pointer[Int32, MutUntrackedOrigin],
            ax: Int, ay: Int, az: Int) -> Bool:
    # face classification: the face's air cell is sky-connected when it
    # sits at/above the carve ceiling (height - crust) of its own column.
    # Naturally the crust is solid, so no natural face is affected; the
    # boundary exists for PLAYER-DUG pockets in the crust, whose faces
    # must stay visible while the camera is above ground (the render-side
    # camera-underground test uses the same carve-ceiling depth). Only
    # called for faces that actually emit (air cells inside the world),
    # so the heightmap index is always in bounds.
    return ay >= Int(heightmap[unsafe_offset=az * WORLD_BX + ax]) - CAVE_TOP_MARGIN


def build_chunk_mesh(world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                    heightmap: Pointer[Int32, MutUntrackedOrigin],
                    chunk_index: Int, chunk_pos_x: Int, chunk_pos_y: Int,
                    chunk_pos_z: Int) raises
                    -> Tuple[Int, Int, Pointer[UInt32, MutUntrackedOrigin]]:
    # Two vertex streams per chunk:
    #   * SURFACE -- faces whose air cell lies at/above the heightmap
    #     (terrain skin, cliffs, tree canopies, ocean floor): always drawn.
    #   * CAVE -- faces whose air cell lies below the carve ceiling (sealed
    #     cavern interiors): drawn only while the camera is underground
    #     (see world.render). Natural caves never breach the crust, so the
    #     split is visually lossless; player-dug tunnels below the surface
    #     land in the cave stream exactly when the camera-underground test
    #     switches on (cam.y < height - CAVE_TOP_MARGIN).
    #
    # The surface stream meshes into the shared scratch; the cave stream
    # gets its own worst-case buffer so the scratch pointer stays stable.
    var vertex_data = vke_scratch_u32(MAX_CHUNK_VERTEX_BYTES)
    var cave_data = vke_malloc_u32(MAX_CHUNK_VERTEX_U32)
    var pad = vke_malloc_u8(PAD_VOL)

    var base = chunk_index * CHUNK_VOL
    var wx0 = chunk_pos_x << CHUNK_SHIFT
    var wy0 = chunk_pos_y << CHUNK_SHIFT
    var wz0 = chunk_pos_z << CHUNK_SHIFT

    # ---- 1. padded neighborhood fill --------------------------------
    # interior: x-contiguous rows (local x is the fastest world axis)
    for y in range(CHUNK_SIZE):
        var wrow0 = base + CHUNK_AREA * y
        var prow0 = PAD_AREA * (y + 1) + PAD + 1
        for z in range(CHUNK_SIZE):
            var wrow = wrow0 + CHUNK_SIZE * z
            var prow = prow0 + PAD * z
            for x in range(CHUNK_SIZE):
                pad[unsafe_offset=prow + x] = world_voxels[
                    unsafe_offset=wrow + x
                ]

    # borders: the 6 face planes of the padded cube (edges/corners are
    # covered by the plane overlaps; writes are idempotent)
    for a in range(-1, CHUNK_SIZE + 1):
        for b in range(-1, CHUNK_SIZE + 1):
            # px = -1 and px = CHUNK_SIZE planes
            pad[unsafe_offset=0 + PAD * (b + 1) + PAD_AREA * (a + 1)] = \
                fetch_world_voxel(world_voxels, wx0 - 1, wy0 + a, wz0 + b)
            pad[unsafe_offset=(CHUNK_SIZE + 1) + PAD * (b + 1)
                + PAD_AREA * (a + 1)] = \
                fetch_world_voxel(world_voxels, wx0 + CHUNK_SIZE, wy0 + a,
                                  wz0 + b)
            # py = -1 and py = CHUNK_SIZE planes
            pad[unsafe_offset=(a + 1) + PAD * (b + 1) + 0] = \
                fetch_world_voxel(world_voxels, wx0 + a, wy0 - 1, wz0 + b)
            pad[unsafe_offset=(a + 1) + PAD * (b + 1)
                + PAD_AREA * (CHUNK_SIZE + 1)] = \
                fetch_world_voxel(world_voxels, wx0 + a,
                                  wy0 + CHUNK_SIZE, wz0 + b)
            # pz = -1 and pz = CHUNK_SIZE planes
            pad[unsafe_offset=(a + 1) + PAD * 0 + PAD_AREA * (b + 1)] = \
                fetch_world_voxel(world_voxels, wx0 + a, wy0 + b, wz0 - 1)
            pad[unsafe_offset=(a + 1) + PAD * (CHUNK_SIZE + 1)
                + PAD_AREA * (b + 1)] = \
                fetch_world_voxel(world_voxels, wx0 + a, wy0 + b,
                                  wz0 + CHUNK_SIZE)

    # ---- 2. face culling + AO + emit --------------------------------
    # padded index of local (x, y, z): (x+1) + PAD*(z+1) + PAD_AREA*(y+1)
    # neighbor deltas: x +-1, z +-PAD, y +-PAD_AREA
    var index = 0
    var cave_index = 0
    for y in range(CHUNK_SIZE):
        var yrow = PAD_AREA * (y + 1)
        for z in range(CHUNK_SIZE):
            var zrow = yrow + PAD * (z + 1) + 1
            for x in range(CHUNK_SIZE):
                var c = zrow + x
                var voxel_id = Int(pad[unsafe_offset=c])
                if voxel_id == 0:
                    continue

                # ---- top face ----
                var n = c + PAD_AREA
                if pad[unsafe_offset=n] == 0:
                    var a0_ = ao_tap(pad, n - PAD)
                    var b0_ = ao_tap(pad, n - 1 - PAD)
                    var c0_ = ao_tap(pad, n - 1)
                    var d0_ = ao_tap(pad, n - 1 + PAD)
                    var e0_ = ao_tap(pad, n + PAD)
                    var f0_ = ao_tap(pad, n + 1 + PAD)
                    var g0_ = ao_tap(pad, n + 1)
                    var h0_ = ao_tap(pad, n + 1 - PAD)
                    var ao0 = a0_ + b0_ + c0_
                    var ao1 = g0_ + h0_ + a0_
                    var ao2 = e0_ + f0_ + g0_
                    var ao3 = c0_ + d0_ + e0_
                    var flip_id = 0
                    if ao1 + ao3 > ao0 + ao2:
                        flip_id = 1

                    var v0 = pack_data(x, y + 1, z, voxel_id, 0, ao0, flip_id)
                    var v1 = pack_data(x + 1, y + 1, z, voxel_id, 0, ao1, flip_id)
                    var v2 = pack_data(x + 1, y + 1, z + 1, voxel_id, 0, ao2, flip_id)
                    var v3 = pack_data(x, y + 1, z + 1, voxel_id, 0, ao3, flip_id)

                    if _is_sky(heightmap, wx0 + x, wy0 + y + 1, wz0 + z):
                        if flip_id:
                            index = add_data6(vertex_data, index, v1, v0, v3, v1, v3, v2)
                        else:
                            index = add_data6(vertex_data, index, v0, v3, v2, v0, v2, v1)
                    else:
                        if flip_id:
                            cave_index = add_data6(cave_data, cave_index, v1, v0, v3, v1, v3, v2)
                        else:
                            cave_index = add_data6(cave_data, cave_index, v0, v3, v2, v0, v2, v1)

                # ---- bottom face ----
                n = c - PAD_AREA
                if pad[unsafe_offset=n] == 0:
                    var a0_ = ao_tap(pad, n - PAD)
                    var b0_ = ao_tap(pad, n - 1 - PAD)
                    var c0_ = ao_tap(pad, n - 1)
                    var d0_ = ao_tap(pad, n - 1 + PAD)
                    var e0_ = ao_tap(pad, n + PAD)
                    var f0_ = ao_tap(pad, n + 1 + PAD)
                    var g0_ = ao_tap(pad, n + 1)
                    var h0_ = ao_tap(pad, n + 1 - PAD)
                    var ao0 = a0_ + b0_ + c0_
                    var ao1 = g0_ + h0_ + a0_
                    var ao2 = e0_ + f0_ + g0_
                    var ao3 = c0_ + d0_ + e0_
                    var flip_id = 0
                    if ao1 + ao3 > ao0 + ao2:
                        flip_id = 1

                    var v0 = pack_data(x, y, z, voxel_id, 1, ao0, flip_id)
                    var v1 = pack_data(x + 1, y, z, voxel_id, 1, ao1, flip_id)
                    var v2 = pack_data(x + 1, y, z + 1, voxel_id, 1, ao2, flip_id)
                    var v3 = pack_data(x, y, z + 1, voxel_id, 1, ao3, flip_id)

                    if _is_sky(heightmap, wx0 + x, wy0 + y - 1, wz0 + z):
                        if flip_id:
                            index = add_data6(vertex_data, index, v1, v3, v0, v1, v2, v3)
                        else:
                            index = add_data6(vertex_data, index, v0, v2, v3, v0, v1, v2)
                    else:
                        if flip_id:
                            cave_index = add_data6(cave_data, cave_index, v1, v3, v0, v1, v2, v3)
                        else:
                            cave_index = add_data6(cave_data, cave_index, v0, v2, v3, v0, v1, v2)

                # ---- right face (x+) ----
                n = c + 1
                if pad[unsafe_offset=n] == 0:
                    var a0_ = ao_tap(pad, n - PAD)
                    var b0_ = ao_tap(pad, n - PAD - PAD_AREA)
                    var c0_ = ao_tap(pad, n - PAD_AREA)
                    var d0_ = ao_tap(pad, n + PAD - PAD_AREA)
                    var e0_ = ao_tap(pad, n + PAD)
                    var f0_ = ao_tap(pad, n + PAD + PAD_AREA)
                    var g0_ = ao_tap(pad, n + PAD_AREA)
                    var h0_ = ao_tap(pad, n - PAD + PAD_AREA)
                    var ao0 = a0_ + b0_ + c0_
                    var ao1 = g0_ + h0_ + a0_
                    var ao2 = e0_ + f0_ + g0_
                    var ao3 = c0_ + d0_ + e0_
                    var flip_id = 0
                    if ao1 + ao3 > ao0 + ao2:
                        flip_id = 1

                    var v0 = pack_data(x + 1, y, z, voxel_id, 2, ao0, flip_id)
                    var v1 = pack_data(x + 1, y + 1, z, voxel_id, 2, ao1, flip_id)
                    var v2 = pack_data(x + 1, y + 1, z + 1, voxel_id, 2, ao2, flip_id)
                    var v3 = pack_data(x + 1, y, z + 1, voxel_id, 2, ao3, flip_id)

                    if _is_sky(heightmap, wx0 + x + 1, wy0 + y, wz0 + z):
                        if flip_id:
                            index = add_data6(vertex_data, index, v3, v0, v1, v3, v1, v2)
                        else:
                            index = add_data6(vertex_data, index, v0, v1, v2, v0, v2, v3)
                    else:
                        if flip_id:
                            cave_index = add_data6(cave_data, cave_index, v3, v0, v1, v3, v1, v2)
                        else:
                            cave_index = add_data6(cave_data, cave_index, v0, v1, v2, v0, v2, v3)

                # ---- left face (x-) ----
                n = c - 1
                if pad[unsafe_offset=n] == 0:
                    var a0_ = ao_tap(pad, n - PAD)
                    var b0_ = ao_tap(pad, n - PAD - PAD_AREA)
                    var c0_ = ao_tap(pad, n - PAD_AREA)
                    var d0_ = ao_tap(pad, n + PAD - PAD_AREA)
                    var e0_ = ao_tap(pad, n + PAD)
                    var f0_ = ao_tap(pad, n + PAD + PAD_AREA)
                    var g0_ = ao_tap(pad, n + PAD_AREA)
                    var h0_ = ao_tap(pad, n - PAD + PAD_AREA)
                    var ao0 = a0_ + b0_ + c0_
                    var ao1 = g0_ + h0_ + a0_
                    var ao2 = e0_ + f0_ + g0_
                    var ao3 = c0_ + d0_ + e0_
                    var flip_id = 0
                    if ao1 + ao3 > ao0 + ao2:
                        flip_id = 1

                    var v0 = pack_data(x, y, z, voxel_id, 3, ao0, flip_id)
                    var v1 = pack_data(x, y + 1, z, voxel_id, 3, ao1, flip_id)
                    var v2 = pack_data(x, y + 1, z + 1, voxel_id, 3, ao2, flip_id)
                    var v3 = pack_data(x, y, z + 1, voxel_id, 3, ao3, flip_id)

                    if _is_sky(heightmap, wx0 + x - 1, wy0 + y, wz0 + z):
                        if flip_id:
                            index = add_data6(vertex_data, index, v3, v1, v0, v3, v2, v1)
                        else:
                            index = add_data6(vertex_data, index, v0, v2, v1, v0, v3, v2)
                    else:
                        if flip_id:
                            cave_index = add_data6(cave_data, cave_index, v3, v1, v0, v3, v2, v1)
                        else:
                            cave_index = add_data6(cave_data, cave_index, v0, v2, v1, v0, v3, v2)

                # ---- back face (z-) ----
                n = c - PAD
                if pad[unsafe_offset=n] == 0:
                    var a0_ = ao_tap(pad, n - 1)
                    var b0_ = ao_tap(pad, n - 1 - PAD_AREA)
                    var c0_ = ao_tap(pad, n - PAD_AREA)
                    var d0_ = ao_tap(pad, n + 1 - PAD_AREA)
                    var e0_ = ao_tap(pad, n + 1)
                    var f0_ = ao_tap(pad, n + 1 + PAD_AREA)
                    var g0_ = ao_tap(pad, n + PAD_AREA)
                    var h0_ = ao_tap(pad, n - 1 + PAD_AREA)
                    var ao0 = a0_ + b0_ + c0_
                    var ao1 = g0_ + h0_ + a0_
                    var ao2 = e0_ + f0_ + g0_
                    var ao3 = c0_ + d0_ + e0_
                    var flip_id = 0
                    if ao1 + ao3 > ao0 + ao2:
                        flip_id = 1

                    var v0 = pack_data(x, y, z, voxel_id, 4, ao0, flip_id)
                    var v1 = pack_data(x, y + 1, z, voxel_id, 4, ao1, flip_id)
                    var v2 = pack_data(x + 1, y + 1, z, voxel_id, 4, ao2, flip_id)
                    var v3 = pack_data(x + 1, y, z, voxel_id, 4, ao3, flip_id)

                    if _is_sky(heightmap, wx0 + x, wy0 + y, wz0 + z - 1):
                        if flip_id:
                            index = add_data6(vertex_data, index, v3, v0, v1, v3, v1, v2)
                        else:
                            index = add_data6(vertex_data, index, v0, v1, v2, v0, v2, v3)
                    else:
                        if flip_id:
                            cave_index = add_data6(cave_data, cave_index, v3, v0, v1, v3, v1, v2)
                        else:
                            cave_index = add_data6(cave_data, cave_index, v0, v1, v2, v0, v2, v3)

                # ---- front face (z+) ----
                n = c + PAD
                if pad[unsafe_offset=n] == 0:
                    var a0_ = ao_tap(pad, n - 1)
                    var b0_ = ao_tap(pad, n - 1 - PAD_AREA)
                    var c0_ = ao_tap(pad, n - PAD_AREA)
                    var d0_ = ao_tap(pad, n + 1 - PAD_AREA)
                    var e0_ = ao_tap(pad, n + 1)
                    var f0_ = ao_tap(pad, n + 1 + PAD_AREA)
                    var g0_ = ao_tap(pad, n + PAD_AREA)
                    var h0_ = ao_tap(pad, n - 1 + PAD_AREA)
                    var ao0 = a0_ + b0_ + c0_
                    var ao1 = g0_ + h0_ + a0_
                    var ao2 = e0_ + f0_ + g0_
                    var ao3 = c0_ + d0_ + e0_
                    var flip_id = 0
                    if ao1 + ao3 > ao0 + ao2:
                        flip_id = 1

                    var v0 = pack_data(x, y, z + 1, voxel_id, 5, ao0, flip_id)
                    var v1 = pack_data(x, y + 1, z + 1, voxel_id, 5, ao1, flip_id)
                    var v2 = pack_data(x + 1, y + 1, z + 1, voxel_id, 5, ao2, flip_id)
                    var v3 = pack_data(x + 1, y, z + 1, voxel_id, 5, ao3, flip_id)

                    if _is_sky(heightmap, wx0 + x, wy0 + y, wz0 + z + 1):
                        if flip_id:
                            index = add_data6(vertex_data, index, v3, v1, v0, v3, v2, v1)
                        else:
                            index = add_data6(vertex_data, index, v0, v2, v1, v0, v3, v2)
                    else:
                        if flip_id:
                            cave_index = add_data6(cave_data, cave_index, v3, v1, v0, v3, v2, v1)
                        else:
                            cave_index = add_data6(cave_data, cave_index, v0, v2, v1, v0, v3, v2)

    vke_free(pad)
    # cave_data is uploaded by the caller before it is freed
    return (index, cave_index, cave_data)
