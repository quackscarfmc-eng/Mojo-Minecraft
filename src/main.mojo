# main.mojo -- translated from main.py (class VoxelEngine)
#
# INFINITE-WORLD UPDATE of the run() loop:
#   * the ESC key no longer quits: it toggles the settings menu
#     (ui.mojo), which pauses movement/mouse-look, frees the pointer and
#     offers the render-distance slider (2..32 chunks) plus RESUME and
#     EXIT GAME. Quitting happens through the menu button or the window
#     close button;
#   * while the menu is open, relative mouse deltas are drained so
#     resuming does not snap the camera;
#   * world.update() streams terrain around the player (load/mesh/unload
#     rings with per-frame budgets), and the render distance set in the
#     menu is applied to the world immediately.
#
# App bootstrap order matches the original on_init():
#   textures -> spawn search -> player -> shader_program(pipelines)
#   -> scene (world preload + water/clouds/marker + ui)
# The main loop mirrors run(): handle_events -> update -> render.

from std.math import floor

from settings import (
    WIN_RES_W, WIN_RES_H, SEED_DEFAULT,
    BG_COLOR_R, BG_COLOR_G, BG_COLOR_B,
    RENDER_DIST_CHUNKS_MIN, RENDER_DIST_CHUNKS_MAX, CHUNK_SIZE, CHUNK_VOL,
    DIRT, WORLD_BY,
)
from noise import NoiseState
from terrain_gen import find_spawn, get_height_int
from camera import Camera
from glm import vec3
from player import Player, column_surface
from textures import textures_load
from shader_program import Pipelines
from scene import Scene
from world import World
from worldgrid import grid_get, grid_remove, grid_voxel_id
from vk import (
    vke_init, vke_shutdown, vke_trace_enabled,
    vke_poll_events, vke_time_poll, vke_time_secs, vke_time_delta_ms,
    vke_begin_frame, vke_begin_renderpass, vke_end_frame,
    VKE_EVT_QUIT, VKE_EVT_ESC, VKE_EVT_LCLICK, VKE_EVT_RCLICK,
    vke_env_flag, vke_env_int, vke_time_ns,
    vke_set_ui_mode, vke_mouse_x, vke_mouse_y, vke_mouse_lheld,
    vke_mouse_rel,
)


def run_world_bench() raises:
    # VKE_BENCH=1: headless world-build benchmark -- no window, no Vulkan
    # device, no GPU uploads. Generates + meshes a finite region of the
    # infinite world around the origin and prints the same statistics as
    # the old fixed-world bench (generation/meshing cost, height/habitat
    # distribution, vertex counts, draw-call upper bounds).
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

    var seed = SEED_DEFAULT
    try:
        var s = vke_env_int("VKE_SEED")
        if s != 0:
            seed = s
    except:
        seed = SEED_DEFAULT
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
            var cx = Int(col.cx)
            var cz = Int(col.cz)
            for cy in range(12):
                var rec = col.recs[unsafe_offset=cy]
                if rec.is_empty:
                    continue
                var dx = Float64(rec.center[0]) - Float64(0)
                var dy = Float64(rec.center[1]) - Float64(192)
                var dz = Float64(rec.center[2]) - Float64(0)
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


def _report(ok: Bool, what: String) -> Int:
    # prints PASS/FAIL; returns 1 for the caller to add to its failures
    if ok:
        print("PASS: ", what, sep="")
        return 0
    print("FAIL: ", what, sep="")
    return 1


def run_stream_test() raises:
    # VKE_STREAM_TEST=1: headless integration test of the streamed world
    # (no window, no GPU: mesh uploads are skipped). Exercises generation,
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
    grid_remove(world.grid, 2, 2)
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
        used <= 800, "unload keeps the live column count bounded"
    )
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


def main() raises:
    # ---- VKE_STREAM_TEST=1: headless streaming integration test ----
    var stream_test = False
    try:
        stream_test = vke_env_flag("VKE_STREAM_TEST")
    except:
        stream_test = False
    if stream_test:
        run_stream_test()
        return

    # ---- VKE_BENCH=1: headless benchmark (no window / GPU) ----
    var bench = False
    try:
        bench = vke_env_flag("VKE_BENCH")
    except:
        bench = False
    if bench:
        run_world_bench()
        return

    # ---- VoxelEngine.__init__ ----
    var rc = vke_init(WIN_RES_W, WIN_RES_H, "Minecraft (Mojo + Vulkan)")
    if rc != 0:
        print("failed to init the Vulkan backend")
        return

    # original: pg clock / mouse grab are handled by the SDL2 shim

    var is_running = True

    # ---- on_init ----
    textures_load()
    var seed = SEED_DEFAULT
    try:
        var s = vke_env_int("VKE_SEED")
        if s != 0:
            seed = s
    except:
        seed = SEED_DEFAULT
    print("world seed: ", seed, " (override with VKE_SEED)", sep="")
    var state = NoiseState(seed)          # opensimplex _init(seed)
    var player = Player()                 # spawn refined below
    var (sx, sz) = find_spawn(state)      # dry-land column near origin
    player.set_spawn(sx, sz)
    var pipelines = Pipelines()           # ShaderProgram(self)
    var scene = Scene(pipelines)          # Scene(self) -- world + extras
    # (heavy: spawn-area preload + water/clouds/marker/ui; the world
    #  generates with the same seed find_spawn used)
    scene.build(state, seed, Int(floor(sx / CHUNK_SIZE)),
                Int(floor(sz / CHUNK_SIZE)))
    # resolve the spawn onto the terrain surface (collision physics)
    player.init_physics(scene.world.grid)
    scene.ui.sync_rd(scene.world.render_dist_chunks)
    vke_set_ui_mode(0)                    # pointer grabbed, cursor hidden

    # ---- run() ----
    var trace = vke_trace_enabled()   # VKE_TRACE=1: player state every 30
    var frame_idx = 0                 # frames; =2: every frame (verbose)

    # deterministic UI test hooks (VKE_SNAP screenshots in CI):
    #   VKE_AUTO_ESC=<frame>       toggle the menu at that frame
    #   VKE_AUTO_CLICK=<frame,x,y> inject one menu click at that frame
    #   VKE_AUTO_LOOK=<frame,yaw_deg,pitch_deg>
    #                              aim the camera at that frame (test shots)
    var auto_esc = -1
    var auto_click = -1
    var auto_click_x = 0
    var auto_click_y = 0
    var auto_look = -1
    var auto_look_yaw = 0.0
    var auto_look_pitch = 0.0
    try:
        # vke_env_int returns 0 for unset variables -- gate on presence
        # first, or frame 0 would match and pop the menu at startup
        if vke_env_flag("VKE_AUTO_ESC"):
            auto_esc = vke_env_int("VKE_AUTO_ESC")
        var click_env = vke_env_int("VKE_AUTO_CLICK")
        if click_env > 0:
            auto_click = click_env
        auto_click_x = vke_env_int("VKE_AUTO_CLICK_X")
        auto_click_y = vke_env_int("VKE_AUTO_CLICK_Y")
        var look_env = vke_env_int("VKE_AUTO_LOOK")
        if look_env > 0:
            auto_look = look_env
        auto_look_yaw = Float64(vke_env_int("VKE_AUTO_LOOK_YAW"))
        auto_look_pitch = Float64(vke_env_int("VKE_AUTO_LOOK_PITCH"))
    except:
        auto_esc = -1

    while is_running:
        # ---- handle_events ----
        var bits = vke_poll_events()
        if (bits & VKE_EVT_QUIT) != 0:
            is_running = False
        # deterministic test hooks (see above)
        if frame_idx == auto_esc:
            bits |= VKE_EVT_ESC
        if frame_idx == auto_look:
            player.cam.yaw = auto_look_yaw * 3.141592653589793 / 180.0
            player.cam.pitch = auto_look_pitch * 3.141592653589793 / 180.0
            player.cam.update()
        # ESC toggles the settings menu (no autorepeat: the shim only
        # reports genuine keypresses)
        if (bits & VKE_EVT_ESC) != 0:
            var now_open = scene.ui.toggle()
            vke_set_ui_mode(1 if now_open else 0)

        if scene.ui.open:
            # ---- settings menu: pause the player, feed the UI ----
            # drain relative motion so resuming never snaps the camera
            var (drain_x, drain_y) = vke_mouse_rel()
            var ui_bits = bits
            if frame_idx == auto_click:
                ui_bits |= VKE_EVT_LCLICK
            var mx = vke_mouse_x()
            var my = vke_mouse_y()
            if frame_idx == auto_click:
                mx = auto_click_x
                my = auto_click_y
            var res = scene.ui.handle(mx, my, ui_bits, vke_mouse_lheld())
            if res.rd_changed:
                scene.world.set_render_dist(res.rd)
            if res.exit:
                is_running = False
        else:
            # player.handle_event(event): voxel clicks
            if (bits & VKE_EVT_LCLICK) != 0:
                scene.world.set_voxel()
            if (bits & VKE_EVT_RCLICK) != 0:
                scene.world.switch_mode()

        # ---- update ----
        vke_time_poll()  # self.delta_time = self.clock.tick()
        var delta_time = vke_time_delta_ms()
        var time_secs = vke_time_secs()  # pg.time.get_ticks() * 0.001

        if not scene.ui.open:
            player.update(scene.world.grid, delta_time)
        # streaming continues behind the menu (camera is paused, so this
        # usually drains to no-op within a few frames)
        scene.update(player.cam, state)
        # fog constants follow the (possibly menu-changed) render distance
        pipelines.update(
            player.cam, time_secs,
            Float64(scene.world.render_dist_chunks) * Float64(CHUNK_SIZE),
        )

        if trace > 0 and (frame_idx % 30 == 0 or trace >= 2):
            print(
                "trace frame ", frame_idx,
                " pos=(", player.pos[0], ", ", player.pos[1], ", ", player.pos[2], ")",
                " eye_y=", player.cam.position[1],
                " vel_y=", player.vel_y,
                " on_ground=", player.on_ground,
                " fly=", player.fly_mode,
                " dt=", delta_time,
                " ui=", scene.ui.open,
                " cols=", scene.world.grid.col_count,
                " rd=", scene.world.render_dist_chunks,
            )
        frame_idx += 1

        # ---- render ----
        if vke_begin_frame():
            # ctx.clear(color=BG_COLOR) + scene.render() + flip()
            vke_begin_renderpass(
                Float32(BG_COLOR_R), Float32(BG_COLOR_G),
                Float32(BG_COLOR_B), 1.0,
            )
            scene.render(player.cam)
            vke_end_frame()

    vke_shutdown()
