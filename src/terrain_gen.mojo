# terrain_gen.mojo -- extreme-scale world generation.
#
# This is a ground-up redesign of the translated terrain_gen.py (the
# original 1:1 port is preserved in git history). The world was stretched
# from 960 x 96 x 960 to 1536 x 384 x 1536 blocks; the generator was
# redesigned around three ideas:
#
#  1. DRAMATIC RELIEF. The height function layers domain-warped
#     continental noise, a mountain-mass mask, two ridged octaves
#     (1 - |noise|, sharpened) and a river/valley carve, all gated by a
#     radial island falloff. Result (seed 16): ~26% ocean, mean height
#     ~46, ~9% of the world above y=120, ~4% above the 180 snow line,
#     ridgelines up to ~372 -- roughly 4x the vertical relief of the
#     original within a 2.6x wider, 4x taller volume.
#
#  2. COLUMN-MAJOR GENERATION. Terrain is generated one chunk COLUMN
#     (32 x 32 x 384) at a time: the height pass and the cave-noise
#     lattice are computed once and shared by all 12 vertical chunks,
#     instead of once per chunk.
#
#  3. LATTICE CAVES. The original evaluated one noise3 per underground
#     voxel (~1 call/voxel). Caves here are one squashed 3D opensimplex
#     field sampled on a step-4 lattice and trilinearly interpolated per
#     voxel: ~1/100 of the noise3 calls, visually indistinguishable
#     caverns, with a per-cell early-out when all 8 lattice corners are
#     below the carve threshold (solid fill, no interpolation at all).
#     CAVE_STEP (4) divides CHUNK_SIZE (32), so a lattice cell never
#     straddles a chunk boundary.
#
# The RNG stream (surface dither + tree placement) is consumed in
# column-major (z, x) order: deterministic run-to-run, but not identical
# to the original Python game (whose terrain this build replaces anyway).

from std.math import sqrt, pow

from noise import NoiseState, noise2, noise3, rand01
from settings import (
    CENTER_XZ, CHUNK_SIZE, CHUNK_AREA, CHUNK_VOL,
    CHUNK_SHIFT, CHUNK_MASK, WORLD_H, WORLD_W, WORLD_AREA,
    SNOW, GRASS, DIRT, STONE, SAND, LEAVES, WOOD,
    SNOW_LVL, STONE_LVL, DIRT_LVL, GRASS_LVL,
    TREE_PROBABILITY, TREE_HEIGHT, TREE_H_HEIGHT, TREE_H_WIDTH,
)

# ---- terrain shape (tuned against a Python opensimplex prototype) ----
comptime WARP_FREQ: Float64 = 0.004     # domain-warp frequency
comptime WARP_AMP: Float64 = 60.0       # domain-warp strength (blocks)
comptime ISLAND_FACTOR: Float64 = 0.00155  # radial falloff: coast ~660 from center
comptime ISLAND_FLOOR: Float64 = 0.0006
comptime ISLAND_POWER: Float64 = 22.0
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
comptime MAX_TERRAIN_H: Float64 = 372.0  # world is 384 tall; tree headroom
comptime OCEAN_FLOOR: Float64 = 3.0

# ---- cave system ----
comptime CAVE_STEP = 4                            # lattice step (blocks)
comptime CAVE_LXN = CHUNK_SIZE // CAVE_STEP + 1    # 9 points per x/z axis
comptime CAVE_LYN = (WORLD_H * CHUNK_SIZE) // CAVE_STEP + 2  # 98 levels
comptime CAVE_LATTICE_VOL = CAVE_LXN * CAVE_LXN * CAVE_LYN
comptime CAVE_FREQ_XZ: Float64 = 0.05            # squashed y -> wide caverns
comptime CAVE_FREQ_Y: Float64 = 0.085
comptime CAVE_THRESH: Float64 = 0.22              # carve when field > thresh
comptime CAVE_TOP_MARGIN = 8                      # solid crust under surface
comptime CAVE_FLOOR = 4                           # solid floor above y=0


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


def get_height(state: NoiseState, x: Int, z: Int) -> Float64:
    var fx = Float64(x)
    var fz = Float64(z)

    # ---- domain warp: organic coastlines and ridge wander ----
    var qx = noise2(state, fx * WARP_FREQ + 137.0, fz * WARP_FREQ - 91.0)
    var qz = noise2(state, fx * WARP_FREQ - 559.0, fz * WARP_FREQ + 241.0)
    var wx = fx + WARP_AMP * qx
    var wz = fz + WARP_AMP * qz

    # ---- radial island mask (continent with an ocean rim) ----
    var dx = fx - Float64(CENTER_XZ)
    var dz = fz - Float64(CENTER_XZ)
    var d = sqrt(dx * dx + dz * dz)
    var island = 1.0 / (pow(ISLAND_FACTOR * d, ISLAND_POWER) + ISLAND_FLOOR)
    island = min(island, 1.0)

    # ---- continental base + rolling hills + fine detail ----
    var base = BASE_H + BASE_AMP * noise2(state, wx * 0.0017, wz * 0.0017)
    var hills = HILLS_AMP * noise2(state, wx * 0.013, wz * 0.013)
    hills += DETAIL_AMP * noise2(state, fx * 0.045, fz * 0.045)

    # ---- mountain-mass mask (smoothstep, ~1/3 of the island) ----
    var mm = noise2(state, wx * 0.0011 + 411.0, wz * 0.0011 - 317.0)
    var t = (mm - MASK_LOW) / (MASK_HIGH - MASK_LOW)
    t = min(1.0, max(0.0, t))
    var m = t * t * (3.0 - 2.0 * t)

    # ---- ridged octaves: sharp alpine ridgelines ----
    var r1 = 1.0 - abs(noise2(state, wx * RIDGE1_FREQ, wz * RIDGE1_FREQ))
    var r2 = 1.0 - abs(noise2(state, wx * RIDGE2_FREQ, wz * RIDGE2_FREQ))
    var ridge = pow(r1, RIDGE1_SHARP) * RIDGE1_AMP
    ridge += pow(r2, RIDGE2_SHARP) * RIDGE2_AMP

    # ---- river / ravine network ----
    var rv = abs(noise2(state, wx * RIVER_FREQ + 811.0, wz * RIVER_FREQ + 811.0))
    var valley = max(0.0, RIVER_WINDOW - rv) / RIVER_WINDOW
    var carve = pow(valley, 1.6) * min(base + ridge * m, 150.0) * RIVER_DEPTH

    var h = base + hills + MASSIF_BASE * m + ridge * m - carve
    h = h * island + OCEAN_FLOOR * (1.0 - island)
    h = max(h, OCEAN_FLOOR)
    return min(h, MAX_TERRAIN_H)


def get_height_int(state: NoiseState, x: Int, z: Int) -> Int:
    # Python's int() truncates toward zero (heights are always >= 3 here)
    return Int(get_height(state, x, z))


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
               world_voxels: Pointer[UInt8, MutUntrackedOrigin],
               col_base0: Int, vstride: Int,
               x: Int, y: Int, z: Int):
    # one tree rooted at local (x, y, z) -- the grass voxel -- of the
    # chunk column. Same canopy shape as the original place_tree, but
    # writes go through world coordinates so the trunk/leaves correctly
    # span the vertical chunk boundaries (the original could only write
    # within one chunk and skipped trees near a chunk's top).
    if x - TREE_H_WIDTH < 0 or x + TREE_H_WIDTH >= CHUNK_SIZE:
        return
    if z - TREE_H_WIDTH < 0 or z + TREE_H_WIDTH >= CHUNK_SIZE:
        return
    if y + TREE_HEIGHT + 1 >= WORLD_H * CHUNK_SIZE:
        return

    # dirt under the trunk
    world_voxels[
        unsafe_offset=col_base0 + vstride * (y >> CHUNK_SHIFT)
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
                    world_voxels[
                        unsafe_offset=col_base0 + vstride * (ly >> CHUNK_SHIFT)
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
        world_voxels[
            unsafe_offset=col_base0 + vstride * (ly >> CHUNK_SHIFT)
            + x + (z << CHUNK_SHIFT) + (CHUNK_AREA * (ly & CHUNK_MASK))
        ] = UInt8(WOOD)

    # canopy top
    var ty = y + TREE_HEIGHT - 2
    world_voxels[
        unsafe_offset=col_base0 + vstride * (ty >> CHUNK_SHIFT)
        + x + (z << CHUNK_SHIFT) + (CHUNK_AREA * (ty & CHUNK_MASK))
    ] = UInt8(LEAVES)


def generate_column(mut state: NoiseState,
                    world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                    heights: Pointer[Int32, MutUntrackedOrigin],
                    lattice: Pointer[Float32, MutUntrackedOrigin],
                    cx: Int, cz: Int,
                    mut stats: GenStats) -> Int:
    # Generates the full chunk column (cx, *, cz): 32 x 32 surface columns
    # from y=0 up to each column's surface, spread across the WORLD_H
    # chunks of the column. Returns a bitmask (bit cy set) of the
    # vertical chunks that received at least one solid voxel.
    var wx0 = cx << CHUNK_SHIFT
    var wz0 = cz << CHUNK_SHIFT
    var col_base0 = (cx + WORLD_W * cz) * CHUNK_VOL
    var vstride = WORLD_AREA * CHUNK_VOL     # chunk base delta per cy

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
            if h <= 5:
                stats.ocean_cols += 1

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
            var rng = Int(7.0 * rand01(state))
            var top_id = band_surface_id((surface - 1) - rng)
            if top_id == SNOW:
                stats.snow_cols += 1

            var lx = x >> 2
            var lz = z >> 2
            var tx = Float64(x & 3) * 0.25
            var tz = Float64(z & 3) * 0.25
            var carve_top = surface - CAVE_TOP_MARGIN
            var lcol = lx + CAVE_LXN * lz
            var lstride = CAVE_LXN * CAVE_LXN

            var ycell_end = ((surface - 1) >> 2) + 1
            for yc in range(ycell_end):
                var y0 = yc << 2
                var yend = min(y0 + CAVE_STEP, surface)
                # CAVE_STEP divides CHUNK_SIZE: a cell never crosses a
                # chunk boundary, so one base serves the whole cell
                var cy = y0 >> CHUNK_SHIFT
                var wbase = col_base0 + vstride * cy
                var vbase = wbase + x + wzrow + (CHUNK_AREA * (y0 & CHUNK_MASK))

                if y0 == 0 or y0 >= carve_top:
                    # solid fill, no cave check (floor / crust / above-cave)
                    nonempty_mask |= 1 << cy
                    for y in range(y0, yend):
                        var id = STONE
                        if y == surface - 1:
                            id = top_id
                        world_voxels[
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
                            world_voxels[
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
                            world_voxels[
                                unsafe_offset=vbase + CHUNK_AREA * (y - y0)
                            ] = UInt8(id)
                        if any_solid:
                            nonempty_mask |= 1 << cy

            # tree on the grass surface voxel
            if top_id == GRASS:
                if rand01(state) < TREE_PROBABILITY:
                    place_tree(state, world_voxels, col_base0, vstride,
                               x, surface - 1, z)
                    var cy0 = (surface - 1) >> CHUNK_SHIFT
                    var cy1 = (surface + TREE_HEIGHT) >> CHUNK_SHIFT
                    for c in range(cy0, cy1 + 1):
                        nonempty_mask |= 1 << c

    return nonempty_mask
