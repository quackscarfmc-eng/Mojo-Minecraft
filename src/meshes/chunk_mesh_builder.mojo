# meshes/chunk_mesh_builder.mojo -- padded-neighborhood chunk mesher.
#
# INFINITE-WORLD ADAPTATION of the extreme-scale mesher (design unchanged,
# see git history for the full notes): the flat world array addressed by a
# chunk_index formula is gone. build_chunk_mesh now receives a
# MeshNeighborhood -- the 3x3 column pointers around the meshed chunk,
# resolved once per build by worldgrid.grid_fill_neighborhood:
#
#   * the chunk's own voxels are neighborhood center (index 4);
#   * border cells resolve through the 8 side/corner columns;
#   * a missing neighbor (should not happen: meshing waits for the full
#     8-neighborhood) reads as solid OUT_OF_WORLD, so no faces are drawn;
#   * air above a column's stored height reads as empty; below y = 0 and
#     missing columns read as solid (no pointless border faces).
#
# The surface/cave face split (heightmap _is_sky test) is kept, reading
# the CENTER column's 32x32 natural-height array.

from settings import (
    CHUNK_SIZE, CHUNK_AREA, CHUNK_VOL, CHUNK_SHIFT, CHUNK_MASK, WORLD_H,
)
from terrain_gen import CAVE_TOP_MARGIN
from worldgrid import MeshNeighborhood
from mem import mem_malloc_u8, mem_malloc_u32, mem_free
from vk import vke_scratch_u32

# worst-case vertex words per chunk (like the original's
# np.empty(CHUNK_VOL * 18, dtype='uint32'))
comptime MAX_CHUNK_VERTEX_U32 = CHUNK_VOL * 18
comptime MAX_CHUNK_VERTEX_BYTES = MAX_CHUNK_VERTEX_U32 * 4

# padded neighborhood: local coords -1..CHUNK_SIZE map to 0..PAD-1
comptime PAD = CHUNK_SIZE + 2
comptime PAD_AREA = PAD * PAD
comptime PAD_VOL = PAD * PAD * PAD
# marker for cells outside the loaded world: solid (the original drew no
# faces against the world border; missing neighbors behave the same way)
comptime OUT_OF_WORLD = 255


def pack_data(x: Int, y: Int, z: Int, voxel_id: Int, face_id: Int,
              ao_id: Int, flip_id: Int) -> UInt32:
    # x: 6bit  y: 6bit  z: 6bit  voxel_id: 8bit  face_id: 3bit  ao_id: 2bit
    # flip_id: 1bit -- MSB-to-LSB shifts 26 / 20 / 14 / 6 / 3 / 1 / 0
    return (
        (UInt32(x) << 26)
        | (UInt32(y) << 20)
        | (UInt32(z) << 14)
        | (UInt32(voxel_id) << 6)
        | (UInt32(face_id) << 3)
        | (UInt32(ao_id) << 1)
        | UInt32(flip_id)
    )


def fetch_world_voxel(nh: MeshNeighborhood, wx: Int, wy: Int, wz: Int) -> UInt8:
    # border-cell lookup: world coords -> voxel id.
    #   below the world floor / missing neighbor  -> OUT_OF_WORLD (solid)
    #   above the world ceiling                   -> 0 (open sky)
    #   above a column's stored height            -> 0 (implicit air)
    if wy < 0:
        return UInt8(OUT_OF_WORLD)
    if wy >= WORLD_H << CHUNK_SHIFT:
        return UInt8(0)
    var ix = (wx >> CHUNK_SHIFT) - Int(nh.cx0) + 1
    var iz = (wz >> CHUNK_SHIFT) - Int(nh.cz0) + 1
    if ix < 0 or ix > 2 or iz < 0 or iz > 2:
        return UInt8(OUT_OF_WORLD)
    var i = ix + 3 * iz
    var stored = Int(nh.stored[unsafe_offset=i])
    if stored < 0:
        return UInt8(OUT_OF_WORLD)    # neighbor not loaded
    var cy = wy >> CHUNK_SHIFT
    if cy >= stored:
        return UInt8(0)
    var vp = nh.ptrs[unsafe_offset=i]
    return vp[
        unsafe_offset=cy * CHUNK_VOL
        + (wx & CHUNK_MASK) + CHUNK_SIZE * (wz & CHUNK_MASK)
        + CHUNK_AREA * (wy & CHUNK_MASK)
    ]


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


def _is_sky(nh: MeshNeighborhood, ax: Int, ay: Int, az: Int) -> Bool:
    # face classification: the face's air cell is sky-connected when it
    # sits at/above the carve ceiling (height - crust) of its OWN column.
    # Naturally the crust is solid, so no natural face is affected; the
    # boundary exists for PLAYER-DUG pockets in the crust, whose faces
    # must stay visible while the camera is above ground (the render-side
    # camera-underground test uses the same carve-ceiling depth).
    #
    # HOLE FIX: border faces have their air cell in a NEIGHBORING column
    # (x/z +- 1 of the meshed chunk). The old code clamped that cell into
    # the CENTER column's heightmap, so on steep terrain across a chunk
    # border a whole cliff face could be misfiled into the cave stream --
    # invisible above ground, leaving a see-through hole in the world.
    # The column the air cell belongs to decides now.
    #
    # CORNER-HOLE FIX: a border block on a chunk corner edge has air
    # cells in a DIAGONAL column (x AND z +- 1). Those cells classify
    # against the diagonal neighbor's own heightmap now; the old code
    # resolved them through an edge neighbor (N/S overrode E/W), which
    # misfiled the corner strips' faces into the cave stream wherever
    # terrain height stepped sharply across a chunk corner -- thin
    # see-through strips at every affected chunk corner.
    var ix = (ax >> CHUNK_SHIFT) - Int(nh.cx0)
    var iz = (az >> CHUNK_SHIFT) - Int(nh.cz0)
    var heights = nh.heights
    if ix == 0:
        if iz == -1:
            heights = nh.h_n
        elif iz == 1:
            heights = nh.h_s
    elif iz == 0:
        if ix == -1:
            heights = nh.h_w
        elif ix == 1:
            heights = nh.h_e
    elif ix == -1 and iz == -1:
        heights = nh.h_nw
    elif ix == 1 and iz == -1:
        heights = nh.h_ne
    elif ix == -1 and iz == 1:
        heights = nh.h_sw
    elif ix == 1 and iz == 1:
        heights = nh.h_se
    var h = Int(heights[
        unsafe_offset=(az & CHUNK_MASK) * CHUNK_SIZE + (ax & CHUNK_MASK)
    ])
    return ay >= h - CAVE_TOP_MARGIN


def build_chunk_mesh(nh: MeshNeighborhood, cy: Int,
                       want_caves: Bool = True) raises \
        -> Tuple[Int, Int, Pointer[UInt32, MutUntrackedOrigin]]:
    # CAVE-MESH GATING: want_caves=False (set for columns beyond
    # CAVE_MESH_CHUNKS of the camera) drops the CAVE stream entirely --
    # cave chunks are only ever drawn while the camera is underground
    # and within RENDER_DIST_CAVE blocks, so meshing them for the far
    # field would spend ~80% of all vertex memory (and meshing time) on
    # vertices that can never be seen. The streaming pass remeshes a
    # column with its cave stream when the camera comes near
    # (world._cave_rings), before the camera can ever be underground
    # within RENDER_DIST_CAVE of it.
    #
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
    var cave_data = mem_malloc_u32(MAX_CHUNK_VERTEX_U32)
    var pad = mem_malloc_u8(PAD_VOL)

    # STORED-RANGE GUARD (memory-trimmed columns): the center column's
    # voxel buffer only extends to its stored_chunks (the local terrain
    # max); vertical chunks above it are implicit AIR. Reading their
    # (nonexistent) bytes used to be harmless when every column had a
    # full 576 KiB zeroed buffer; the trimmed buffers make it an
    # out-of-bounds read. Chunks past the stored range have no solid
    # voxels by definition -> no faces -> return the empty mesh.
    var center_stored = Int(nh.stored[unsafe_offset=4])
    if center_stored <= 0 or cy >= center_stored:
        mem_free(pad)
        mem_free(cave_data)
        var empty = mem_malloc_u32(1)
        empty[unsafe_offset=0] = 0
        return (0, 0, empty)

    var cx0 = Int(nh.cx0)
    var cz0 = Int(nh.cz0)
    var wx0 = cx0 << CHUNK_SHIFT
    var wy0 = cy << CHUNK_SHIFT
    var wz0 = cz0 << CHUNK_SHIFT
    # this chunk's voxel bytes = neighborhood center, offset by cy
    var center_ptr = nh.ptrs[unsafe_offset=4]
    var base = cy * CHUNK_VOL

    # ---- 1. padded neighborhood fill --------------------------------
    # interior: x-contiguous rows (local x is the fastest world axis)
    for y in range(CHUNK_SIZE):
        var wrow0 = base + CHUNK_AREA * y
        var prow0 = PAD_AREA * (y + 1) + PAD + 1
        for z in range(CHUNK_SIZE):
            var wrow = wrow0 + CHUNK_SIZE * z
            var prow = prow0 + PAD * z
            for x in range(CHUNK_SIZE):
                pad[unsafe_offset=prow + x] = center_ptr[
                    unsafe_offset=wrow + x
                ]

    # borders: the 6 face planes of the padded cube (edges/corners are
    # covered by the plane overlaps; writes are idempotent)
    for a in range(-1, CHUNK_SIZE + 1):
        for b in range(-1, CHUNK_SIZE + 1):
            # px = -1 and px = CHUNK_SIZE planes
            pad[unsafe_offset=0 + PAD * (b + 1) + PAD_AREA * (a + 1)] = \
                fetch_world_voxel(nh, wx0 - 1, wy0 + a, wz0 + b)
            pad[unsafe_offset=(CHUNK_SIZE + 1) + PAD * (b + 1)
                + PAD_AREA * (a + 1)] = \
                fetch_world_voxel(nh, wx0 + CHUNK_SIZE, wy0 + a,
                                  wz0 + b)
            # py = -1 and py = CHUNK_SIZE planes
            pad[unsafe_offset=(a + 1) + PAD * (b + 1) + 0] = \
                fetch_world_voxel(nh, wx0 + a, wy0 - 1, wz0 + b)
            pad[unsafe_offset=(a + 1) + PAD * (b + 1)
                + PAD_AREA * (CHUNK_SIZE + 1)] = \
                fetch_world_voxel(nh, wx0 + a,
                                  wy0 + CHUNK_SIZE, wz0 + b)
            # pz = -1 and pz = CHUNK_SIZE planes
            pad[unsafe_offset=(a + 1) + PAD * 0 + PAD_AREA * (b + 1)] = \
                fetch_world_voxel(nh, wx0 + a, wy0 + b, wz0 - 1)
            pad[unsafe_offset=(a + 1) + PAD * (CHUNK_SIZE + 1)
                + PAD_AREA * (b + 1)] = \
                fetch_world_voxel(nh, wx0 + a, wy0 + b,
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

                    if _is_sky(nh, wx0 + x, wy0 + y + 1, wz0 + z):
                        if flip_id:
                            index = add_data6(vertex_data, index, v1, v0, v3, v1, v3, v2)
                        else:
                            index = add_data6(vertex_data, index, v0, v3, v2, v0, v2, v1)
                    else:
                        if want_caves:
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

                    if _is_sky(nh, wx0 + x, wy0 + y - 1, wz0 + z):
                        if flip_id:
                            index = add_data6(vertex_data, index, v1, v3, v0, v1, v2, v3)
                        else:
                            index = add_data6(vertex_data, index, v0, v2, v3, v0, v1, v2)
                    else:
                        if want_caves:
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

                    if _is_sky(nh, wx0 + x + 1, wy0 + y, wz0 + z):
                        if flip_id:
                            index = add_data6(vertex_data, index, v3, v0, v1, v3, v1, v2)
                        else:
                            index = add_data6(vertex_data, index, v0, v1, v2, v0, v2, v3)
                    else:
                        if want_caves:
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

                    if _is_sky(nh, wx0 + x - 1, wy0 + y, wz0 + z):
                        if flip_id:
                            index = add_data6(vertex_data, index, v3, v1, v0, v3, v2, v1)
                        else:
                            index = add_data6(vertex_data, index, v0, v2, v1, v0, v3, v2)
                    else:
                        if want_caves:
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

                    if _is_sky(nh, wx0 + x, wy0 + y, wz0 + z - 1):
                        if flip_id:
                            index = add_data6(vertex_data, index, v3, v0, v1, v3, v1, v2)
                        else:
                            index = add_data6(vertex_data, index, v0, v1, v2, v0, v2, v3)
                    else:
                        if want_caves:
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

                    if _is_sky(nh, wx0 + x, wy0 + y, wz0 + z + 1):
                        if flip_id:
                            index = add_data6(vertex_data, index, v3, v1, v0, v3, v2, v1)
                        else:
                            index = add_data6(vertex_data, index, v0, v2, v1, v0, v3, v2)
                    else:
                        if want_caves:
                            if flip_id:
                                cave_index = add_data6(cave_data, cave_index, v3, v1, v0, v3, v2, v1)
                            else:
                                cave_index = add_data6(cave_data, cave_index, v0, v2, v1, v0, v3, v2)

    mem_free(pad)
    # cave_data is uploaded by the caller before it is freed
    return (index, cave_index, cave_data)
