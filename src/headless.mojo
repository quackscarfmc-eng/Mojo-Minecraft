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

from std.math import floor

from settings import (
    SEED_DEFAULT, CHUNK_SIZE, CHUNK_VOL, WORLD_H, WORLD_BY, DIRT,
)
from noise import NoiseState
from terrain_gen import find_spawn, get_height_int
from camera import Camera
from glm import vec3
from player import Player, column_surface
from world import World
from worldgrid import grid_get, grid_remove, grid_voxel_id
from vk import (
    vke_env_int, vke_env_int2, vke_env_flag, vke_time_ns,
)


def resolve_seed() raises -> Int:
    # world seed: VKE_SEED=<int> override, else the default
    var seed = SEED_DEFAULT
    try:
        var s = vke_env_int("VKE_SEED")
        if s != 0:
            seed = s
    except:
        seed = SEED_DEFAULT
    return seed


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
        "region: ", side, "x 12 x ", side, " chunk columns = ",
        side * side, " columns = ",
        side * CHUNK_SIZE, " x 384 x ", side * CHUNK_SIZE, " blocks",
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
    # culles to roughly a third of these)
    var rds = [4, 8, 16, 24]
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

    # ---- 4. ray cast + voxel edits (remove, then add)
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
    world.set_voxel()                  # interaction_mode False: remove
    failures += _report(
        grid_voxel_id(world.grid, tx, ty, tz) == 0 and before != 0,
        "voxel removed by the ray-cast edit",
    )
    world.switch_mode()                # -> add
    world.set_voxel()
    var ax = tx + Int(world.voxel_handler.voxel_normal[0])
    var ay = ty + Int(world.voxel_handler.voxel_normal[1])
    var az = tz + Int(world.voxel_handler.voxel_normal[2])
    failures += _report(
        grid_voxel_id(world.grid, ax, ay, az) == DIRT,
        "voxel added against the hit face normal",
    )

    if failures == 0:
        print("== stream test: ALL CHECKS PASSED ==")
    else:
        print("== stream test: ", failures, " FAILURES ==", sep="")
        raise Error("stream test failed")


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
