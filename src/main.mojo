# main.mojo -- translated from main.py (class VoxelEngine)
#
# App bootstrap order matches the original on_init():
#   textures -> player -> shader_program(pipelines) -> scene
# The main loop mirrors run(): handle_events -> update -> render.

from settings import (
    WIN_RES_W, WIN_RES_H, SEED,
    BG_COLOR_R, BG_COLOR_G, BG_COLOR_B,
)
from noise import NoiseState
from player import Player
from textures import textures_load
from shader_program import Pipelines
from scene import Scene
from vk import (
    vke_init, vke_shutdown, vke_trace_enabled,
    vke_poll_events, vke_time_poll, vke_time_secs, vke_time_delta_ms,
    vke_begin_frame, vke_begin_renderpass, vke_end_frame,
    VKE_EVT_QUIT, VKE_EVT_ESC, VKE_EVT_LCLICK, VKE_EVT_RCLICK,
)

def main() raises:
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
