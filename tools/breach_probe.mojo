# tools/breach_probe.mojo -- offline terrain analysis (dev tool; run:
#   mojo run tools/breach_probe.mojo [seed])
#
# CORNER/BREACH ANALYSIS for the "missing faces at large distances" report:
# scans generated terrain for CAVE BREACHES through cliff faces -- carved
# air cells whose horizontal neighbor column is low enough that the cell
# opens to the sky through the cliff. Every such breach is a cave mouth
# whose interior faces are filed into the cave mesh stream (invisible
# while the camera is above ground), i.e. a see-through hole in the
# mountainside.

from noise import NoiseState
from terrain_gen import (
    GenStats, generate_column, find_spawn, CAVE_LATTICE_VOL,
    CAVE_TOP_MARGIN,
)
from worldgrid import ChunkColumn, column_alloc
from mem import mem_malloc_i32, mem_malloc_f32, mem_malloc_u8, mem_free
from std.sys import size_of
from settings import (
    CHUNK_SIZE, CHUNK_AREA, CHUNK_VOL, CHUNK_SHIFT, CHUNK_MASK,
)
from std.math import sqrt

comptime W = 26    # probe region: W x W columns


def probe_vox(cols: Pointer[ChunkColumn, MutUntrackedOrigin],
              cx: Int, cz: Int, x: Int, y: Int, z: Int) -> Int:
    if cx < 0 or cx >= W or cz < 0 or cz >= W:
        return -1    # outside the probe region
    var col = cols[unsafe_offset=cx * W + cz]
    var cy = y >> CHUNK_SHIFT
    if cy >= Int(col.stored_chunks):
        return 0
    return Int(col.voxels[
        unsafe_offset=cy * CHUNK_VOL + x + CHUNK_SIZE * z
        + CHUNK_AREA * (y & CHUNK_MASK)
    ])


def main() raises:
    var seed = 16          # <- edit me (31337 was the breach-heavy seed)
    var state = NoiseState(seed)
    var heights_arr = mem_malloc_i32(CHUNK_AREA)
    var lattice = mem_malloc_f32(CAVE_LATTICE_VOL)
    var stats = GenStats()

    var cols = mem_malloc_u8(
        size_of[ChunkColumn]() * W * W
    ).unsafe_bitcast[ChunkColumn]()
    for cx in range(W):
        for cz in range(W):
            var col = column_alloc(cx, cz)
            var fresh_lattice = mem_malloc_f32(CAVE_LATTICE_VOL)
            _ = generate_column(state, col, col.heights, fresh_lattice,
                               seed, stats)
            mem_free(fresh_lattice)
            cols[unsafe_offset=cx * W + cz] = col

    var n_breach_cells = 0
    for cx in range(W):
        for cz in range(W):
            var col = cols[unsafe_offset=cx * W + cz]
            for z in range(CHUNK_SIZE):
                for x in range(CHUNK_SIZE):
                    var surf = Int(col.heights[
                        unsafe_offset=z * CHUNK_SIZE + x
                    ])
                    var carve_top = surf - CAVE_TOP_MARGIN
                    var wy_max = min(surf, Int(col.stored_chunks) * 32)
                    for y in range(1, min(carve_top, wy_max)):
                        if probe_vox(cols, cx, cz, x, y, z) != 0:
                            continue    # solid: not part of a cave
                        # carved air cell inside the cave band -- check the
                        # 4 horizontal neighbors for open sky through a
                        # LOWER neighbor column surface (cliff breach)
                        var open_side = False
                        for d in range(4):
                            var nx = x
                            var nz = z
                            if d == 0:
                                nx += 1
                            elif d == 1:
                                nx -= 1
                            elif d == 2:
                                nz += 1
                            else:
                                nz -= 1
                            var ncx = cx
                            var ncz = cz
                            var lx = nx
                            var lz = nz
                            if nx < 0 or nx >= CHUNK_SIZE:
                                ncx += 1 if nx >= CHUNK_SIZE else -1
                                lx = (nx + CHUNK_SIZE) & CHUNK_MASK
                            if nz < 0 or nz >= CHUNK_SIZE:
                                ncz += 1 if nz >= CHUNK_SIZE else -1
                                lz = (nz + CHUNK_SIZE) & CHUNK_MASK
                            if probe_vox(cols, ncx, ncz, lx, y, lz) == 0:
                                var ncol = cols[
                                    unsafe_offset=ncx * W + ncz
                                ]
                                var nsurf = Int(ncol.heights[
                                    unsafe_offset=lz * CHUNK_SIZE + lx
                                ])
                                if y >= nsurf:
                                    open_side = True
                                    break
                        if open_side:
                            n_breach_cells += 1

    print("seed ", seed, ": ", W * W, " columns (", W * 32, "x",
          W * 32, " blocks) scanned", sep="")
    print("cave-breach cells (see-through cliff mouths): ", n_breach_cells,
          sep="")
    print("stats: carved=", stats.carved_voxels, " solid=",
          stats.solid_voxels, " h_min=", stats.height_min,
          " h_max=", stats.height_max, sep="")

    # report the breach cell closest to the spawn point (find_spawn)
    var (sx, sz) = find_spawn(state)
    var best_d2 = 1 << 60
    var best = (-1, -1, -1)
    for cx in range(W):
        for cz in range(W):
            var col = cols[unsafe_offset=cx * W + cz]
            for z in range(CHUNK_SIZE):
                for x in range(CHUNK_SIZE):
                    var surf = Int(col.heights[
                        unsafe_offset=z * CHUNK_SIZE + x
                    ])
                    var carve_top = surf - CAVE_TOP_MARGIN
                    var wy_max = min(surf, Int(col.stored_chunks) * 32)
                    for y in range(1, min(carve_top, wy_max)):
                        if probe_vox(cols, cx, cz, x, y, z) != 0:
                            continue
                        var open_side = False
                        for d in range(4):
                            var nx = x
                            var nz = z
                            if d == 0:
                                nx += 1
                            elif d == 1:
                                nx -= 1
                            elif d == 2:
                                nz += 1
                            else:
                                nz -= 1
                            var ncx = cx
                            var ncz = cz
                            var lx = nx
                            var lz = nz
                            if nx < 0 or nx >= CHUNK_SIZE:
                                ncx += 1 if nx >= CHUNK_SIZE else -1
                                lx = (nx + CHUNK_SIZE) & CHUNK_MASK
                            if nz < 0 or nz >= CHUNK_SIZE:
                                ncz += 1 if nz >= CHUNK_SIZE else -1
                                lz = (nz + CHUNK_SIZE) & CHUNK_MASK
                            if probe_vox(cols, ncx, ncz, lx, y, lz) == 0:
                                var ncol = cols[
                                    unsafe_offset=ncx * W + ncz
                                ]
                                var nsurf = Int(ncol.heights[
                                    unsafe_offset=lz * CHUNK_SIZE + lx
                                ])
                                if y >= nsurf:
                                    open_side = True
                                    break
                        if open_side:
                            var wx = cx * 32 + x
                            var wz = cz * 32 + z
                            var ddx = wx - Int(sx)
                            var ddz = wz - Int(sz)
                            var d2 = ddx * ddx + ddz * ddz
                            if d2 < best_d2:
                                best_d2 = d2
                                best = (wx, y, wz)
    print("spawn=(", Int(sx), ", ", Int(sz), ")  nearest breach (x,y,z)=",
          best[0], ", ", best[1], ", ", best[2], ")  dist=", sqrt(
              Float64(best_d2)
          ), sep="")
