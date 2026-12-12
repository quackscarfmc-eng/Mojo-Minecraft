# worldgrid.mojo -- streamed voxel storage for the infinite world.
#
# The old engine held one flat 905M-voxel allocation addressed by a fixed
# chunk_index formula (x + WORLD_W*z + WORLD_AREA*y). An infinite world
# cannot do that: chunk columns (32 x 384 x 32) now live in a dynamically
# grown pool owned by WorldGrid, and (cx, cz) -> column lookups go through
# an open-addressing hash table (linear probing, tombstone-free, rehash at
# 70% load). Everything here is plain data over raw pointers, so the whole
# struct is trivially copyable and safe to pass by value into hot paths
# (ray casts, physics, meshing).
#
# Column memory: a column allocates voxel bytes only up to its local
# terrain maximum (stored_chunks of the 12 possible vertical chunks); air
# above the surface is implicit (reads as 0). Player edits above the
# stored range grow the allocation (world.grow_column).
#
# The chunk RECORDS (one per vertical chunk: center + two mesh handles)
# live in a per-column raw array; they carry no voxel data of their own.
# Meshing resolves neighbor voxels through a MeshNeighborhood: the 3x3
# column pointers around the meshed chunk, resolved once per mesh build
# (see chunk_mesh_builder.mojo).

from std.sys import size_of
from std.ffi import external_call, c_size_t

from glm import Vec3, vec3
from settings import (
    CHUNK_SIZE, CHUNK_AREA, CHUNK_VOL, CHUNK_SHIFT, CHUNK_MASK, WORLD_H,
)
from vk import vke_mesh_free

# vertical chunks per column and their byte sizes
comptime COL_CHUNKS = WORLD_H                       # 12
comptime COL_MAX_BYTES = COL_CHUNKS * CHUNK_VOL     # fully-grown column

# hash table: initial slot count (grown by rehash at 70% load)
comptime GRID_HASH_INIT = 4096
# column pool: initial slot count (grown by copy)
comptime GRID_COLS_INIT = 256
# key packing range: coordinates in [-2^20, 2^20) chunks (32M blocks)
comptime KEY_BIAS = 1 << 20
comptime KEY_SPAN = 1 << 21


def _malloc_bytes(n: Int) raises -> Pointer[UInt8, MutUntrackedOrigin]:
    return external_call["malloc", Pointer[UInt8, MutUntrackedOrigin]](
        c_size_t(n)
    )


def _malloc_i64(n: Int) raises -> Pointer[Int64, MutUntrackedOrigin]:
    return external_call["malloc", Pointer[Int64, MutUntrackedOrigin]](
        c_size_t(n * 8)
    )


def _malloc_i32(n: Int) raises -> Pointer[Int32, MutUntrackedOrigin]:
    return external_call["malloc", Pointer[Int32, MutUntrackedOrigin]](
        c_size_t(n * 4)
    )


def _malloc_ptrs(n: Int) raises -> Pointer[
    Pointer[UInt8, MutUntrackedOrigin], MutUntrackedOrigin
]:
    return external_call[
        "malloc", Pointer[Pointer[UInt8, MutUntrackedOrigin],
                          MutUntrackedOrigin]
    ](c_size_t(n * 8))


def _zero_bytes(p: Pointer[UInt8, MutUntrackedOrigin], n: Int) raises:
    # void* memset -- freshly malloc'd column buffers MUST be zeroed:
    # generation only fills voxels up to each column's surface, and air
    # above it must read as 0 (malloc reuse would otherwise surface stale
    # bytes as phantom solid blocks)
    _ = external_call["memset", c_size_t](p, 0, c_size_t(n))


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
        self.voxels = _malloc_bytes(1)
        self.heights = _malloc_i32(1)
        self.recs = external_call[
            "malloc", Pointer[ChunkRec, MutUntrackedOrigin]
        ](c_size_t(size_of[ChunkRec]()))
        # sentinel allocation; grid_place overwrites all of them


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
        self.keys = _malloc_i64(self.hcap)
        self.vals = _malloc_i32(self.hcap)
        for i in range(self.hcap):
            self.keys[unsafe_offset=i] = 0
        self.col_cap = GRID_COLS_INIT
        self.col_count = 0
        self.cols = external_call[
            "malloc", Pointer[ChunkColumn, MutUntrackedOrigin]
        ](c_size_t(size_of[ChunkColumn]() * self.col_cap))
        self.free_cap = GRID_COLS_INIT
        self.free_len = 0
        self.free_slots = _malloc_i32(self.free_cap)


# ---- pool growth helpers (all structs here are trivially copyable, so
# element-wise bitwise stores are safe; byte blobs go through FFI memcpy)

def _grow_cols(mut g: WorldGrid) raises:
    var ncap = g.col_cap * 2
    var ncu = external_call[
        "malloc", Pointer[ChunkColumn, MutUntrackedOrigin]
    ](c_size_t(size_of[ChunkColumn]() * ncap))
    for i in range(g.col_count):
        ncu[unsafe_offset=i] = g.cols[unsafe_offset=i]
    external_call["free", NoneType](g.cols)
    g.cols = ncu
    g.col_cap = ncap


def _grow_free(mut g: WorldGrid) raises:
    var ncap = g.free_cap * 2
    var nf = _malloc_i32(ncap)
    for i in range(g.free_len):
        nf[unsafe_offset=i] = g.free_slots[unsafe_offset=i]
    external_call["free", NoneType](g.free_slots)
    g.free_slots = nf
    g.free_cap = ncap


def _hash_grow(mut g: WorldGrid) raises:
    var ncap = g.hcap * 2
    var nkeys = _malloc_i64(ncap)
    var nvals = _malloc_i32(ncap)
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
    external_call["free", NoneType](g.keys)
    external_call["free", NoneType](g.vals)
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
    external_call["free", NoneType](col.voxels)
    external_call["free", NoneType](col.heights)
    external_call["free", NoneType](col.recs)
    var dead = ChunkColumn()
    dead.used = False
    # do NOT reuse the sentinel buffers: close them so the slot holds no
    # resources while parked on the free list
    external_call["free", NoneType](dead.voxels)
    external_call["free", NoneType](dead.heights)
    external_call["free", NoneType](dead.recs)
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
    var cx0: Int32
    var cz0: Int32

    def __init__(out self,
                 ptrs: Pointer[
                     Pointer[UInt8, MutUntrackedOrigin], MutUntrackedOrigin
                 ],
                 stored: Pointer[Int32, MutUntrackedOrigin],
                 heights: Pointer[Int32, MutUntrackedOrigin],
                 cx0: Int32, cz0: Int32):
        self.ptrs = ptrs
        self.stored = stored
        self.heights = heights
        self.cx0 = cx0
        self.cz0 = cz0


def grid_fill_neighborhood(g: WorldGrid, mut nh: MeshNeighborhood,
                           cx: Int, cz: Int) raises:
    nh.cx0 = Int32(cx)
    nh.cz0 = Int32(cz)
    var center = grid_get(g, cx, cz)
    if center >= 0:
        nh.heights = g.cols[unsafe_offset=center].heights
    for dz in range(-1, 2):
        for dx in range(-1, 2):
            var i = (dx + 1) + 3 * (dz + 1)
            var slot = grid_get(g, cx + dx, cz + dz)
            if slot >= 0:
                var col = g.cols[unsafe_offset=slot]
                nh.ptrs[unsafe_offset=i] = col.voxels
                nh.stored[unsafe_offset=i] = col.stored_chunks
            else:
                nh.stored[unsafe_offset=i] = -1
    # keep the unused center height pointer defined for missing centers
    if center < 0:
        nh.heights = g.cols[unsafe_offset=0].heights
