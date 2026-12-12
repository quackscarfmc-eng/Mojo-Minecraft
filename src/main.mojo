# main.mojo -- translated from main.py (class VoxelEngine)
#
# App bootstrap order matches the original on_init():
#   textures -> player -> shader_program(pipelines) -> scene
# The main loop mirrors run(): handle_events -> update -> render.

from std.collections import List

from settings import (
    WIN_RES_W, WIN_RES_H, SEED,
    BG_COLOR_R, BG_COLOR_G, BG_COLOR_B,
    WORLD_W, WORLD_H, WORLD_D, WORLD_VOL, CHUNK_VOL,
    CENTER_XZ, CENTER_Y,
)
from noise import NoiseState
from player import Player
from textures import textures_load
from shader_program import Pipelines
from scene import Scene
from world import World
from vk import (
    vke_init, vke_shutdown, vke_trace_enabled,
    vke_poll_events, vke_time_poll, vke_time_secs, vke_time_delta_ms,
    vke_begin_frame, vke_begin_renderpass, vke_end_frame,
    VKE_EVT_QUIT, VKE_EVT_ESC, VKE_EVT_LCLICK, VKE_EVT_RCLICK,
    vke_env_flag, vke_time_ns,
)


def run_world_bench() raises:
    # VKE_BENCH=1: headless world-build benchmark -- no window, no Vulkan
    # device, no GPU uploads (build_chunk_mesh(upload=False)). Measures the
    # two extreme-scale startup costs (terrain generation, chunk meshing)
    # and prints world statistics + draw-call upper bounds at a few render
    # distances, then exits. Everything it touches (malloc, scratch, env,
    # clock) works before vke_init().
    print("== VKE_BENCH: headless world build (no GPU) ==")
    print(
        "world: ", WORLD_W, "x", WORLD_H, "x", WORLD_D, " chunks = ",
        WORLD_VOL, " chunks = ",
        WORLD_W * 32, " x ", WORLD_H * 32, " x ", WORLD_D * 32,
        " blocks = ", WORLD_VOL * CHUNK_VOL, " voxels", sep="",
    )

    var state = NoiseState(SEED)
    var world = World()
    world.build_chunks(state)
    print("terrain: ", world.gen_ms, " ms", sep="")

    world.build_chunk_mesh(False)
    print(
        "meshing: ", world.mesh_ms, " ms (", world.meshed_chunks,
        " non-empty chunks, ", world.total_vertices, " vertices = ",
        world.surface_vertices, " surface + ", world.cave_vertices,
        " cave, ~", world.total_vertices * 4 // (1024 * 1024),
        " MiB vertex data)",
        sep="",
    )

    var s = world.gen_stats
    var mean_h = 0.0
    if s.columns > 0:
        mean_h = Float64(s.height_sum) / Float64(s.columns)
    print(
        "heights: min=", s.height_min, " max=", s.height_max,
        " mean=", mean_h, sep="",
    )
    if s.columns > 0:
        print(
            "ocean columns: ", 100 * s.ocean_cols // s.columns,
            "%  snow columns: ", 100 * s.snow_cols // s.columns, "%",
            sep="",
        )
    print(
        "solid voxels: ", s.solid_voxels, "  carved (cave) voxels: ",
        s.carved_voxels, sep="",
    )
    print(
        "above-ground draw load: surface vertices only (cave vertices are",
        " skipped while the camera is above the terrain crust)",
    )

    # draw-call upper bound: non-empty chunks within a render distance of
    # the world center (a real frame additionally frustum-culls to roughly
    # a third of these; cave-only chunks are skipped while above ground)
    var rds = List[Int]()
    rds.append(400)
    rds.append(800)
    rds.append(1800)
    for r in rds:
        var r2 = Float64(r * r)
        var n = 0
        var verts_above_ground = 0
        for i in range(len(world.chunks)):
            var c = world.chunks[i]
            if c.is_empty:
                continue
            var dx = Float64(c.center[0]) - Float64(CENTER_XZ)
            var dy = Float64(c.center[1]) - Float64(CENTER_Y)
            var dz = Float64(c.center[2]) - Float64(CENTER_XZ)
            if dx * dx + dy * dy + dz * dz <= r2:
                n += 1
                if c.mesh.surface.count > 0:
                    verts_above_ground += c.mesh.surface.count
        print(
            "chunks within ", r, " blocks of world center: ", n,
            "  above-ground vertices (before frustum): ",
            verts_above_ground, sep="",
        )
    print("== bench done ==")


def main() raises:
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
    var state = NoiseState(SEED)          # opensimplex _init(seed=16)
    var player = Player()                 # Player(app, PLAYER_POS, -90, 0)
    var pipelines = Pipelines()           # ShaderProgram(self)
    var scene = Scene(pipelines)          # Scene(self) -- world + extras
    scene.build(state)                    # (heavy: terrain + meshing)
    # resolve the spawn onto the terrain surface (collision physics)
    player.init_physics(scene.world.voxels)

    # ---- run() ----
    var trace = vke_trace_enabled()   # VKE_TRACE=1: player state every 30
    var frame_idx = 0                 # frames; =2: every frame (verbose)
    while is_running:
        # ---- handle_events ----
        var bits = vke_poll_events()
        if (bits & VKE_EVT_QUIT) != 0 or (bits & VKE_EVT_ESC) != 0:
            is_running = False
        # player.handle_event(event): voxel clicks
        if (bits & VKE_EVT_LCLICK) != 0:
            scene.world.set_voxel(player.cam)
        if (bits & VKE_EVT_RCLICK) != 0:
            scene.world.switch_mode()

        # ---- update ----
        vke_time_poll()  # self.delta_time = self.clock.tick()
        var delta_time = vke_time_delta_ms()
        var time_secs = vke_time_secs()  # pg.time.get_ticks() * 0.001

        player.update(scene.world.voxels, delta_time)
        pipelines.update(player.cam, time_secs)
        scene.update(player.cam)

        if trace > 0 and (frame_idx % 30 == 0 or trace >= 2):
            print(
                "trace frame ", frame_idx,
                " pos=(", player.pos[0], ", ", player.pos[1], ", ", player.pos[2], ")",
                " eye_y=", player.cam.position[1],
                " vel_y=", player.vel_y,
                " on_ground=", player.on_ground,
                " fly=", player.fly_mode,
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
