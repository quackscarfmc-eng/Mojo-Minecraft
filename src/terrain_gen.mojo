# terrain_gen.mojo -- infinite procedural world generation.
#
# INFINITE-WORLD REWRITE of the extreme-scale generator (the island
# version is preserved in git history). Three changes drive it:
#
#  1. NO WORLD EDGE. The radial island falloff is replaced by a
#     low-frequency continent/ocean mask: domain-warped continental noise
#     smoothly blends the full mountainous relief into ocean floor, so
#     walking forever crosses endless coastlines, continents, mountain
#     ranges, rivers and caves. All height features are functions of
#     world coordinates only.
#
#  2. PER-COLUMN DETERMINISM. The old generator consumed one global RNG
#     stream in column order -- fine for a fixed world, wrong for one
#     generated on demand. Every column now derives its own RNG seed from
#     (SEED, cx, cz) (splitmix64), so biome dither and tree placement are
#     identical no matter when or in what order a column is generated.
#
#  3. COLUMN-MAJOR GENERATION (kept). Terrain is generated one chunk
#     COLUMN (32 x 576 x 32) at a time into the column's own buffers: the
#     height pass and the cave-noise lattice are computed once and shared
#     by all 18 vertical chunks. Cave carving still uses the step-4
#     lattice trilinear field (~1/100 of the per-voxel noise3 calls).
#
# HEIGHT/DEPTH UPDATE: the whole terrain band is lifted by
# TERRAIN_Y_SHIFT (settings.mojo) inside get_height(). The surface moves
# up (sea level ~70, ocean floor ~67) and the world below it gains real
# DEPTH -- the cave carver's y=5..surface-9 band now spans ~100+ blocks
# of deep stone instead of ~40 -- while MAX_TERRAIN_H rose from 372 to
# 560 so mountain ridges keep their natural peaks instead of clipping
# flat against the old 372-block ceiling (the 576-tall world leaves
# tree headroom above the new cap).
#
# Everything is budgeted and streamed from world.mojo; a column costs
# roughly half a millisecond on a modern CPU.

from std.math import sqrt, pow

from noise import NoiseState, noise2, noise3, rand01
from mem import mem_malloc_i32, mem_free
from settings import (
    CHUNK_SIZE, CHUNK_AREA, CHUNK_VOL,
    CHUNK_SHIFT, CHUNK_MASK, WORLD_H, TERRAIN_Y_SHIFT,
    SNOW, GRASS, DIRT, STONE, SAND, LEAVES, WOOD,
    SNOW_LVL, STONE_LVL, DIRT_LVL, GRASS_LVL,
    TREE_PROBABILITY, TREE_HEIGHT, TREE_H_HEIGHT, TREE_H_WIDTH,
    WATER_LINE,
)
from worldgrid import (
    COL_CHUNKS, ChunkColumn, column_alloc_voxels, ring_len, ring_cell,
)

# ---- terrain shape (tuned against a Python opensimplex prototype) ----
comptime WARP_FREQ: Float64 = 0.004     # domain-warp frequency
comptime WARP_AMP: Float64 = 60.0       # domain-warp strength (blocks)
comptime CONT_FREQ: Float64 = 0.00063   # continent/ocean mask (~1.6 km)
comptime CONT_LOW: Float64 = 0.0        # smoothstep window ocean -> land
comptime CONT_HIGH: Float64 = 0.16
comptime OCEAN_FLOOR: Float64 = 3.0
comptime BASE_H: Float64 = 46.0         # continental base height
comptime BASE_AMP: Float64 = 34.0
comptime HILLS_AMP: Float64 = 12.0
comptime DETAIL_AMP: Float64 = 6.0
comptime MASK_LOW: Float64 = -0.08      # mountain-mass smoothstep window
comptime MASK_HIGH: Float64 = 0.5
comptime RIDGE1_FREQ: Float64 = 0.0042  # primary ridged octave
comptime RIDGE1_AMP: Float64 = 260.0
comptime RIDGE1_SHARP: Float64 = 2.2
comptime RIDGE2_FREQ: Float64 = 0.0125  # secondary ridged octave
comptime RIDGE2_AMP: Float64 = 95.0
comptime RIDGE2_SHARP: Float64 = 1.6
comptime MASSIF_BASE: Float64 = 25.0    # plateau lift under mountain masses
comptime RIVER_FREQ: Float64 = 0.0028
comptime RIVER_WINDOW: Float64 = 0.17   # |noise| < window -> valley floor
comptime RIVER_DEPTH: Float64 = 0.85
comptime TERRAIN_Y_SHIFT_F: Float64 = Float64(TERRAIN_Y_SHIFT)
comptime MAX_TERRAIN_H: Float64 = 560.0  # 576-tall world; tree headroom

# ---- cave system ----
comptime CAVE_STEP = 4                            # lattice step (blocks)
comptime CAVE_LXN = CHUNK_SIZE // CAVE_STEP + 1    # 9 points per x/z axis
comptime CAVE_LYN = (WORLD_H * CHUNK_SIZE) // CAVE_STEP + 2  # 146 levels
comptime CAVE_LATTICE_VOL = CAVE_LXN * CAVE_LXN * CAVE_LYN
comptime CAVE_FREQ_XZ: Float64 = 0.05            # squashed y -> wide caverns
comptime CAVE_FREQ_Y: Float64 = 0.085
comptime CAVE_THRESH: Float64 = 0.22              # carve when field > thresh
comptime CAVE_TOP_MARGIN = 8                      # solid crust under surface
comptime CAVE_FLOOR = 4                           # solid floor above y=0

# voxel bytes kept above the natural surface for trees + player building
# (a fresh column stores (max_h + BUILD_HEADROOM) rounded up to chunks)
comptime BUILD_HEADROOM = 16


struct GenStats(ImplicitlyCopyable):
    # world-build statistics (VKE_BENCH report / README numbers)
    var columns: Int
    var height_min: Int
    var height_max: Int
    var height_sum: Int
    var ocean_cols: Int
    var snow_cols: Int
    var solid_voxels: Int
    var carved_voxels: Int

    def __init__(out self):
        self.columns = 0
        self.height_min = 1 << 30
        self.height_max = 0
        self.height_sum = 0
        self.ocean_cols = 0
        self.snow_cols = 0
        self.solid_voxels = 0
        self.carved_voxels = 0


def splitmix64(x: UInt64) -> UInt64:
    var z = x + UInt64(0x9E3779B97F4A7C15)
    z = (z ^ (z >> 30)) * UInt64(0xBF58476D1CE4E5B9)
    z = (z ^ (z >> 27)) * UInt64(0x94D049BB133111EB)
    return z ^ (z >> 31)


def column_rng(seed: Int, cx: Int, cz: Int) -> UInt64:
    # deterministic per-column RNG seed (independent of generation order)
    var sx = UInt64(cx & 0xFFFFFFFF)
    var sz = UInt64(cz & 0xFFFFFFFF)
    var s = UInt64(seed & 0xFFFFFFFFFFFFFFFF)
    return splitmix64(s ^ splitmix64(sx * 0xC2B2AE3D27D4EB4F)
                      ^ (splitmix64(sz * 0xD6E8FEB86659FD93) << 1))


def get_height(state: NoiseState, x: Int, z: Int) -> Float64:
    # surface height of any world column -- pure function of coordinates
    # (safe to call at render time for the camera-underground test).
    # Returns ABSOLUTE world Y (the terrain band is lifted by
    # TERRAIN_Y_SHIFT to make room for the deep underground below sea
    # level; see the header note).
    var fx = Float64(x)
    var fz = Float64(z)

    # ---- domain warp: organic coastlines and ridge wander ----
    var qx = noise2(state, fx * WARP_FREQ + 137.0, fz * WARP_FREQ - 91.0)
    var qz = noise2(state, fx * WARP_FREQ - 559.0, fz * WARP_FREQ + 241.0)
    var wx = fx + WARP_AMP * qx
    var wz = fz + WARP_AMP * qz

    # ---- continent/ocean mask: endless coastlines instead of an island ----
    var cm = noise2(state, wx * CONT_FREQ + 711.0, wz * CONT_FREQ - 433.0)
    var t = (cm - CONT_LOW) / (CONT_HIGH - CONT_LOW)
    t = min(1.0, max(0.0, t))
    var land = t * t * (3.0 - 2.0 * t)

    # ---- continental base + rolling hills + fine detail ----
    var base = BASE_H + BASE_AMP * noise2(state, wx * 0.0017, wz * 0.0017)
    var hills = HILLS_AMP * noise2(state, wx * 0.013, wz * 0.013)
    hills += DETAIL_AMP * noise2(state, fx * 0.045, fz * 0.045)

    # ---- mountain-mass mask (smoothstep, ~1/3 of the land) ----
    var mm = noise2(state, wx * 0.0011 + 411.0, wz * 0.0011 - 317.0)
    var tm = (mm - MASK_LOW) / (MASK_HIGH - MASK_LOW)
    tm = min(1.0, max(0.0, tm))
    var m = tm * tm * (3.0 - 2.0 * tm)

    # ---- ridged octaves: sharp alpine ridgelines ----
    var r1 = 1.0 - abs(noise2(state, wx * RIDGE1_FREQ, wz * RIDGE1_FREQ))
    var r2 = 1.0 - abs(noise2(state, wx * RIDGE2_FREQ, wz * RIDGE2_FREQ))
    var ridge = pow(r1, RIDGE1_SHARP) * RIDGE1_AMP
    ridge += pow(r2, RIDGE2_SHARP) * RIDGE2_AMP

    # ---- river / ravine network ----
    var rv = abs(noise2(state, wx * RIVER_FREQ + 811.0, wz * RIVER_FREQ + 811.0))
    var valley = max(0.0, RIVER_WINDOW - rv) / RIVER_WINDOW
    var carve = pow(valley, 1.6) * min(base + ridge * m, 150.0) * RIVER_DEPTH

    var relief = base + hills + MASSIF_BASE * m + ridge * m - carve
    relief = max(relief, OCEAN_FLOOR)
    var h = relief * land + OCEAN_FLOOR * (1.0 - land)
    # lift the terrain band (world depth) and cap below the world top so
    # the tallest ridges + trees always fit the 576-tall column
    return min(h + TERRAIN_Y_SHIFT_F, MAX_TERRAIN_H)


def get_height_int(state: NoiseState, x: Int, z: Int) -> Int:
    # Python's int() truncates toward zero (heights are always >= 3 here)
    return Int(get_height(state, x, z))


def find_spawn(state: NoiseState) -> Tuple[Float64, Float64]:
    # spiral out from the origin in 8-block steps until a dry-land column
    # shows up; returns the spawn (x + 0.5, z + 0.5) center-cell position.
    # Ring cells are visited nearest-ring-first in ring_cell order
    # (dz-outer, dx-inner), so the FIRST dry column found is deterministic.
    var best_x = 8
    var best_z = 8
    var found = False
    for ri in range(0, 256):
        for k in range(ring_len(ri)):
            var (dx, dz) = ring_cell(ri, k)
            var wx = 8 + dx * 8
            var wz = 8 + dz * 8
            if get_height(state, wx, wz) > WATER_LINE + 3.0:
                best_x = wx
                best_z = wz
                found = True
                break
        if found:
            break
    return (Float64(best_x) + 0.5, Float64(best_z) + 0.5)


def get_index(x: Int, y: Int, z: Int) -> Int:
    return x + CHUNK_SIZE * z + CHUNK_AREA * y


def band_surface_id(ry: Int) -> Int:
    # dithered biome band for the top voxel of a column
    if SNOW_LVL <= ry:
        return SNOW
    if STONE_LVL <= ry and ry < SNOW_LVL:
        return STONE
    if DIRT_LVL <= ry and ry < STONE_LVL:
        return DIRT
    if GRASS_LVL <= ry and ry < DIRT_LVL:
        return GRASS
    return SAND


def place_tree(mut state: NoiseState,
               voxels: Pointer[UInt8, MutUntrackedOrigin],
               x: Int, y: Int, z: Int):
    # one tree rooted at local (x, y, z) -- the grass voxel -- of the
    # chunk column. Writes go through world coordinates so the
    # trunk/leaves correctly span the vertical chunk boundaries (the
    # original could only write within one chunk and skipped trees near a
    # chunk's top). The caller guarantees y + TREE_HEIGHT fits the
    # column's stored height.
    if x - TREE_H_WIDTH < 0 or x + TREE_H_WIDTH >= CHUNK_SIZE:
        return
    if z - TREE_H_WIDTH < 0 or z + TREE_H_WIDTH >= CHUNK_SIZE:
        return

    # dirt under the trunk
    voxels[
        unsafe_offset=CHUNK_VOL * (y >> CHUNK_SHIFT)
        + x + (z << CHUNK_SHIFT) + (CHUNK_AREA * (y & CHUNK_MASK))
    ] = UInt8(DIRT)

    # leaves
    var m = 0
    var n = 0
    for iy in range(TREE_H_HEIGHT, TREE_HEIGHT - 1):
        var k = iy % 2
        var rng = Int(rand01(state) * 2.0)
        for ix in range(-TREE_H_WIDTH + m, TREE_H_WIDTH - m * rng):
            for iz in range(-TREE_H_WIDTH + m * rng, TREE_H_WIDTH - m):
                var mm = (ix + iz) % 4
                if mm < 0:
                    mm += 4
                if mm != 0:
                    var ly = y + iy
                    voxels[
                        unsafe_offset=CHUNK_VOL * (ly >> CHUNK_SHIFT)
                        + (x + ix + k) + ((z + iz + k) << CHUNK_SHIFT)
                        + (CHUNK_AREA * (ly & CHUNK_MASK))
                    ] = UInt8(LEAVES)
        if n > 0:
            m += 1
        elif n > 1:
            m += 3
        n += 1

    # tree trunk
    for iy in range(1, TREE_HEIGHT - 2):
        var ly = y + iy
        voxels[
            unsafe_offset=CHUNK_VOL * (ly >> CHUNK_SHIFT)
            + x + (z << CHUNK_SHIFT) + (CHUNK_AREA * (ly & CHUNK_MASK))
        ] = UInt8(WOOD)

    # canopy top
    var ty = y + TREE_HEIGHT - 2
    voxels[
        unsafe_offset=CHUNK_VOL * (ty >> CHUNK_SHIFT)
        + x + (z << CHUNK_SHIFT) + (CHUNK_AREA * (ty & CHUNK_MASK))
    ] = UInt8(LEAVES)


def generate_column(mut state: NoiseState,
                    mut col: ChunkColumn,
                    heights: Pointer[Int32, MutUntrackedOrigin],
                    lattice: Pointer[Float32, MutUntrackedOrigin],
                    seed: Int,
                    mut stats: GenStats) raises -> Int:
    # Generates the whole chunk column (cx, *, cz) held by `col`: 32x32
    # surface columns from y=0 up to each column's surface, spread across
    # the vertical chunks. Voxel bytes are stored only up to the column's
    # local maximum (see stored_chunks); the rest of the 576-tall column
    # reads as air. Returns a bitmask (bit cy set) of the vertical chunks
    # that received at least one solid voxel, and leaves col.gen_mask /
    # col.stored_chunks / col.meshed set for grid placement.
    var wx0 = Int(col.cx) << CHUNK_SHIFT
    var wz0 = Int(col.cz) << CHUNK_SHIFT
    # NOTE: `voxels` is NOT captured here -- the voxel buffer is
    # allocated further below (sized to the column's terrain), and the
    # local must re-read col.voxels AFTER column_alloc_voxels runs.

    # per-column deterministic RNG (biome dither + tree placement)
    var col_state = state
    col_state.rng = column_rng(seed, Int(col.cx), Int(col.cz))

    # ---------- phase A: heights (32 x 32) ----------
    var max_h = 0
    var hi = 0
    for z in range(CHUNK_SIZE):
        var wz = wz0 + z
        for x in range(CHUNK_SIZE):
            var h = get_height_int(state, wx0 + x, wz)
            heights[unsafe_offset=hi] = Int32(h)
            hi += 1
            if h > max_h:
                max_h = h
            stats.columns += 1
            stats.height_sum += h
            if h < stats.height_min:
                stats.height_min = h
            if h > stats.height_max:
                stats.height_max = h
            if h <= 5 + TERRAIN_Y_SHIFT:
                stats.ocean_cols += 1

    # ---------- phase A2: 3x3 min-surface map (HORIZONTAL CRUST SEAL) ----
    # SEE-THROUGH FIX ("blocks with missing faces at large distances"):
    # the mesher files cave faces into a stream that is NOT drawn while
    # the camera is above ground, on the invariant that caves are sealed
    # by an 8-block crust. That seal used to be VERTICAL ONLY (8 blocks
    # under the column's own surface), so wherever a carved cave ran
    # into a steep cliff -- terrain height stepping 9+ blocks between
    # neighboring columns, e.g. across a ravine -- the cave opened
    # sideways through the cliff wall, and the whole cave interior
    # behind the mouth was invisible above ground: see-through holes
    # in mountainsides (worst on distant silhouettes, where they read as
    # "missing faces"). The carve ceiling now also respects the LOWEST
    # of the 9 surrounding block-columns, so a carved cell always has
    # 8+ blocks of solid crust above it in EVERY column of its 3x3
    # neighborhood: caves are sealed vertically AND horizontally, the
    # way the two-stream render design already assumed.
    # The border ring (x/z = -1 or CHUNK_SIZE) comes from the PURE
    # get_height() (a function of seed + world coords only), so the
    # result is deterministic and generation-order independent.
    var min9 = mem_malloc_i32(CHUNK_AREA)
    var bord = mem_malloc_i32((CHUNK_SIZE + 2) * (CHUNK_SIZE + 2))
    var BN = CHUNK_SIZE + 2
    for bz in range(BN):
        var bzh = wz0 + bz - 1
        for bx in range(BN):
            var bxh = wx0 + bx - 1
            var lx = bx - 1
            var lz = bz - 1
            if lx >= 0 and lx < CHUNK_SIZE and lz >= 0 and lz < CHUNK_SIZE:
                bord[unsafe_offset=bz * BN + bx] = heights[
                    unsafe_offset=lz * CHUNK_SIZE + lx
                ]
            else:
                bord[unsafe_offset=bz * BN + bx] = Int32(
                    get_height_int(state, bxh, bzh)
                )
    for z in range(CHUNK_SIZE):
        for x in range(CHUNK_SIZE):
            var m = 0x7FFFFFFF
            for dz in range(-1, 2):
                var row = (z + 1 + dz) * BN + (x + 1)
                for dx in range(-1, 2):
                    var v = Int(bord[unsafe_offset=row + dx])
                    if v < m:
                        m = v
            min9[unsafe_offset=z * CHUNK_SIZE + x] = Int32(m)
    mem_free(bord)

    # column stores everything up to the highest surface + build headroom
    var stored = (max_h + BUILD_HEADROOM + CHUNK_SIZE - 1) >> CHUNK_SHIFT
    if stored < CAVE_STEP + 2:
        stored = CAVE_STEP + 2
    if stored > COL_CHUNKS:
        stored = COL_CHUNKS
    # MEMORY PERF: the voxel buffer is sized to the column's ACTUAL
    # terrain (~4-6 of the 18 possible vertical chunks) instead of the
    # full 576 KiB column -- at 64-chunk render distance the pool holds
    # ~19k columns and the full-size buffers summed to 11 GB of mostly
    # zeroes. Stored before any voxel write below (phases B/C only write
    # lattice scratch / voxels below the stored ceiling).
    if Int(col.stored_chunks) == 0:
        column_alloc_voxels(col, stored)
    # (re-)capture AFTER the allocation above replaced the sentinel
    var voxels = col.voxels
    col.gen_mask = 0
    col.meshed = False
    col.surf_mask = 0
    col.cave_mask = 0
    col.has_caves = False

    # ---------- phase B: cave lattice (9 x 9 x ly_top) ----------
    # Lattice point (lx, ly, lz) sits at local (lx*4, ly*4, lz*4) and is
    # shared by every cell around it. A point is only needed up to the
    # deepest carve-eligible voxel (surface - 9) of the 8-column footprint
    # it can influence, so lattice columns are short in lowlands/valleys
    # and tall under mountains -- but never shorter than any cell read.
    for lz in range(CAVE_LXN):
        var fz0 = max(0, lz * CAVE_STEP - CAVE_STEP)
        var fz1 = min(CHUNK_SIZE - 1, lz * CAVE_STEP + 3)
        for lx in range(CAVE_LXN):
            var fx0 = max(0, lx * CAVE_STEP - CAVE_STEP)
            var fx1 = min(CHUNK_SIZE - 1, lx * CAVE_STEP + 3)
            var smax = 0
            for zz in range(fz0, fz1 + 1):
                var row = zz * CHUNK_SIZE
                for xx in range(fx0, fx1 + 1):
                    var hh = Int(heights[unsafe_offset=row + xx])
                    if hh > smax:
                        smax = hh
            if smax < CAVE_STEP + CAVE_TOP_MARGIN + 1:
                continue    # no carve-eligible voxel can touch this column
            var ly_top = min(
                ((smax - CAVE_TOP_MARGIN - 1) >> 2) + 3, CAVE_LYN
            )
            var lidx = lx + CAVE_LXN * lz
            var lstride = CAVE_LXN * CAVE_LXN
            var nwx = Float64(wx0 + lx * CAVE_STEP) * CAVE_FREQ_XZ
            var nwz = Float64(wz0 + lz * CAVE_STEP) * CAVE_FREQ_XZ
            for ly in range(ly_top):
                lattice[unsafe_offset=lidx + lstride * ly] = Float32(
                    noise3(state, nwx, Float64(ly * CAVE_STEP) * CAVE_FREQ_Y,
                           nwz)
                )

    # ---------- phase C: voxel fill (per column, cells of 4) ----------
    var nonempty_mask = 0
    hi = 0
    for z in range(CHUNK_SIZE):
        var wzrow = z << CHUNK_SHIFT
        for x in range(CHUNK_SIZE):
            var surface = Int(heights[unsafe_offset=hi])
            hi += 1

            # dithered biome band for the top voxel
            var rng = Int(7.0 * rand01(col_state))
            var top_id = band_surface_id((surface - 1) - rng)
            if top_id == SNOW:
                stats.snow_cols += 1

            var lx = x >> 2
            var lz = z >> 2
            var tx = Float64(x & 3) * 0.25
            var tz = Float64(z & 3) * 0.25
            # carve ceiling: 8 blocks under the LOWEST of the 9
            # surrounding columns' surfaces (HORIZONTAL CRUST SEAL --
            # see phase A2; flat terrain: identical to the old own-
            # surface crust, cliffs: no sideways cave mouths)
            var carve_top = Int(min9[
                unsafe_offset=z * CHUNK_SIZE + x
            ]) - CAVE_TOP_MARGIN
            var lcol = lx + CAVE_LXN * lz
            var lstride = CAVE_LXN * CAVE_LXN

            var ycell_end = ((surface - 1) >> 2) + 1
            for yc in range(ycell_end):
                var y0 = yc << 2
                var yend = min(y0 + CAVE_STEP, surface)
                # CAVE_STEP divides CHUNK_SIZE: a cell never crosses a
                # chunk boundary, so one base serves the whole cell
                var cy = y0 >> CHUNK_SHIFT
                var vbase = CHUNK_VOL * cy + x + wzrow \
                    + (CHUNK_AREA * (y0 & CHUNK_MASK))

                if y0 == 0 or y0 >= carve_top:
                    # solid fill, no cave check (floor / crust / above-cave)
                    nonempty_mask |= 1 << cy
                    for y in range(y0, yend):
                        var id = STONE
                        if y == surface - 1:
                            id = top_id
                        voxels[
                            unsafe_offset=vbase + CHUNK_AREA * (y - y0)
                        ] = UInt8(id)
                        stats.solid_voxels += 1
                else:
                    # 8 lattice corners of this cell
                    var c000 = Float64(lattice[unsafe_offset=lcol + lstride * yc])
                    var c100 = Float64(lattice[unsafe_offset=lcol + 1 + lstride * yc])
                    var c010 = Float64(lattice[unsafe_offset=lcol + lstride * (yc + 1)])
                    var c110 = Float64(lattice[unsafe_offset=lcol + 1 + lstride * (yc + 1)])
                    var c001 = Float64(lattice[unsafe_offset=lcol + CAVE_LXN + lstride * yc])
                    var c101 = Float64(lattice[unsafe_offset=lcol + 1 + CAVE_LXN + lstride * yc])
                    var c011 = Float64(lattice[unsafe_offset=lcol + CAVE_LXN + lstride * (yc + 1)])
                    var c111 = Float64(lattice[unsafe_offset=lcol + 1 + CAVE_LXN + lstride * (yc + 1)])
                    var cellmax = max(
                        max(max(c000, c100), max(c010, c110)),
                        max(max(c001, c101), max(c011, c111)),
                    )
                    if cellmax <= CAVE_THRESH:
                        # whole cell solid: no interpolation needed
                        nonempty_mask |= 1 << cy
                        for y in range(y0, yend):
                            var id = STONE
                            if y == surface - 1:
                                id = top_id
                            voxels[
                                unsafe_offset=vbase + CHUNK_AREA * (y - y0)
                            ] = UInt8(id)
                            stats.solid_voxels += 1
                    else:
                        # xz-bilinear corner pairs, then one lerp in y
                        var a0 = c000 + tx * (c100 - c000)
                        var b0 = c001 + tx * (c101 - c001)
                        var v0 = a0 + tz * (b0 - a0)          # at yc
                        var a1 = c010 + tx * (c110 - c010)
                        var b1 = c011 + tx * (c111 - c011)
                        var v1 = a1 + tz * (b1 - a1)          # at yc+1
                        var any_solid = False
                        for y in range(y0, yend):
                            var ty = Float64(y & 3) * 0.25
                            var id = STONE
                            if y == surface - 1:
                                id = top_id
                            elif y > CAVE_FLOOR and y < carve_top:
                                var v = v0 + ty * (v1 - v0)
                                if v > CAVE_THRESH:
                                    id = 0
                                    stats.carved_voxels += 1
                            if id != 0:
                                stats.solid_voxels += 1
                                any_solid = True
                            voxels[
                                unsafe_offset=vbase + CHUNK_AREA * (y - y0)
                            ] = UInt8(id)
                        if any_solid:
                            nonempty_mask |= 1 << cy

            # tree on the grass surface voxel
            if top_id == GRASS:
                if rand01(col_state) < TREE_PROBABILITY:
                    if surface - 1 + TREE_HEIGHT < stored * CHUNK_SIZE:
                        place_tree(col_state, voxels, x, surface - 1, z)
                        var cy0 = (surface - 1) >> CHUNK_SHIFT
                        var cy1 = (surface + TREE_HEIGHT) >> CHUNK_SHIFT
                        for c in range(cy0, cy1 + 1):
                            nonempty_mask |= 1 << c

    col.gen_mask = nonempty_mask
    mem_free(min9)
    return nonempty_mask
