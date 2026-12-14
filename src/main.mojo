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
#   * the pointer mode (grabbed in game / free in the menu) is synced
#     from ui.open EVERY frame in ONE place -- the RESUME button closes
#     the menu inside ui.handle(), and the old loop only re-grabbed the
#     mouse on the ESC key path, so resuming through the menu left the
#     OS cursor free and mouse capture broken (MOUSE-CAPTURE FIX);
#   * world.update() streams terrain around the player (load/mesh/unload
#     rings with per-frame budgets), and the render distance set in the
#     menu is applied to the world immediately.
#
# MINECRAFT-STYLE BLOCK INTERACTION UPDATE: left mouse is HOLD-TO-DIG
# (per-block break times + crack overlay) and right mouse PLACES the
# selected block against the hit face (hold to auto-place at Minecraft's
# 4 blocks/s). Keys 1..7 pick the block in hand (world.select_block);
# the old remove/add mode toggle is gone. See world.update_interaction.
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
    CHUNK_SIZE, SAND, WOOD, SDL_SCANCODE_1, SDL_SCANCODE_F11,
)
from noise import NoiseState
from terrain_gen import find_spawn
from glm import radians
from player import Player
from textures import textures_load
from shader_program import Pipelines
from scene import Scene
from headless import (
    run_world_bench, run_stream_test, run_sky_audit, TestHooks,
    resolve_seed,
)
from vk import (
    vke_init, vke_shutdown, vke_trace_enabled, vke_time_ns,
    vke_poll_events, vke_time_poll, vke_time_secs, vke_time_delta_ms,
    vke_begin_frame, vke_begin_renderpass, vke_end_frame,
    VKE_EVT_QUIT, VKE_EVT_ESC, VKE_EVT_LCLICK, VKE_EVT_RCLICK,
    vke_env_flag, vke_env_int, vke_set_ui_mode, vke_mouse_x, vke_mouse_y,
    vke_mouse_lheld, vke_mouse_rheld, vke_mouse_rel_drain, vke_fb_size,
    vke_key_down, vke_config_read_int, vke_config_write_int,
    vke_window_set_mode, vke_window_mode,
    VKE_WINDOW_WINDOWED, VKE_WINDOW_MAXIMIZED, VKE_WINDOW_FULLSCREEN,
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
    try:
        if vke_env_flag("VKE_SKY_AUDIT"):
            run_sky_audit()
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
    var seed = resolve_seed()          # fresh random seed (VKE_SEED pins it)
    print("world seed: ", seed, " (reproduce with VKE_SEED=", seed, ")", sep="")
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
    var ui_menu_mode = False              # shim state mirror (sync below)

    # ---- run() ----
    var trace = vke_trace_enabled()   # VKE_TRACE=1: player state every 30
    var frame_idx = 0                 # frames; =2: every frame (verbose)
    var hooks = TestHooks()           # VKE_AUTO_* deterministic UI hooks
    # WINDOW MODE: VKE_WINDOW_MODE=<0/1/2> pins it for a run; otherwise
    # the persisted options.txt value (set through the ESC menu) is
    # applied on top of the default windowed window
    var win_mode_saved = -1
    try:
        var wm_env = vke_env_int(String("VKE_WINDOW_MODE"))
        if wm_env >= VKE_WINDOW_WINDOWED and wm_env <= VKE_WINDOW_FULLSCREEN:
            win_mode_saved = wm_env
    except:
        pass
    if win_mode_saved < 0:
        try:
            var saved_wm = vke_config_read_int(String("window_mode"), -1)
            if saved_wm >= VKE_WINDOW_WINDOWED \
               and saved_wm <= VKE_WINDOW_FULLSCREEN:
                win_mode_saved = saved_wm
        except:
            pass
    if win_mode_saved >= VKE_WINDOW_MAXIMIZED:
        try:
            vke_window_set_mode(win_mode_saved)
            scene.ui.sync_win_mode(win_mode_saved)
            print("window mode: ",
                  "fullscreen" if win_mode_saved == VKE_WINDOW_FULLSCREEN
                  else "maximized", sep="")
        except:
            pass
    # F11 fullscreen toggle (edge-detected: works in game and in the
    # ESC menu, like Minecraft)
    var f11_prev = False

    while is_running:
        # VKE_TRACE=3: per-phase frame timing (events / player / world /
        # interaction / pipes / begin+record+submit render)
        var phase_trace = trace >= 3
        var pt_ev = 0
        var pt_w = 0
        var pt_i = 0
        var pt_p = 0
        # ---- handle_events ----
        var t_phase = vke_time_ns()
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
        # reports genuine keypresses); the mouse mode follows below
        if (bits & VKE_EVT_ESC) != 0:
            _ = scene.ui.toggle()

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
            if res.win_mode >= VKE_WINDOW_WINDOWED:
                # a window-mode button was clicked: apply it to the live
                # window (maximize / borderless-desktop fullscreen /
                # restore) and persist the choice for the next launch
                try:
                    vke_window_set_mode(res.win_mode)
                    vke_config_write_int(String("window_mode"), res.win_mode)
                except:
                    pass
            if res.exit:
                is_running = False

        # MOUSE-CAPTURE FIX: keep the shim's pointer mode glued to the
        # menu state no matter WHICH path changed it (the ESC key AND
        # the menu's RESUME button both run through here). The old loop
        # only switched the mode on the ESC path, so resuming through
        # the menu's RESUME button closed the menu but never re-grabbed
        # the pointer: the OS cursor stayed visible and free and the
        # game had no mouse capture until the menu was toggled by ESC.
        # The drain after re-grabbing also drops the relative delta
        # SDL queues while switching modes, so the view cannot snap.
        if ui_menu_mode != scene.ui.open:
            ui_menu_mode = scene.ui.open
            vke_set_ui_mode(1 if ui_menu_mode else 0)
            if not ui_menu_mode:
                vke_mouse_rel_drain()
        # (voxel clicks are handled in the update phase below: digging
        #  and placing are hold-to-act mechanics driven every frame by
        #  world.update_interaction, not one-shot click events)

        # F11: toggle borderless-desktop fullscreen (edge-detected so
        # holding the key does not flip every frame). Works both in
        # game and while the ESC menu is open, like Minecraft; the ESC
        # menu's Window row highlights the live mode.
        var f11_now = False
        try:
            f11_now = vke_key_down(SDL_SCANCODE_F11)
        except:
            pass
        if f11_now and not f11_prev:
            var want = VKE_WINDOW_FULLSCREEN
            try:
                if vke_window_mode() == VKE_WINDOW_FULLSCREEN:
                    want = VKE_WINDOW_WINDOWED
            except:
                pass
            try:
                vke_window_set_mode(want)
                scene.ui.sync_win_mode(want)
                vke_config_write_int(String("window_mode"), want)
            except:
                pass
        f11_prev = f11_now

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
        if phase_trace:
            pt_ev = Int(vke_time_ns() - t_phase)
            t_phase = vke_time_ns()
        # streaming continues behind the menu (camera is paused, so this
        # usually drains to no-op within a few frames); the frame time
        # feeds the adaptive streaming budgets
        scene.update(player.cam, state, delta_time)
        if phase_trace:
            pt_w = Int(vke_time_ns() - t_phase)
            t_phase = vke_time_ns()
        if not scene.ui.open:
            # Minecraft-style block mechanics, once per frame:
            #   LMB hold digs (per-block time + crack overlay),
            #   RMB press/hold places the selected block at 4/s,
            #   keys 1..7 pick the block in hand
            for k in range(WOOD - SAND + 1):
                if vke_key_down(SDL_SCANCODE_1 + k):
                    scene.world.select_block(SAND + k)
            scene.world.update_interaction(
                bits, vke_mouse_lheld(), vke_mouse_rheld(),
                delta_time, player.pos,
            )
        if phase_trace:
            pt_i = Int(vke_time_ns() - t_phase)
            t_phase = vke_time_ns()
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
        if phase_trace:
            pt_p = Int(vke_time_ns() - t_phase)
            t_phase = vke_time_ns()

        if trace > 0 and (frame_idx % 30 == 0 or trace >= 2):
            # velocities are per-TICK (Minecraft 20 TPS units); the trace
            # prints them scaled to blocks/s for readability
            print(
                "trace frame ", frame_idx,
                " pos=(", player.pos[0], ", ", player.pos[1], ", ", player.pos[2], ")",
                " eye_y=", player.cam.position[1],
                " vel=(", player.vel_x * 20.0, ", ", player.vel_y * 20.0,
                ", ", player.vel_z * 20.0, ") b/s",
                " on_ground=", player.on_ground,
                " sprint=", player.sprinting,
                " sneak=", player.sneaking,
                " fov=", player.fov_mult,
                " fly=", player.fly_mode,
                " target=", scene.world.voxel_handler.voxel_id,
                " at=", scene.world.voxel_handler.voxel_world_pos[0],
                ",", scene.world.voxel_handler.voxel_world_pos[1],
                ",", scene.world.voxel_handler.voxel_world_pos[2],
                " pitch=", player.cam.pitch,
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
        if phase_trace:
            var pt_r = Int(vke_time_ns() - t_phase)
            print(
                "phases ev=", Float64(pt_ev) / 1_000_000.0,
                " world=", Float64(pt_w) / 1_000_000.0,
                " inter=", Float64(pt_i) / 1_000_000.0,
                " pipes=", Float64(pt_p) / 1_000_000.0,
                " render=", Float64(pt_r) / 1_000_000.0,
                " ms",
            )

    vke_shutdown()
