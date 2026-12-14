# headless.mojo -- the VKE_BENCH / VKE_STREAM_TEST harness + the
# deterministic CI test hooks, extracted from main.mojo.
#
# REFACTOR: ~250 lines of headless benchmark and integration-test code
# used to live inline in main.mojo, so the app entry point interleaved
# test scaffolding with game bootstrap. Everything here runs WITHOUT a
# window, a Vulkan device or GPU uploads:
#
#   VKE_STREAM_TEST=1  integration test: exercises generation, grid
#                      lookups, regeneration determinism, the
#                      load/unload walk, and ray-cast voxel edits
#                      (prints PASS/FAIL per check, exits nonzero on
#                      failure)
#   VKE_BENCH=1        world-build benchmark over a finite region of
#                      the infinite world (VKE_BENCH_R=<radius>)
#
# TestHooks (VKE_AUTO_ESC / VKE_AUTO_CLICK / VKE_AUTO_LOOK) are the
# deterministic UI hooks consumed by the windowed main loop to drive
# CI screenshots; they are parsed once here and queried per frame so
# the game loop stays free of test-env parsing.

from std.math import floor, ceil

from settings import (
    SEED_DEFAULT, CHUNK_SIZE, CHUNK_AREA, CHUNK_VOL, CHUNK_SHIFT, CHUNK_MASK,
    WORLD_H, WORLD_BY, DIRT,
)
from noise import NoiseState
from terrain_gen import find_spawn, get_height_int
from camera import Camera
from glm import vec3
from player import Player, column_surface
from world import World
from worldgrid import grid_get, grid_remove, grid_voxel_id
from voxel_handler import break_time_for
from vk import (
    vke_env_int, vke_env_int2, vke_env_flag, vke_time_ns, vke_seed_random,
    VKE_EVT_RCLICK,
)


def resolve_seed() raises -> Int:
    # world seed: VKE_SEED=<int> override (reproduce a known world);
    # otherwise a fresh RANDOM seed every launch, so every game instance
    # explores a different world. The seed is printed at startup (and in
    # VKE_BENCH) so any world can be revisited with VKE_SEED=<seed>.
    try:
        var s = vke_env_int("VKE_SEED")
        if s != 0:
            return s
    except:
        pass
    try:
        var r = vke_seed_random()
        if r != 0:
            return r
    except:
        pass
    return SEED_DEFAULT


# --------------------------------------------------------------------
# VKE_BENCH: headless world-build benchmark
# --------------------------------------------------------------------

def run_world_bench() raises:
    # no window, no Vulkan device, no GPU uploads. Generates + meshes a
    # finite region of the infinite world around the origin and prints
    # the same statistics as the old fixed-world bench (generation /
    # meshing cost, height / habitat distribution, vertex counts,
    # draw-call upper bounds).
    var radius = 32
    var r = vke_env_int("VKE_BENCH_R")
    if r > 0:
        radius = r
    var side = 2 * radius + 1
    print("== VKE_BENCH: headless infinite-world region build (no GPU) ==")
    print(
        "region: ", side, "x ", WORLD_H, " x ", side, " chunk columns = ",
        side * side, " columns = ",
        side * CHUNK_SIZE, " x ", WORLD_BY, " x ", side * CHUNK_SIZE,
        " blocks",
        sep="",
    )

    var seed = resolve_seed()
    print("seed: ", seed, " (override with VKE_SEED)", sep="")

    var state = NoiseState(seed)
    var sp = find_spawn(state)
    print(
        "find_spawn probe: get_height(8,8)=",
        get_height_int(state, 8, 8),
        " spawn=(", sp[0], ", ", sp[1], ")",
        sep="",
    )
    var world = World()
    world.seed = seed
    world.bench_build(state, radius)
    print("terrain: ", world.gen_ms, " ms", sep="")

    print(
        "meshing: ", world.mesh_ms, " ms (", world.meshed_chunks,
        " non-empty chunks, ", world.total_vertices, " vertices = ",
        world.surface_vertices, " surface + ", world.cave_vertices,
        " cave, ~", world.total_vertices * 4 // (1024 * 1024),
        " MiB vertex data)",
        sep="",
    )

    var s2 = world.gen_stats
    var mean_h = 0.0
    if s2.columns > 0:
        mean_h = Float64(s2.height_sum) / Float64(s2.columns)
    print(
        "heights: min=", s2.height_min, " max=", s2.height_max,
        " mean=", mean_h, sep="",
    )
    if s2.columns > 0:
        print(
            "ocean columns: ", 100 * s2.ocean_cols // s2.columns,
            "%  snow columns: ", 100 * s2.snow_cols // s2.columns, "%",
            sep="",
        )
    print(
        "solid voxels: ", s2.solid_voxels, "  carved (cave) voxels: ",
        s2.carved_voxels, sep="",
    )
    print(
        "above-ground draw load: surface vertices only (cave vertices are",
        " skipped while the camera is above the terrain crust)",
    )

    # draw-call upper bound: non-empty chunks within a few render-distance
    # settings of the region center (a real frame additionally frustum-
    # culles to roughly a third of these, and the fog-wall cull drops
    # everything past the fog end)
    var rds = [4, 8, 16, 24, 32, 48]
    for rdi in rds:
        var rblocks = Float64(rdi * CHUNK_SIZE)
        var r2 = rblocks * rblocks
        var n = 0
        var verts_above_ground = 0
        for i in range(world.grid.col_count):
            var col = world.grid.cols[unsafe_offset=i]
            for cy in range(WORLD_H):
                var rec = col.recs[unsafe_offset=cy]
                if rec.is_empty:
                    continue
                var dx = Float64(rec.center[0])
                var dy = Float64(rec.center[1]) - Float64(WORLD_BY) * 0.5
                var dz = Float64(rec.center[2])
                if dx * dx + dy * dy + dz * dz <= r2:
                    n += 1
                    if rec.surf_count > 0:
                        verts_above_ground += rec.surf_count
        print(
            "chunks within ", rdi, " chunks (", rdi * CHUNK_SIZE,
            " blocks) of center: ", n,
            "  above-ground vertices (before frustum): ",
            verts_above_ground, sep="",
        )
    print("== bench done ==")


# --------------------------------------------------------------------
# VKE_STREAM_TEST: headless streaming integration test
# --------------------------------------------------------------------

def _report(ok: Bool, what: String) -> Int:
    # prints PASS/FAIL; returns 1 for the caller to add to its failures
    if ok:
        print("PASS: ", what, sep="")
        return 0
    print("FAIL: ", what, sep="")
    return 1


def run_stream_test() raises:
    # no window, no GPU: mesh uploads are skipped. Exercises generation,
    # grid lookups, regeneration determinism, the load/unload walk, and
    # ray-cast voxel edits; prints PASS/FAIL per check and exits nonzero
    # on failure.
    print("== VKE_STREAM_TEST: headless streaming integration ==")
    var failures = 0

    var seed = SEED_DEFAULT
    var state = NoiseState(seed)
    var world = World()
    world.seed = seed
    world.gen_state = state
    world.mesh_upload = False
    var rd_test = 8
    world.set_render_dist(rd_test)

    var cam = Camera(vec3(100.5, 120.0, 100.5), 0.0, 0.0)
    cam.update()

    # ---- 1. preload + voxel lookups
    world.preload_area(3, 3)
    failures += _report(grid_get(world.grid, 3, 3) >= 0, "spawn column loaded")
    var surf = column_surface(world.grid, 100, 100)
    failures += _report(surf > 0, "column (100,100) has solid terrain")
    if surf > 0:
        failures += _report(
            grid_voxel_id(world.grid, 100, surf - 1, 100) != 0,
            "voxel below the surface is solid",
        )
        failures += _report(
            grid_voxel_id(world.grid, 100, surf + 2, 100) == 0,
            "voxel above the surface is air",
        )
    var h = get_height_int(state, 100, 100)
    failures += _report(
        grid_voxel_id(world.grid, 100, h - 1, 100) != 0,
        "heightmap agrees with get_height()",
    )

    # ---- 2. regeneration determinism (per-column RNG)
    var hash0 = 0
    var col0 = world.grid.cols[unsafe_offset=grid_get(world.grid, 2, 2)]
    for i in range(Int(col0.stored_chunks) * CHUNK_VOL):
        hash0 += Int(col0.voxels[unsafe_offset=i])
    _ = grid_remove(world.grid, 2, 2)
    failures += _report(grid_get(world.grid, 2, 2) < 0, "column unloaded")
    world.generate_column_at(2, 2)
    var hash1 = 0
    var col1 = world.grid.cols[unsafe_offset=grid_get(world.grid, 2, 2)]
    for i in range(Int(col1.stored_chunks) * CHUNK_VOL):
        hash1 += Int(col1.voxels[unsafe_offset=i])
    failures += _report(hash0 == hash1, "regenerated column is byte-identical")

    # ---- 3. streaming walk: 1560 blocks east, 260 update() frames
    var f = 0
    while f < 260:
        cam.position = vec3(
            100.5 + Float32(f) * 6.0, 120.0, 100.5
        )
        cam.update()
        world.update(cam)
        f += 1
    var used = 0
    var meshed = 0
    for i in range(world.grid.col_count):
        var col = world.grid.cols[unsafe_offset=i]
        if col.used:
            used += 1
            if col.meshed:
                meshed += 1
    print(
        "walk: ", world.stream_frames, " frames, ", world.stream_cols_gen,
        " columns generated, ", world.stream_chunks_meshed, " meshed, ",
        world.stream_cols_freed, " freed; live columns: ", used,
        " (meshed ", meshed, ")",
        sep="",
    )
    failures += _report(
        used <= 900, "unload keeps the live column count bounded"
    )
    # bound: load radius is rd + MESH_MARGIN(3) + LOAD_MARGIN(2) rings
    # and unloading keeps one more hysteresis ring, so at rd=8 the live
    # square is about (2*(8+3+2+1)+1)^2 = 29^2 = 841 columns
    var pcx = Int(Float64(100.5 + 259.0 * 6.0)) >> 5
    failures += _report(
        grid_get(world.grid, pcx, 3) >= 0, "walk destination loaded"
    )
    var dcol_slot = grid_get(world.grid, pcx, 3)
    var dcol = world.grid.cols[unsafe_offset=dcol_slot]
    failures += _report(dcol.meshed, "walk destination meshed")

    # ---- 4. ray cast + voxel edits (Minecraft-style place / remove) ----
    var esurf = column_surface(world.grid, pcx * 32 + 16, 3 * 32 + 16)
    failures += _report(esurf > 0, "walk destination has solid terrain")
    cam.position = vec3(
        Float32(pcx * 32 + 16) + 0.5, Float32(esurf + 3),
        Float32(3 * 32 + 16) + 0.5,
    )
    cam.pitch = -1.5533430342749532    # look straight down
    cam.update()
    world.update(cam)
    failures += _report(
        world.voxel_handler.voxel_id != 0, "ray cast hits the ground"
    )
    var tx = Int(world.voxel_handler.voxel_world_pos[0])
    var ty = Int(world.voxel_handler.voxel_world_pos[1])
    var tz = Int(world.voxel_handler.voxel_world_pos[2])
    var before = grid_voxel_id(world.grid, tx, ty, tz)
    # a player standing far away (never overlaps the edit cells)
    var far = vec3(
        Float32(tx) + 40.5, Float32(esurf + 10), Float32(tz) + 40.5,
    )

    # RMB press places the selected block against the hit face
    world.select_block(DIRT)
    var ax = tx + Int(world.voxel_handler.voxel_normal[0])
    var ay = ty + Int(world.voxel_handler.voxel_normal[1])
    var az = tz + Int(world.voxel_handler.voxel_normal[2])
    var placed = world.place_voxel(ax, ay, az, DIRT, far)
    failures += _report(
        placed and grid_voxel_id(world.grid, ax, ay, az) == DIRT,
        "voxel placed against the hit face normal",
    )

    # placing INTO the player's own body is refused (Minecraft rule)
    _ = world.remove_voxel(ax, ay, az)     # clear the cell again
    var in_body = vec3(
        Float32(ax) + 0.5, Float32(ay), Float32(az) + 0.5,
    )
    failures += _report(
        not world.place_voxel(ax, ay, az, DIRT, in_body)
        and grid_voxel_id(world.grid, ax, ay, az) == 0,
        "placement overlapping the player is refused",
    )
    # the same cell places fine once the player is out of the way
    failures += _report(
        world.place_voxel(ax, ay, az, DIRT, far),
        "placement succeeds with the player clear",
    )
    _ = world.remove_voxel(ax, ay, az)

    # ---- 5. Minecraft-style hold-to-dig (per-block break time) ----
    # aim at the surface block again and HOLD LMB for half the break time
    world.update(cam)
    var dig_id = grid_voxel_id(world.grid, tx, ty, tz)
    var break_t = break_time_for(dig_id)
    var frame_ms = 16.6
    var half = Int(ceil(break_t * 500.0 / frame_ms))   # ~t/2 in frames
    for _ in range(half):
        world.update(cam)
        world.update_interaction(0, True, False, frame_ms, far)
    failures += _report(
        grid_voxel_id(world.grid, tx, ty, tz) != 0,
        "block intact at half the break time",
    )
    failures += _report(
        world.voxel_handler.break_progress > 0.0
        and world.voxel_handler.break_progress < 1.0,
        "dig progress accumulates while LMB is held",
    )
    # releasing the button resets the progress (Minecraft rule)
    world.update(cam)
    world.update_interaction(0, False, False, frame_ms, far)
    failures += _report(
        world.voxel_handler.break_progress == 0.0,
        "releasing LMB resets the dig progress",
    )
    # hold to completion -> the block pops
    var full = Int(ceil(break_t * 1000.0 / frame_ms)) + 3
    for _ in range(full):
        world.update(cam)
        world.update_interaction(0, True, False, frame_ms, far)
    failures += _report(
        grid_voxel_id(world.grid, tx, ty, tz) == 0 and before != 0,
        "block broken after the full break time of LMB hold",
    )

    # ---- 6. bedrock: the bottom layer never breaks ----
    failures += _report(
        not world.remove_voxel(tx, 0, tz)
        and grid_voxel_id(world.grid, tx, 0, tz) != 0,
        "bedrock floor (y=0) is unbreakable",
    )

    # ---- 7. hold-RMB auto-place repeat (Minecraft's 4 blocks/s) ----
    # aim at the freshly dug pit: press places one block, holding repeats
    # every 250 ms. 20 frames x 16.6 ms = 332 ms -> exactly 2 blocks.
    world.update(cam)
    for f in range(20):
        world.update(cam)
        var bits = 0
        if f == 0:
            bits = VKE_EVT_RCLICK    # the press; then just held
        world.update_interaction(bits, False, True, frame_ms, far)
    var tower = 0
    var yy = ty
    while grid_voxel_id(world.grid, tx, yy, tz) != 0:
        tower += 1
        yy += 1
    print(
        "hold-RMB tower: ", tower, " blocks above y=", ty, " (id at ty+1 = ",
        grid_voxel_id(world.grid, tx, ty + 1, tz), ")", sep="",
    )
    failures += _report(
        tower == 2,
        "hold-RMB places on press + one auto-repeat (2 blocks)",
    )

    # ---- 8. targeting regression: NEGATIVE eye coordinates ----
    # The old ray cast started from Int(x1), which truncates toward zero:
    # at any negative fractional eye coordinate the whole traversal was
    # shifted one cell toward +x/+z, so the cross-hair target (marker,
    # dig, place) was consistently off by one block per negative axis.
    # Stand at a negative fractional position, look straight down, and
    # demand the block DIRECTLY under the eye.
    var ntx = -16 * 32 + 3
    var ntz = -16 * 32 - 5
    # the far-ray regression block goes 8 cells diagonally away -- wait
    # for BOTH columns to stream in before reading the surface height
    var ex = ntx + 8
    var ez = ntz + 8
    cam.position = vec3(
        Float32(ntx) + 0.5, 200.0, Float32(ntz) + 0.5,
    )
    cam.pitch = 0.0
    cam.update()
    var neg_loaded = False
    for _ in range(400):    # let the streamer load the new area
        world.update(cam)
        if grid_get(world.grid, ntx >> 5, ntz >> 5) >= 0 \
            and grid_get(world.grid, ex >> 5, ez >> 5) >= 0:
            neg_loaded = True
            break
    failures += _report(neg_loaded, "negative-coordinate area streamed in")
    if neg_loaded:
        var nsurf = column_surface(world.grid, ntx, ntz)
        cam.position = vec3(
            Float32(ntx) + 0.5, Float32(nsurf + 3), Float32(ntz) + 0.5,
        )
        cam.pitch = -1.5533430342749532    # look straight down
        cam.update()
        world.update(cam)
        failures += _report(
            world.voxel_handler.voxel_id != 0
            and Int(world.voxel_handler.voxel_world_pos[0]) == ntx
            and Int(world.voxel_handler.voxel_world_pos[2]) == ntz
            and Int(world.voxel_handler.voxel_world_pos[1]) == nsurf - 1,
            "negative-coordinate target is the block under the cross-hair",
        )

        # ---- 9. targeting regression: block near the ray's end ----
        # The old loop guard `not (all next crossings > 1)` skipped any
        # cell that was ENTERED inside the ray but whose exit crossing
        # already lay past MAX_RAY_DIST. Aim at a block whose entry is
        # at ~5.8 of the 6-block reach (exit at 6.8): it must be hit.
        # (ey sits 4 above the TARGET column's own surface so the cell
        # is guaranteed empty)
        var ey = column_surface(world.grid, ex, ez) + 4
        var far2 = vec3(
            Float32(ex) + 40.5, Float32(ey + 10), Float32(ez) + 40.5,
        )
        failures += _report(
            world.place_voxel(ex, ey, ez, DIRT, far2),
            "target block placed near the ray's end",
        )
        cam.position = vec3(
            Float32(ex) - 5.8, Float32(ey) + 0.5, Float32(ez) + 0.5,
        )
        cam.yaw = 0.0      # look exactly +x: entry 5.8, exit 6.8 blocks
        cam.pitch = 0.0
        cam.update()
        world.update(cam)
        failures += _report(
            world.voxel_handler.voxel_id == DIRT
            and Int(world.voxel_handler.voxel_world_pos[0]) == ex
            and Int(world.voxel_handler.voxel_world_pos[1]) == ey
            and Int(world.voxel_handler.voxel_world_pos[2]) == ez,
            "block entered near the ray's end is targeted",
        )
        _ = world.remove_voxel(ex, ey, ez)

    if failures == 0:
        print("== stream test: ALL CHECKS PASSED ==")
    else:
        print("== stream test: ", failures, " FAILURES ==", sep="")
        raise Error("stream test failed")


# --------------------------------------------------------------------
# VKE_SKY_AUDIT: mesh/visibility cross-check (dev tool)
# --------------------------------------------------------------------
#
# Audits the mesher's surface/cave stream split against a ground-truth
# sky flood fill. Every solid/air face whose AIR cell is reachable from
# the open sky MUST live in the surface stream (the cave stream is not
# drawn while the camera is above ground -- a sky-reachable face filed
# there renders as a MISSING FACE, i.e. a see-through hole in the world).
#
#   VKE_SKY_AUDIT=1 [VKE_SEED=<seed>] [VKE_AUDIT_N=<columns per side>]

from worldgrid import (
    ChunkColumn, column_alloc, grid_place, WorldGrid, grid_get,
    grid_fill_neighborhood, MeshNeighborhood, COL_CHUNKS,
)
from world import World
from terrain_gen import generate_column, GenStats, CAVE_LATTICE_VOL
from meshes.chunk_mesh_builder import (
    build_chunk_mesh, MAX_CHUNK_VERTEX_BYTES,
)
from mem import (
    mem_malloc_f32, mem_malloc_i32, mem_malloc_u8, mem_malloc_ptrs,
    mem_free,
)
from vk import vke_scratch_u32

comptime AUDIT_TOP = WORLD_H * CHUNK_SIZE


def run_sky_audit() raises:
    var n = 6
    var a_env = vke_env_int("VKE_AUDIT_N")
    if a_env >= 2 and a_env <= 12:
        n = a_env
    var seed = resolve_seed()
    var nblk = n * CHUNK_SIZE
    print("== VKE_SKY_AUDIT: sky-connectivity mesh audit ==")
    print("seed: ", seed, "  region: ", nblk, "x", AUDIT_TOP, "x", nblk,
          " blocks", sep="")

    # ---- 1. generate the region exactly like the game ----
    var state = NoiseState(seed)
    var stats = GenStats()
    var grid = WorldGrid()
    for cx in range(n):
        for cz in range(n):
            var col = column_alloc(cx, cz)
            var lat = mem_malloc_f32(CAVE_LATTICE_VOL)
            _ = generate_column(state, col, col.heights, lat, seed, stats)
            mem_free(lat)
            grid_place(grid, cx, cz, col)

    # ---- 2. ground truth: mark every air cell reachable from the sky ----
    # air cell map from the ACTUAL voxels (terrain + carved caves + trees):
    # 0 = solid, 1 = air; mark: 1 = sky-reachable
    var cells = nblk * nblk * AUDIT_TOP
    var air = mem_malloc_u8(cells)
    var mark = mem_malloc_u8(cells)
    var queue = mem_malloc_i32(cells)
    var qn = 0
    for i in range(cells):
        air[unsafe_offset=i] = 1
        mark[unsafe_offset=i] = 0
    for cx in range(n):
        for cz in range(n):
            var col = grid.cols[unsafe_offset=grid_get(grid, cx, cz)]
            var stored = Int(col.stored_chunks)
            var wx0 = cx * CHUNK_SIZE
            var wz0 = cz * CHUNK_SIZE
            for z in range(CHUNK_SIZE):
                for x in range(CHUNK_SIZE):
                    var base = ((wz0 + z) * nblk + wx0 + x) * AUDIT_TOP
                    for cy in range(stored):
                        var vbase = cy * CHUNK_VOL + x \
                            + CHUNK_SIZE * z
                        for ly in range(CHUNK_SIZE):
                            var y = cy * CHUNK_SIZE + ly
                            if col.voxels[
                                unsafe_offset=vbase + CHUNK_AREA * ly
                            ] != 0:
                                air[unsafe_offset=base + y] = 0
    # seed: every air cell at/above its column's surface is open sky
    for cx in range(n):
        for cz in range(n):
            var col = grid.cols[unsafe_offset=grid_get(grid, cx, cz)]
            var wx0 = cx * CHUNK_SIZE
            var wz0 = cz * CHUNK_SIZE
            for z in range(CHUNK_SIZE):
                for x in range(CHUNK_SIZE):
                    var surf = Int(col.heights[
                        unsafe_offset=z * CHUNK_SIZE + x
                    ])
                    var base = ((wz0 + z) * nblk + wx0 + x) * AUDIT_TOP
                    for y in range(max(surf, 1), AUDIT_TOP):
                        if air[unsafe_offset=base + y] == 1 \
                           and mark[unsafe_offset=base + y] == 0:
                            mark[unsafe_offset=base + y] = 1
                            queue[unsafe_offset=qn] = Int32(base + y)
                            qn += 1
    # BFS through face-adjacent air (6-neighborhood)
    var head = 0
    while head < qn:
        var i = Int(queue[unsafe_offset=head])
        head += 1
        var y = i % AUDIT_TOP
        var rem = i // AUDIT_TOP
        var x = rem % nblk
        var z = rem // nblk
        if y + 1 < AUDIT_TOP and air[unsafe_offset=i + 1] == 1 \
           and mark[unsafe_offset=i + 1] == 0:
            mark[unsafe_offset=i + 1] = 1
            queue[unsafe_offset=qn] = Int32(i + 1)
            qn += 1
        if y > 0 and air[unsafe_offset=i - 1] == 1 \
           and mark[unsafe_offset=i - 1] == 0:
            mark[unsafe_offset=i - 1] = 1
            queue[unsafe_offset=qn] = Int32(i - 1)
            qn += 1
        if x + 1 < nblk:
            var j = i + AUDIT_TOP
            if air[unsafe_offset=j] == 1 and mark[unsafe_offset=j] == 0:
                mark[unsafe_offset=j] = 1
                queue[unsafe_offset=qn] = Int32(j)
                qn += 1
        if x > 0:
            var j = i - AUDIT_TOP
            if air[unsafe_offset=j] == 1 and mark[unsafe_offset=j] == 0:
                mark[unsafe_offset=j] = 1
                queue[unsafe_offset=qn] = Int32(j)
                qn += 1
        if z + 1 < nblk:
            var j = i + nblk * AUDIT_TOP
            if air[unsafe_offset=j] == 1 and mark[unsafe_offset=j] == 0:
                mark[unsafe_offset=j] = 1
                queue[unsafe_offset=qn] = Int32(j)
                qn += 1
        if z > 0:
            var j = i - nblk * AUDIT_TOP
            if air[unsafe_offset=j] == 1 and mark[unsafe_offset=j] == 0:
                mark[unsafe_offset=j] = 1
                queue[unsafe_offset=qn] = Int32(j)
                qn += 1
    print("sky-flood: ", qn, " open-air cells marked", sep="")

    # ---- 3. build every interior chunk mesh; record each face's stream --
    # face_stream[cell * 6 + face]: 0 = absent, 1 = surface, 2 = cave
    var face_stream = mem_malloc_u8(cells * 6)
    for i in range(cells * 6):
        face_stream[unsafe_offset=i] = 0
    var nh_ptrs = mem_malloc_ptrs(9)
    var nh_stored = mem_malloc_i32(9)
    var n_surf_faces = 0
    var n_cave_faces = 0
    for cx in range(n):
        for cz in range(n):
            var slot = grid_get(grid, cx, cz)
            var col = grid.cols[unsafe_offset=slot]
            var nh = MeshNeighborhood(
                nh_ptrs, nh_stored, col.heights, col.heights,
                col.heights, col.heights, col.heights, col.heights,
                col.heights, col.heights, col.heights, col.cx, col.cz,
            )
            grid_fill_neighborhood(grid, nh, cx, cz)
            for cy in range(COL_CHUNKS):
                var rec = col.recs[unsafe_offset=cy]
                if rec.is_empty:
                    continue
                var (s_count, c_count, cave_data) = build_chunk_mesh(nh, cy)
                # the surface stream lives in the shared engine scratch;
                # re-acquire the SAME pointer and read it back before any
                # other call can overwrite it
                var scratch = vke_scratch_u32(MAX_CHUNK_VERTEX_BYTES)
                for vi in range(s_count):
                    var w = scratch[unsafe_offset=vi]
                    # unpack: x<<26 | y<<20 | z<<14 | id<<6 | face<<3
                    # (the packed coords are the face's FIRST CORNER;
                    #  face 0 packs y+1, face 2 packs x+1, face 5 packs
                    #  z+1 -- map back to the BLOCK cell)
                    var lx = Int(w >> 26)
                    var ly = Int((w >> 20) & 63)
                    var lz = Int((w >> 14) & 63)
                    var face = Int((w >> 3) & 7)
                    if face == 0:
                        ly -= 1
                    elif face == 2:
                        lx -= 1
                    elif face == 5:
                        lz -= 1
                    var gi = ((cz * CHUNK_SIZE + lz) * nblk
                              + cx * CHUNK_SIZE + lx) * AUDIT_TOP \
                        + cy * CHUNK_SIZE + ly
                    face_stream[unsafe_offset=gi * 6 + face] = 1
                    n_surf_faces += 1
                for vi in range(c_count):
                    var w = cave_data[unsafe_offset=vi]
                    var lx = Int(w >> 26)
                    var ly = Int((w >> 20) & 63)
                    var lz = Int((w >> 14) & 63)
                    var face = Int((w >> 3) & 7)
                    if face == 0:
                        ly -= 1
                    elif face == 2:
                        lx -= 1
                    elif face == 5:
                        lz -= 1
                    var gi = ((cz * CHUNK_SIZE + lz) * nblk
                              + cx * CHUNK_SIZE + lx) * AUDIT_TOP \
                        + cy * CHUNK_SIZE + ly
                    face_stream[unsafe_offset=gi * 6 + face] = 2
                    n_cave_faces += 1
                mem_free(cave_data)
    print("meshes: ", n_surf_faces, " surface faces, ", n_cave_faces,
          " cave faces", sep="")

    # ---- 4. cross-check: sky-reachable air cells must have their solid
    #         neighbor faces in the SURFACE stream ----
    var bad_cave = 0
    var bad_missing = 0
    var margin = CHUNK_SIZE    # skip the region edge (1 column)
    for z in range(margin, nblk - margin):
        for x in range(margin, nblk - margin):
            var base = (z * nblk + x) * AUDIT_TOP
            for y in range(1, AUDIT_TOP - 1):
                var i = base + y
                if mark[unsafe_offset=i] != 1:
                    continue    # only sky-reachable air cells
                # the 6 neighbor cells: a SOLID neighbor must show its
                # face toward this air cell in the surface stream
                # (+y: neighbor's bottom face = face 1; etc.)
                if air[unsafe_offset=i - 1] == 0:
                    var fs = face_stream[unsafe_offset=(i - 1) * 6 + 0]
                    if fs == 2:
                        bad_cave += 1
                        if bad_cave <= 20:
                            print("  CAVE-STREAM face: block (", x, ", ",
                                  y - 1, ", ", z, ") top", sep="")
                    elif fs == 0:
                        bad_missing += 1
                if air[unsafe_offset=i + 1] == 0:
                    var fs = face_stream[unsafe_offset=(i + 1) * 6 + 1]
                    if fs == 2:
                        bad_cave += 1
                        if bad_cave <= 20:
                            print("  CAVE-STREAM face: block (", x, ", ",
                                  y + 1, ", ", z, ") bottom", sep="")
                    elif fs == 0:
                        bad_missing += 1
                if air[unsafe_offset=i - AUDIT_TOP] == 0:
                    var fs = face_stream[
                        unsafe_offset=(i - AUDIT_TOP) * 6 + 2
                    ]
                    if fs == 2:
                        bad_cave += 1
                        if bad_cave <= 20:
                            print("  CAVE-STREAM face: block (", x - 1, ", ",
                                  y, ", ", z, ") right(+X)", sep="")
                    elif fs == 0:
                        bad_missing += 1
                if air[unsafe_offset=i + AUDIT_TOP] == 0:
                    var fs = face_stream[
                        unsafe_offset=(i + AUDIT_TOP) * 6 + 3
                    ]
                    if fs == 2:
                        bad_cave += 1
                        if bad_cave <= 20:
                            print("  CAVE-STREAM face: block (", x + 1, ", ",
                                  y, ", ", z, ") left(-X)", sep="")
                    elif fs == 0:
                        bad_missing += 1
                if air[unsafe_offset=i - nblk * AUDIT_TOP] == 0:
                    var fs = face_stream[
                        unsafe_offset=(i - nblk * AUDIT_TOP) * 6 + 5
                    ]
                    if fs == 2:
                        bad_cave += 1
                        if bad_cave <= 20:
                            print("  CAVE-STREAM face: block (", x, ", ",
                                  y, ", ", z - 1, ") front(+Z)", sep="")
                    elif fs == 0:
                        bad_missing += 1
                if air[unsafe_offset=i + nblk * AUDIT_TOP] == 0:
                    var fs = face_stream[
                        unsafe_offset=(i + nblk * AUDIT_TOP) * 6 + 4
                    ]
                    if fs == 2:
                        bad_cave += 1
                        if bad_cave <= 20:
                            print("  CAVE-STREAM face: block (", x, ", ",
                                  y, ", ", z + 1, ") back(-Z)", sep="")
                    elif fs == 0:
                        bad_missing += 1
    print("AUDIT RESULT: ", bad_cave,
          " sky-reachable faces misfiled into the CAVE stream (invisible",
          " above ground = see-through holes)", sep="")
    print("AUDIT RESULT: ", bad_missing,
          " sky-reachable faces MISSING from both streams", sep="")
    # report example missing faces with their world position + direction
    var shown = 0
    for z in range(margin, nblk - margin):
        if shown >= 25:
            break
        for x in range(margin, nblk - margin):
            if shown >= 25:
                break
            var base = (z * nblk + x) * AUDIT_TOP
            for y in range(1, AUDIT_TOP - 1):
                if shown >= 25:
                    break
                var i = base + y
                if mark[unsafe_offset=i] != 1:
                    continue
                var dirs = ["+Y", "-Y", "+X", "-X", "+Z", "-Z"]
                if air[unsafe_offset=i - 1] == 0 \
                   and face_stream[unsafe_offset=(i - 1) * 6 + 0] == 0:
                    print("  missing ", dirs[0], " face at (", x, ", ",
                          y - 1, ", ", z, ")", sep="")
                    shown += 1
                elif air[unsafe_offset=i + 1] == 0 \
                     and face_stream[unsafe_offset=(i + 1) * 6 + 1] == 0:
                    print("  missing ", dirs[1], " face at (", x, ", ",
                          y + 1, ", ", z, ")", sep="")
                    shown += 1
                elif air[unsafe_offset=i - AUDIT_TOP] == 0 \
                     and face_stream[
                         unsafe_offset=(i - AUDIT_TOP) * 6 + 2
                     ] == 0:
                    print("  missing ", dirs[2], " face at (", x - 1, ", ",
                          y, ", ", z, ")", sep="")
                    shown += 1
                elif air[unsafe_offset=i + AUDIT_TOP] == 0 \
                     and face_stream[
                         unsafe_offset=(i + AUDIT_TOP) * 6 + 3
                     ] == 0:
                    print("  missing ", dirs[3], " face at (", x + 1, ", ",
                          y, ", ", z, ")", sep="")
                    shown += 1
                elif air[unsafe_offset=i - nblk * AUDIT_TOP] == 0 \
                     and face_stream[
                         unsafe_offset=(i - nblk * AUDIT_TOP) * 6 + 5
                     ] == 0:
                    print("  missing ", dirs[5], " face at (", x, ", ",
                          y, ", ", z - 1, ")", sep="")
                    shown += 1
                elif air[unsafe_offset=i + nblk * AUDIT_TOP] == 0 \
                     and face_stream[
                         unsafe_offset=(i + nblk * AUDIT_TOP) * 6 + 4
                     ] == 0:
                    print("  missing ", dirs[4], " face at (", x, ", ",
                          y, ", ", z + 1, ")", sep="")
                    shown += 1
    if bad_cave == 0 and bad_missing == 0:
        print("== sky audit: ALL EXPOSED FACES OK ==")
    else:
        print("== sky audit: DEFECTS FOUND ==")


# --------------------------------------------------------------------
# deterministic UI test hooks (VKE_SNAP screenshots in CI)
# --------------------------------------------------------------------

struct TestHooks:
    # parsed once at startup; the main loop queries the per-frame
    # helpers so no env parsing leaks into the game loop:
    #   VKE_AUTO_ESC=<frame>[,<frame>]  toggle the settings menu at
    #                                  those frames ("12,30" toggles at
    #                                  12 AND at 30)
    #   VKE_AUTO_CLICK=<frame>          inject one menu click at that
    #                                  frame; position from
    #                                  VKE_AUTO_CLICK_X / _Y
    #   VKE_AUTO_LOOK=<frame>           aim the camera at that frame;
    #                                  angles from VKE_AUTO_LOOK_YAW /
    #                                  _PITCH (degrees)
    var esc_frame: Int
    var esc_frame2: Int
    var click_frame: Int
    var click_x: Int
    var click_y: Int
    var look_frame: Int
    var look_yaw_deg: Float64
    var look_pitch_deg: Float64

    def __init__(out self) raises:
        self.esc_frame = -1
        self.esc_frame2 = -1
        self.click_frame = -1
        self.click_x = 0
        self.click_y = 0
        self.look_frame = -1
        self.look_yaw_deg = 0.0
        self.look_pitch_deg = 0.0
        try:
            # vke_env_int returns 0 for unset variables -- gate on
            # presence first, or frame 0 would match and pop the menu
            # at startup
            if vke_env_flag("VKE_AUTO_ESC"):
                self.esc_frame = vke_env_int("VKE_AUTO_ESC")
                self.esc_frame2 = vke_env_int2("VKE_AUTO_ESC")
            var click_env = vke_env_int("VKE_AUTO_CLICK")
            if click_env > 0:
                self.click_frame = click_env
            self.click_x = vke_env_int("VKE_AUTO_CLICK_X")
            self.click_y = vke_env_int("VKE_AUTO_CLICK_Y")
            var look_env = vke_env_int("VKE_AUTO_LOOK")
            if look_env > 0:
                self.look_frame = look_env
            self.look_yaw_deg = Float64(vke_env_int("VKE_AUTO_LOOK_YAW"))
            self.look_pitch_deg = Float64(vke_env_int("VKE_AUTO_LOOK_PITCH"))
        except:
            self.esc_frame = -1
            self.esc_frame2 = -1

    def esc_due(self, frame: Int) -> Bool:
        return frame == self.esc_frame or frame == self.esc_frame2

    def click_due(self, frame: Int) -> Bool:
        return frame == self.click_frame

    def look_due(self, frame: Int) -> Bool:
        return frame == self.look_frame
