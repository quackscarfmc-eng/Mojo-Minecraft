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
# REFACTOR: the headless VKE_BENCH / VKE_STREAM_TEST harness and the
# deterministic VKE_AUTO_* UI test hooks now live in headless.mojo, so
# this file is only the app bootstrap plus the run() loop.
#
# App bootstrap order matches the original on_init():
#   textures -> spawn search -> player -> shader_program(pipelines)
#   -> scene (world preload + water/clouds/marker + ui)
# The main loop mirrors run(): handle_events -> update -> render.

from std.math import floor

from settings import (
    BG_COLOR_R, BG_COLOR_G, BG_COLOR_B,
    CHUNK_SIZE,
)
from noise import NoiseState
from terrain_gen import find_spawn
from glm import radians
from player import Player
from textures import textures_load
from shader_program import Pipelines
from scene import Scene
from headless import run_world_bench, run_stream_test, TestHooks, resolve_seed
from vk import (
    vke_init, vke_shutdown, vke_trace_enabled,
    vke_poll_events, vke_time_poll, vke_time_secs, vke_time_delta_ms,
    vke_begin_frame, vke_begin_renderpass, vke_end_frame,
    VKE_EVT_QUIT, VKE_EVT_ESC, VKE_EVT_LCLICK, VKE_EVT_RCLICK,
    vke_env_flag, vke_env_int, vke_set_ui_mode, vke_mouse_x, vke_mouse_y,
    vke_mouse_lheld, vke_mouse_rel_drain, vke_fb_size,
    vke_config_read_int, vke_config_write_int,
)


def main() raises:
    # ---- headless modes (VKE_STREAM_TEST / VKE_BENCH: see headless.mojo) ----
    try:
        if vke_env_flag("VKE_STREAM_TEST"):
            run_stream_test()
            return
    except:
        pass
    try:
        if vke_env_flag("VKE_BENCH"):
            run_world_bench()
            return
    except:
        pass

    # ---- VoxelEngine.__init__ ----
    # window size: pass 0 and the shim sizes the window from the monitor
    # (85% of the usable desktop height) but LOCKED to the game's
    # original 16:9 shape, so the GUI (ESC menu) scale follows the
    # monitor while the game's proportions stay identical everywhere.
    # VKE_WIN_W / VKE_WIN_H override both dimensions explicitly.
    var win_w = 0
    var win_h = 0
    try:
        var wenv = vke_env_int("VKE_WIN_W")
        if wenv > 0:
            win_w = wenv
        var henv = vke_env_int("VKE_WIN_H")
        if henv > 0:
            win_h = henv
    except:
        pass
    var rc = vke_init(win_w, win_h, "Minecraft (Mojo + Vulkan)")
    if rc != 0:
        print("failed to init the Vulkan backend")
        return

    # original: pg clock / mouse grab are handled by the SDL2 shim

    var is_running = True

    # ---- on_init ----
    textures_load()
    var seed = resolve_seed()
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
    # render distance: VKE_RENDER_DIST won inside World.__init__;
    # otherwise apply the persisted options.txt value (set through the
    # ESC menu) on top of the default
    var env_rd = 0
    try:
        var e = vke_env_int("VKE_RENDER_DIST")
        if e > 0:
            env_rd = e
    except:
        pass
    if env_rd <= 0:
        try:
            var saved_rd = vke_config_read_int(String("render_distance"), 0)
            if saved_rd > 0:
                scene.world.set_render_dist(saved_rd)
        except:
            pass
    scene.ui.sync_rd(scene.world.render_dist_chunks)
    vke_set_ui_mode(0)                    # pointer grabbed, cursor hidden

    # ---- run() ----
    var trace = vke_trace_enabled()   # VKE_TRACE=1: player state every 30
    var frame_idx = 0                 # frames; =2: every frame (verbose)
    var hooks = TestHooks()           # VKE_AUTO_* deterministic UI hooks

    while is_running:
        # ---- handle_events ----
        var bits = vke_poll_events()
        if (bits & VKE_EVT_QUIT) != 0:
            is_running = False
        # deterministic test hooks (see headless.TestHooks)
        if hooks.esc_due(frame_idx):
            bits |= VKE_EVT_ESC
        if hooks.look_due(frame_idx):
            player.cam.yaw = radians(hooks.look_yaw_deg)
            player.cam.pitch = radians(hooks.look_pitch_deg)
            player.cam.update()
        # ESC toggles the settings menu (no autorepeat: the shim only
        # reports genuine keypresses)
        if (bits & VKE_EVT_ESC) != 0:
            var now_open = scene.ui.toggle()
            vke_set_ui_mode(1 if now_open else 0)

        if scene.ui.open:
            # ---- settings menu: pause the player, feed the UI ----
            # drain relative motion so resuming never snaps the camera
            vke_mouse_rel_drain()
            var ui_bits = bits
            if hooks.click_due(frame_idx):
                ui_bits |= VKE_EVT_LCLICK
            var mx = vke_mouse_x()
            var my = vke_mouse_y()
            if hooks.click_due(frame_idx):
                mx = hooks.click_x
                my = hooks.click_y
            var res = scene.ui.handle(mx, my, ui_bits, vke_mouse_lheld())
            if res.rd_changed:
                scene.world.set_render_dist(res.rd)
                # persist the render distance (options.txt) so it
                # survives restarts; a write failure must not kill the game
                try:
                    vke_config_write_int(String("render_distance"), res.rd)
                except:
                    pass
            if res.gui_scale_pct > 0:
                # persist the GUI-scale multiplier (percent of the monitor
                # auto-scale) for the next launch
                try:
                    vke_config_write_int(String("gui_scale"),
                                         res.gui_scale_pct)
                except:
                    pass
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

        # keep the projection + cull frustum consistent with the real
        # framebuffer aspect: the monitor-derived window is rarely exactly
        # 16:9, and a stale aspect both stretches the world and makes the
        # culler pop chunks at the left/right screen edges
        var (fb_w, fb_h) = vke_fb_size()
        if fb_h > 0:
            player.cam.set_aspect(Float64(fb_w) / Float64(fb_h))

        if not scene.ui.open:
            player.update(scene.world.grid, delta_time)
        # streaming continues behind the menu (camera is paused, so this
        # usually drains to no-op within a few frames)
        scene.update(player.cam, state)
        # fog constants follow the (possibly menu-changed) render distance
        # AND the world's meshed frontier: the fog reaches full opacity at
        # min(render distance, frontier) so chunks that are still streaming
        # in appear strictly behind the opaque band -- no pop-in/pop-out
        scene.pipes.update(
            player.cam, time_secs,
            Float64(scene.world.render_dist_chunks) * Float64(CHUNK_SIZE),
            scene.world.fog_cap_blocks(),
            delta_time,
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
                " built=", scene.world.built_radius_chunks,
                " fog_end=", Int(scene.pipes.fog_end_cur),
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
