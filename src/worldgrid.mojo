# worldgrid.mojo -- streamed voxel storage for the infinite world.
#
# The old engine held one flat 905M-voxel allocation addressed by a fixed
# chunk_index formula (x + WORLD_W*z + WORLD_AREA*y). An infinite world
# cannot do that: chunk columns (32 x 576 x 32) now live in a dynamically
# grown pool owned by WorldGrid, and (cx, cz) -> column lookups go through
# an open-addressing hash table (linear probing, tombstone-free, rehash at
# 70% load). Everything here is plain data over raw pointers, so the whole
# struct is trivially copyable and safe to pass by value into hot paths
# (ray casts, physics, meshing).
#
# Column memory: a column allocates voxel bytes only up to its local
# terrain maximum (stored_chunks of the 18 possible vertical chunks); air
# above the surface is implicit (reads as 0). Player edits above the
# stored range grow the allocation (world.grow_column).
#
# The chunk RECORDS (one per vertical chunk: center + two mesh handles)
# live in a per-column raw array; they carry no voxel data of their own.
# Meshing resolves neighbor voxels through a MeshNeighborhood: the 3x3
# column pointers around the meshed chunk, resolved once per mesh build
# (see chunk_mesh_builder.mojo).

from std.sys import size_of
from std.utils import StaticTuple

from glm import Vec3, vec3
from settings import (
    CHUNK_SIZE, CHUNK_AREA, CHUNK_VOL, CHUNK_SHIFT, CHUNK_MASK, WORLD_H,
)
from mem import (
    mem_malloc_u8, mem_malloc_i32, mem_malloc_i64, mem_malloc_ptrs,
    mem_free, mem_zero_bytes,
)
from vk import vke_mesh_free

# vertical chunks per column and their byte sizes
comptime COL_CHUNKS = WORLD_H                       # 18 (576-tall world)
comptime COL_MAX_BYTES = COL_CHUNKS * CHUNK_VOL     # fully-grown column

# hash table: initial slot count (grown by rehash at 70% load)
comptime GRID_HASH_INIT = 4096
# column pool: initial slot count (grown by copy)
comptime GRID_COLS_INIT = 256
# key packing range: coordinates in [-2^20, 2^20) chunks (32M blocks)
comptime KEY_BIAS = 1 << 20
comptime KEY_SPAN = 1 << 21


def pack_key(cx: Int, cz: Int) -> Int64:
    # (+1) keeps 0 free as the empty-slot sentinel
    var kx = cx + KEY_BIAS
    var kz = cz + KEY_BIAS
    return Int64(kx) * Int64(KEY_SPAN) + Int64(kz) + 1


struct ChunkRec(ImplicitlyCopyable):
    # per vertical chunk: render data only (voxels live in the column)
    var center: Vec3
    var surf_handle: Int       # surface mesh vertex buffer (0 = none)
    var surf_count: Int        # surface vertices to draw
    var cave_handle: Int       # cave mesh vertex buffer (0 = none)
    var cave_count: Int        # cave vertices to draw
    var is_empty: Bool         # no solid voxels -> never meshed/drawn

    def __init__(out self):
        self.center = vec3(0.0, 0.0, 0.0)
        self.surf_handle = 0
        self.surf_count = 0
        self.cave_handle = 0
        self.cave_count = 0
        self.is_empty = True


struct ChunkColumn(ImplicitlyCopyable):
    var cx: Int32
    var cz: Int32
    var used: Bool
    var stored_chunks: Int32   # vertical chunks with allocated bytes
    var gen_mask: Int          # bit cy: generation filled chunk cy
    var meshed: Bool           # all non-empty recs have meshes
    # PERF (render loop): bitmaps of the vertical chunks that actually
    # carry mesh data -- surf_mask: chunk has a surface-stream mesh
    # (always-drawn terrain skin), cave_mask: chunk has a cave-stream
    # mesh (drawn only underground). world.render() iterates ONLY the
    # set bits instead of probing all 18 records per column per frame
    # (~19k columns at 64-chunk render distance: the old 347k
    # rec_render calls/frame collapse to the ones that can draw).
    var surf_mask: Int
    var cave_mask: Int
    # CAVE-MESH GATING: cave faces are only meshed within
    # CAVE_MESH_CHUNKS of the camera (they are never drawn further
    # away, so those vertices would be pure memory waste: ~80% of all
    # vertex memory at large render distances). has_caves records
    # whether the column's meshes were built WITH its cave stream; the
    # streaming pass remeshes columns whose want changes
    # (world._cave_rings).
    var has_caves: Bool
    var voxels: Pointer[UInt8, MutUntrackedOrigin]
    var heights: Pointer[Int32, MutUntrackedOrigin]   # 32 x 32 surface
    var recs: Pointer[ChunkRec, MutUntrackedOrigin]   # COL_CHUNKS entries

    def __init__(out self) raises:
        self.cx = 0
        self.cz = 0
        self.used = False
        self.stored_chunks = 0
        self.gen_mask = 0
        self.meshed = False
        self.surf_mask = 0
        self.cave_mask = 0
        self.has_caves = False
        self.voxels = mem_malloc_u8(1)
        self.heights = mem_malloc_i32(1)
        self.recs = mem_malloc_u8(
            size_of[ChunkRec]()
        ).unsafe_bitcast[ChunkRec]()
        # 1-byte sentinel buffers: this constructor only produces the
        # PARKED (resource-free) slot shape used by _free_column; a live
        # column comes from column_alloc below


def column_alloc(cx: Int, cz: Int) raises -> ChunkColumn:
    # a live, fully-initialized column for (cx, cz): real heights /
    # chunk-record buffers, records zeroed (all mesh handles start at 0
    # = none). The VOXEL buffer is deliberately NOT allocated here:
    # terrain_gen.generate_column allocates exactly `stored_chunks`
    # worth of bytes (the local terrain max + headroom, ~4-6 chunks of
    # the 18 possible) once the height pass has determined it -- at 64
    # chunk render distance the streamed pool holds ~19k columns, and a
    # full 576 KiB per column would be 11 GB of mostly-wasted zeroes.
    # Until then the column carries its 1-byte sentinel (stored_chunks
    # = 0, every voxel read above the stored range is implicit air via
    # grid_voxel_id), and column_alloc_voxels releases the sentinel in
    # the same call that installs the real buffer (so no pointer is
    # ever freed twice).
    var col = ChunkColumn()          # sentinels immediately replaced
    mem_free(col.heights)
    mem_free(col.recs)
    col.cx = Int32(cx)
    col.cz = Int32(cz)
    col.heights = mem_malloc_i32(CHUNK_AREA)
    col.recs = mem_malloc_u8(
        size_of[ChunkRec]() * COL_CHUNKS
    ).unsafe_bitcast[ChunkRec]()
    mem_zero_bytes(
        col.recs.unsafe_bitcast[UInt8](),
        size_of[ChunkRec]() * COL_CHUNKS,
    )
    return col


def column_alloc_voxels(mut col: ChunkColumn, stored_chunks: Int) raises:
    # give a freshly-created column its real voxel storage: exactly
    # stored_chunks * CHUNK_VOL bytes, zeroed (air). Called ONCE by
    # terrain_gen.generate_column after the height pass determines the
    # column's terrain maximum; world.grow_column reallocates upward
    # when the player builds above the natural headroom.
    var sc = stored_chunks
    if sc < 1:
        sc = 1
    if sc > COL_CHUNKS:
        sc = COL_CHUNKS
    mem_free(col.voxels)   # release the 1-byte sentinel
    col.voxels = mem_malloc_u8(sc * CHUNK_VOL)
    mem_zero_bytes(col.voxels, sc * CHUNK_VOL)
    col.stored_chunks = Int32(sc)


struct WorldGrid(ImplicitlyCopyable):
    # hash: open addressing, linear probing, key 0 = empty slot
    var keys: Pointer[Int64, MutUntrackedOrigin]
    var vals: Pointer[Int32, MutUntrackedOrigin]   # column slot or unused
    var hcap: Int
    var hcount: Int
    # column pool: slots are reused via free_slots after unload
    var cols: Pointer[ChunkColumn, MutUntrackedOrigin]
    var col_cap: Int
    var col_count: Int
    var free_slots: Pointer[Int32, MutUntrackedOrigin]
    var free_cap: Int
    var free_len: Int

    def __init__(out self) raises:
        self.hcap = GRID_HASH_INIT
        self.hcount = 0
        self.keys = mem_malloc_i64(self.hcap)
        self.vals = mem_malloc_i32(self.hcap)
        for i in range(self.hcap):
            self.keys[unsafe_offset=i] = 0
        self.col_cap = GRID_COLS_INIT
        self.col_count = 0
        self.cols = mem_malloc_u8(
            size_of[ChunkColumn]() * self.col_cap
        ).unsafe_bitcast[ChunkColumn]()
        self.free_cap = GRID_COLS_INIT
        self.free_len = 0
        self.free_slots = mem_malloc_i32(self.free_cap)


# ---- pool growth helpers (all structs here are trivially copyable, so
# element-wise bitwise stores are safe; byte blobs go through FFI memcpy)

def ring_len(r: Int) -> Int:
    # cells in Chebyshev ring r around a center (ring 0: the center cell)
    if r == 0:
        return 1
    return 8 * r


# PERF (render loop): de Bruijn table for O(1) "index of the lowest
# set bit" -- iterating a column's surf/cave chunk bitmasks touches only
# the set bits (the chunks that actually have a mesh), instead of
# probing all 18 records of every loaded column every frame.
comptime DEBRUIJN_BIT: UInt32 = 0x07C4ACDD
comptime DEBRUIJN_TABLE = StaticTuple[
    Int, 32,
](
    0, 1, 10, 2, 11, 14, 22, 3, 30, 12, 15, 17, 19, 23, 26, 4,
    31, 9, 13, 21, 29, 16, 18, 25, 8, 20, 28, 24, 7, 27, 6, 5,
)


def bit_index_lowest(v: Int) -> Int:
    # v must be a nonzero power of two (fits in 32 bits): its exponent
    var t = UInt32(v)
    var r = Int((t * DEBRUIJN_BIT) >> 27)
    return DEBRUIJN_TABLE[r]


def ring_cell(r: Int, k: Int) -> Tuple[Int, Int]:
    # The k-th cell (dx, dz) of Chebyshev ring r -- the cells with
    # max(|dx|, |dz|) == r -- in the exact order the streaming loops
    # used to visit them with a triple-nested scan (dz outer -r..r,
    # dx inner -r..r, interior cells skipped). First-match-wins searches
    # (find_spawn) rely on that order, so it is part of the contract.
    #   k in [0, 2r+1)      -> top edge     (dx = k-r, dz = -r)
    #   k in [2r+1, 6r-1)    -> side edges   (dx = +-r, dz = -r+1 .. r-1)
    #   k in [6r-1, 8r)      -> bottom edge  (dx = k-6r+1-r, dz = +r)
    if r == 0:
        return (0, 0)
    if k < 2 * r + 1:
        return (k - r, -r)
    if k < 6 * r - 1:
        var j = k - (2 * r + 1)
        var dx = -r if (j % 2 == 0) else r
        return (dx, -r + 1 + j // 2)
    var j = k - (6 * r - 1)
    return (j - r, r)


def _grow_cols(mut g: WorldGrid) raises:
    var ncap = g.col_cap * 2
    var ncu = mem_malloc_u8(
        size_of[ChunkColumn]() * ncap
    ).unsafe_bitcast[ChunkColumn]()
    for i in range(g.col_count):
        ncu[unsafe_offset=i] = g.cols[unsafe_offset=i]
    mem_free(g.cols)
    g.cols = ncu
    g.col_cap = ncap


def _grow_free(mut g: WorldGrid) raises:
    var ncap = g.free_cap * 2
    var nf = mem_malloc_i32(ncap)
    for i in range(g.free_len):
        nf[unsafe_offset=i] = g.free_slots[unsafe_offset=i]
    mem_free(g.free_slots)
    g.free_slots = nf
    g.free_cap = ncap


def _hash_grow(mut g: WorldGrid) raises:
    var ncap = g.hcap * 2
    var nkeys = mem_malloc_i64(ncap)
    var nvals = mem_malloc_i32(ncap)
    for i in range(ncap):
        nkeys[unsafe_offset=i] = 0
    for i in range(g.hcap):
        var k = g.keys[unsafe_offset=i]
        if k != 0:
            var j = Int(k % Int64(ncap))
            if j < 0:
                j += ncap
            while nkeys[unsafe_offset=j] != 0:
                j += 1
                if j == ncap:
                    j = 0
            nkeys[unsafe_offset=j] = k
            nvals[unsafe_offset=j] = g.vals[unsafe_offset=i]
    mem_free(g.keys)
    mem_free(g.vals)
    g.keys = nkeys
    g.vals = nvals
    g.hcap = ncap


# ---- hash operations ----

def grid_get(g: WorldGrid, cx: Int, cz: Int) -> Int:
    # column slot for (cx, cz), or -1 when not loaded
    var k = pack_key(cx, cz)
    var j = Int(k % Int64(g.hcap))
    if j < 0:
        j += g.hcap
    while g.keys[unsafe_offset=j] != 0:
        if g.keys[unsafe_offset=j] == k:
            return Int(g.vals[unsafe_offset=j])
        j += 1
        if j == g.hcap:
            j = 0
    return -1


def _alloc_slot(mut g: WorldGrid) raises -> Int:
    # the next column-pool slot: a freed one when available, else the
    # tail of the pool (growing it when full)
    if g.free_len > 0:
        g.free_len -= 1
        return Int(g.free_slots[unsafe_offset=g.free_len])
    if g.col_count == g.col_cap:
        _grow_cols(g)
    var s = g.col_count
    g.col_count += 1
    return s


def grid_place(mut g: WorldGrid, cx: Int, cz: Int, col: ChunkColumn) raises:
    # insert a fully initialized column (hash grow handled here);
    # (cx, cz) must not already be present
    var k = pack_key(cx, cz)
    if g.hcount * 10 >= g.hcap * 7:
        _hash_grow(g)
    var j = Int(k % Int64(g.hcap))
    if j < 0:
        j += g.hcap
    while g.keys[unsafe_offset=j] != 0:
        j += 1
        if j == g.hcap:
            j = 0
    g.keys[unsafe_offset=j] = k

    var slot = _alloc_slot(g)
    g.cols[unsafe_offset=slot] = col
    g.cols[unsafe_offset=slot].used = True
    g.vals[unsafe_offset=j] = Int32(slot)
    g.hcount += 1


def grid_remove(mut g: WorldGrid, cx: Int, cz: Int) raises -> Int:
    # remove + free the column's memory; returns the freed slot or -1.
    # Hash entries are deleted by re-inserting the probe chain after the
    # removed slot (standard open-addressing deletion without tombstones).
    var k = pack_key(cx, cz)
    var j = Int(k % Int64(g.hcap))
    if j < 0:
        j += g.hcap
    while g.keys[unsafe_offset=j] != 0:
        if g.keys[unsafe_offset=j] == k:
            break
        j += 1
        if j == g.hcap:
            j = 0
    if g.keys[unsafe_offset=j] == 0:
        return -1
    var slot = Int(g.vals[unsafe_offset=j])
    g.keys[unsafe_offset=j] = 0
    g.hcount -= 1

    # rehash the contiguous run that follows the removed slot
    var n = (j + 1) % g.hcap
    while g.keys[unsafe_offset=n] != 0:
        var nk = g.keys[unsafe_offset=n]
        var nv = g.vals[unsafe_offset=n]
        g.keys[unsafe_offset=n] = 0
        var p = Int(nk % Int64(g.hcap))
        if p < 0:
            p += g.hcap
        while g.keys[unsafe_offset=p] != 0:
            p += 1
            if p == g.hcap:
                p = 0
        g.keys[unsafe_offset=p] = nk
        g.vals[unsafe_offset=p] = nv
        n = (n + 1) % g.hcap

    _free_column(g, slot)
    if g.free_len == g.free_cap:
        _grow_free(g)
    g.free_slots[unsafe_offset=g.free_len] = Int32(slot)
    g.free_len += 1
    return slot


def _free_column(g: WorldGrid, slot: Int) raises:
    # release every GPU + CPU resource owned by the column
    var col = g.cols[unsafe_offset=slot]
    for cy in range(COL_CHUNKS):
        var rec = col.recs[unsafe_offset=cy]
        if rec.surf_handle != 0:
            vke_mesh_free(rec.surf_handle)
        if rec.cave_handle != 0:
            vke_mesh_free(rec.cave_handle)
    mem_free(col.voxels)
    mem_free(col.heights)
    mem_free(col.recs)
    var dead = ChunkColumn()
    dead.used = False
    # do NOT reuse the sentinel buffers: close them so the slot holds no
    # resources while parked on the free list
    mem_free(dead.voxels)
    mem_free(dead.heights)
    mem_free(dead.recs)
    g.cols[unsafe_offset=slot] = dead


# ---- voxel access ----

def grid_voxel_id(g: WorldGrid, wx: Int, wy: Int, wz: Int) -> Int:
    # voxel id at world integer coordinates; unloaded columns and the air
    # above any column read as 0. Below the world floor reads as 0 too
    # (it cannot be targeted by the ray cast; physics treats y < 0 as
    # solid bedrock separately).
    if wy < 0 or wy >= WORLD_H * CHUNK_SIZE:
        return 0
    var cx = wx >> CHUNK_SHIFT
    var cz = wz >> CHUNK_SHIFT
    var slot = grid_get(g, cx, cz)
    if slot < 0:
        return 0
    var col = g.cols[unsafe_offset=slot]
    var cy = wy >> CHUNK_SHIFT
    if cy >= Int(col.stored_chunks):
        return 0
    var li = (wx & CHUNK_MASK) + CHUNK_SIZE * (wz & CHUNK_MASK) \
        + CHUNK_AREA * (wy & CHUNK_MASK)
    return Int(col.voxels[unsafe_offset=cy * CHUNK_VOL + li])


def grid_is_solid(g: WorldGrid, wx: Int, wy: Int, wz: Int) -> Bool:
    # physics view: the invisible floor below y = 0 acts as bedrock so a
    # dug-through column cannot drop the player into an endless void
    if wy < 0:
        return True
    return grid_voxel_id(g, wx, wy, wz) != 0


# ---- mesh neighborhood ----

struct MeshNeighborhood(ImplicitlyCopyable):
    # 3x3 column voxel pointers around a meshed chunk (scratch arrays
    # owned by World, filled by grid_fill_neighborhood); missing columns
    # are marked stored = -1 and read as OUT_OF_WORLD (solid) by the mesher
    var ptrs: Pointer[Pointer[UInt8, MutUntrackedOrigin], MutUntrackedOrigin]
    var stored: Pointer[Int32, MutUntrackedOrigin]
    var heights: Pointer[Int32, MutUntrackedOrigin]  # center column 32x32
    # edge-neighbor heightmaps (N/S/E/W columns of the 3x3 ring). Border
    # faces of the meshed chunk have their AIR CELL in the neighboring
    # column, so the surface/cave classification must use THAT column's
    # height -- the center's height misfiled cliff faces at chunk borders
    # into the cave stream (invisible above ground = see-through holes
    # in the world, HOLE FIX). Missing neighbors fall back to the center.
    var h_n: Pointer[Int32, MutUntrackedOrigin]
    var h_s: Pointer[Int32, MutUntrackedOrigin]
    var h_e: Pointer[Int32, MutUntrackedOrigin]
    var h_w: Pointer[Int32, MutUntrackedOrigin]
    # DIAGONAL-neighbor heightmaps (NW/NE/SW/SE columns of the 3x3 ring).
    # CORNER-HOLE FIX: a border block on a chunk corner edge (local x AND
    # z both at a face border) has the air cells of its x/z side faces in
    # a DIAGONAL column. The old code classified those cells against an
    # edge neighbor's heightmap (the N/S branch overrode the E/W one), so
    # wherever terrain height stepped sharply across a chunk corner the
    # affected faces were misfiled into the cave stream -- invisible from
    # above ground, leaving thin see-through strips at chunk corners
    # ("blocks with missing faces at large distances"). The diagonal
    # column the air cell actually belongs to decides now.
    var h_nw: Pointer[Int32, MutUntrackedOrigin]
    var h_ne: Pointer[Int32, MutUntrackedOrigin]
    var h_sw: Pointer[Int32, MutUntrackedOrigin]
    var h_se: Pointer[Int32, MutUntrackedOrigin]
    var cx0: Int32
    var cz0: Int32

    def __init__(out self,
                 ptrs: Pointer[
                     Pointer[UInt8, MutUntrackedOrigin], MutUntrackedOrigin
                 ],
                 stored: Pointer[Int32, MutUntrackedOrigin],
                 heights: Pointer[Int32, MutUntrackedOrigin],
                 h_n: Pointer[Int32, MutUntrackedOrigin],
                 h_s: Pointer[Int32, MutUntrackedOrigin],
                 h_e: Pointer[Int32, MutUntrackedOrigin],
                 h_w: Pointer[Int32, MutUntrackedOrigin],
                 h_nw: Pointer[Int32, MutUntrackedOrigin],
                 h_ne: Pointer[Int32, MutUntrackedOrigin],
                 h_sw: Pointer[Int32, MutUntrackedOrigin],
                 h_se: Pointer[Int32, MutUntrackedOrigin],
                 cx0: Int32, cz0: Int32):
        self.ptrs = ptrs
        self.stored = stored
        self.heights = heights
        self.h_n = h_n
        self.h_s = h_s
        self.h_e = h_e
        self.h_w = h_w
        self.h_nw = h_nw
        self.h_ne = h_ne
        self.h_sw = h_sw
        self.h_se = h_se
        self.cx0 = cx0
        self.cz0 = cz0


def grid_fill_neighborhood(g: WorldGrid, mut nh: MeshNeighborhood,
                           cx: Int, cz: Int) raises:
    nh.cx0 = Int32(cx)
    nh.cz0 = Int32(cz)
    var center = grid_get(g, cx, cz)
    if center < 0:
        return    # neighborhood center must exist (every caller checks)
    nh.heights = g.cols[unsafe_offset=center].heights
    # edge-neighbor heightmaps (HOLE FIX: border faces classify against
    # their air cell's OWN column; missing neighbors use the center)
    nh.h_n = nh.heights
    nh.h_s = nh.heights
    nh.h_e = nh.heights
    nh.h_w = nh.heights
    # diagonal-neighbor heightmaps (CORNER-HOLE FIX; center fallback)
    nh.h_nw = nh.heights
    nh.h_ne = nh.heights
    nh.h_sw = nh.heights
    nh.h_se = nh.heights
    for dz in range(-1, 2):
        for dx in range(-1, 2):
            var i = (dx + 1) + 3 * (dz + 1)
            var slot = grid_get(g, cx + dx, cz + dz)
            if slot >= 0:
                var col = g.cols[unsafe_offset=slot]
                nh.ptrs[unsafe_offset=i] = col.voxels
                nh.stored[unsafe_offset=i] = col.stored_chunks
                if dx == 0 and dz == -1:
                    nh.h_n = col.heights
                elif dx == 0 and dz == 1:
                    nh.h_s = col.heights
                elif dx == 1 and dz == 0:
                    nh.h_e = col.heights
                elif dx == -1 and dz == 0:
                    nh.h_w = col.heights
                elif dx == -1 and dz == -1:
                    nh.h_nw = col.heights
                elif dx == 1 and dz == -1:
                    nh.h_ne = col.heights
                elif dx == -1 and dz == 1:
                    nh.h_sw = col.heights
                elif dx == 1 and dz == 1:
                    nh.h_se = col.heights
            else:
                nh.stored[unsafe_offset=i] = -1
