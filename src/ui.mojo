# ui.mojo -- the ESC settings menu.
#
# Owns the pause/settings overlay: a dimmed full-screen layer, a panel
# with the render-distance slider (plus -/+ steppers), a RESUME button
# and an EXIT GAME button. Text and rects are baked into one dynamic
# vertex buffer (pos2 + uv2 + rgba4) drawn by the "ui" pipeline:
#
#   * rects carry the sentinel uv (-1, -1); ui.frag then outputs the
#     vertex color directly (no texture fetch);
#   * glyphs sample the monospace font atlas (assets/font_atlas.png at
#     descriptor binding 4), one quad per character;
#   * gl_Position is computed from pixel coordinates via push.misc =
#     (1/width, 1/height) -- no matrices involved.
#
# Resolution / DPI handling: the swapchain extent is re-polled every
# frame (refresh_size), and the whole layout is multiplied by a scale
# factor anchored at the 1600x900 design size, so the menu keeps the
# same on-screen proportion on any framebuffer (HiDPI desktops, 1440p,
# 4K). Mouse positions arrive in SDL *window* coordinates and are
# mapped onto the framebuffer layout with the window/fb ratio.
#
# The menu pauses the player (movement + mouse look) but keeps streaming
# the world and rendering the scene behind it. Interaction model:
#   ESC            -> toggle the menu (main.mojo)
#   click + drag   -> set the render distance (2..32 chunks)
#   - / + buttons  -> step the render distance by one chunk
#   GUI Scale row  -> multiplier on the monitor auto-scale (0.5x..3.0x),
#                     the menu resizes live while it is dragged
#   RESUME         -> close the menu
#   EXIT GAME      -> quit (main.mojo exits the loop)

from std.math import floor, max, min

from settings import (
    RENDER_DIST_CHUNKS_MIN, RENDER_DIST_CHUNKS_MAX,
    SAND, GRASS, DIRT, STONE, SNOW, LEAVES, WOOD,
)
from voxel_handler import VoxelHandler
from mem import mem_malloc_f32
from vk import (
    vke_mesh_create_f32, vke_mesh_replace_f32_unsync,
    vke_mesh_draw, vke_fb_size, vke_window_size, vke_pipeline_bind,
    vke_push_misc, vke_env_int, vke_config_read_int,
    vke_window_mode,
    VKE_EVT_LCLICK, VKE_WINDOW_WINDOWED, VKE_WINDOW_MAXIMIZED,
    VKE_WINDOW_FULLSCREEN,
)

# ---- font atlas geometry (must match scripts/make_font_atlas.py) ----
comptime FONT_COLS = 16
comptime FONT_ROWS = 6
comptime FONT_CELL = 24          # atlas pixels per glyph cell
comptime FONT_ADV = 14           # screen px per char at scale 1
comptime FONT_FIRST = 32         # first ASCII code in the atlas (space)
comptime FONT_LAST = 126         # last ASCII code in the atlas (~)

# dedicated (stable) vertex storage: 8 floats per vertex
comptime UI_SCRATCH_FLOATS = 65536

comptime Rect = SIMD[DType.float64, 4]

# the layout constants below are authored against this design size; the
# menu is scaled by min(fb_w/DESIGN_W, fb_h/DESIGN_H) * user multiplier so
# its on-screen proportion follows the monitor at every resolution / DPI.
# The 1450x820 base puts the 780-wide panel at ~54% of the window width
# on ANY monitor (the window itself is 85% of the desktop area, so the
# menu is always ~46% of the monitor width by default).
comptime DESIGN_W = 1450.0
comptime DESIGN_H = 820.0
comptime UI_SCALE_MAX = 4.0

# GUI-scale slider range (a multiplier on the auto/monitor scale)
comptime UI_MULT_MIN = 0.5
comptime UI_MULT_MAX = 3.0

# ---- in-game HUD (Minecraft-style hotbar + dig progress) ----
# slot geometry in design units (scaled like the menu layout)
comptime HUD_SLOT = 52.0
comptime HUD_GAP = 6.0
comptime HUD_MARGIN = 26.0      # hotbar lift above the screen bottom
comptime HUD_SLOTS = 7


def hud_block_name(id: Int) -> String:
    # display name of a placeable block (hotbar ids SAND..WOOD)
    if id == SAND:
        return String("Sand")
    if id == GRASS:
        return String("Grass")
    if id == DIRT:
        return String("Dirt")
    if id == STONE:
        return String("Stone")
    if id == SNOW:
        return String("Snow")
    if id == LEAVES:
        return String("Leaves")
    if id == WOOD:
        return String("Wood")
    return String("?")


def hud_block_code(id: Int) -> String:
    # two-letter hotbar code (fits a slot at text scale 0.75)
    if id == SAND:
        return String("SA")
    if id == GRASS:
        return String("GR")
    if id == DIRT:
        return String("DI")
    if id == STONE:
        return String("ST")
    if id == SNOW:
        return String("SN")
    if id == LEAVES:
        return String("LE")
    if id == WOOD:
        return String("WO")
    return String("?")

struct UIResult(ImplicitlyCopyable):
    var rd_changed: Bool
    var rd: Int
    var exit: Bool
    var gui_scale_pct: Int    # 0 = unchanged; else the new GUI scale (percent)
    var win_mode: Int        # -1 = unchanged; else the new window mode
                             # (0 windowed / 1 maximized / 2 fullscreen)

    def __init__(out self):
        self.rd_changed = False
        self.rd = 0
        self.exit = False
        self.gui_scale_pct = 0
        self.win_mode = -1


struct UIState(ImplicitlyCopyable):
    var open: Bool
    var render_dist: Int        # chunks (mirrors World.render_dist_chunks)
    var exit_requested: Bool
    var drag: Bool              # render-distance slider handle held
    var drag2: Bool             # gui-scale slider handle held
    # gui-scale drag ANCHOR: the track geometry frozen at mousedown.
    # The panel RESIZES while the multiplier is dragged (live rebuild),
    # which moves/resizes the track under the cursor -- re-mapping the
    # mouse through the CURRENT track would feed the new value back
    # into its own mapping and the drag would fight itself (the slider
    # appeared dead). Anchored deltas are monotonic and stable.
    var drag2_t0: Float64      # track fraction at mousedown
    var drag2_fx0: Float64     # mouse x (fb px) at mousedown
    var drag2_tw0: Float64     # track width (fb px) at mousedown
    var dirty: Bool             # mesh needs a rebuild
    var pipe: Int               # "ui" pipeline handle (set by scene.build)
    var mesh: Int               # vertex buffer handle
    var vert_count: Int
    var verts: Pointer[Float32, MutUntrackedOrigin]
    var fb_w: Int
    var fb_h: Int
    var win_w: Int              # SDL window size (logical coords: mouse)
    var win_h: Int
    var scale: Float64          # layout scale (pixels per design unit)
    var scale_mult: Float64     # user multiplier on the monitor auto-scale
    # layout rects (x, y, w, h) -- filled during rebuild
    var r_track: Rect
    var r_track2: Rect
    var r_minus: Rect
    var r_plus: Rect
    var r_resume: Rect
    var r_exit: Rect
    # window-mode segmented buttons (WINDOWED / MAXIMIZED / FULLSCREEN)
    var r_win0: Rect
    var r_win1: Rect
    var r_win2: Rect
    var win_mode: Int    # mirror of the live window mode (0/1/2)

    # ---- in-game HUD state (separate mesh, same vertex scratch) ----
    var hud_mesh: Int
    var hud_vert_count: Int
    var hud_sel: Int          # selected hotbar block id (cached)
    var hud_stage: Int        # cached dig stage (0..9)
    var hud_w: Int            # framebuffer size the HUD was built for
    var hud_h: Int

    def __init__(out self) raises:
        self.open = False
        self.render_dist = RENDER_DIST_CHUNKS_MIN
        self.exit_requested = False
        self.drag = False
        self.drag2 = False
        self.dirty = True
        self.pipe = 0
        self.mesh = 0
        self.vert_count = 0
        self.verts = mem_malloc_f32(UI_SCRATCH_FLOATS)
        var (w, h) = vke_fb_size()
        self.fb_w = w
        self.fb_h = h
        var (ww, wh) = vke_window_size()
        # defensive: a zero window size (no window?) falls back to fb
        self.win_w = ww if ww > 0 else w
        self.win_h = wh if wh > 0 else h
        self.scale = 1.0
        self.scale_mult = 1.0
        self.drag2_t0 = 0.0
        self.drag2_fx0 = 0.0
        self.drag2_tw0 = 1.0
        # GUI scale preference: the persisted value (options.txt, set by
        # this menu) first; VKE_UI_SCALE=<percent> (test/startup default)
        # when nothing was saved yet
        var pct = 0
        try:
            var v = vke_config_read_int(String("gui_scale"), 0)
            if v > 0:
                pct = v
        except:
            pass
        if pct <= 0:
            try:
                var v2 = vke_env_int("VKE_UI_SCALE")
                if v2 > 0:
                    pct = v2
            except:
                pass
        if pct > 0:
            var m = Float64(pct) / 100.0
            if m < UI_MULT_MIN:
                m = UI_MULT_MIN
            if m > UI_MULT_MAX:
                m = UI_MULT_MAX
            self.scale_mult = m
        self.r_track = Rect(0.0, 0.0, 0.0, 0.0)
        self.r_track2 = Rect(0.0, 0.0, 0.0, 0.0)
        self.r_minus = Rect(0.0, 0.0, 0.0, 0.0)
        self.r_plus = Rect(0.0, 0.0, 0.0, 0.0)
        self.r_resume = Rect(0.0, 0.0, 0.0, 0.0)
        self.r_exit = Rect(0.0, 0.0, 0.0, 0.0)
        self.r_win0 = Rect(0.0, 0.0, 0.0, 0.0)
        self.r_win1 = Rect(0.0, 0.0, 0.0, 0.0)
        self.r_win2 = Rect(0.0, 0.0, 0.0, 0.0)
        # current window mode: read from the live window (main.mojo may
        # also re-sync it after a startup option or the F11 hotkey)
        self.win_mode = 0
        try:
            self.win_mode = vke_window_mode()
        except:
            pass
        self.hud_mesh = 0
        self.hud_vert_count = 0
        self.hud_sel = -1
        self.hud_stage = -1
        self.hud_w = 0
        self.hud_h = 0

    def refresh_size(mut self) raises:
        # re-poll both sizes every frame: the swapchain is recreated on
        # window moves/resizes/HiDPI changes, and a stale extent would
        # both mis-place the layout and scale it by old/new (a shrunk
        # menu pinned to the top-left). Cheap: two FFI calls.
        var (w, h) = vke_fb_size()
        var (ww, wh) = vke_window_size()
        if ww <= 0 or wh <= 0:
            ww = w
            wh = h
        if w != self.fb_w or h != self.fb_h \
           or ww != self.win_w or wh != self.win_h:
            self.fb_w = w
            self.fb_h = h
            self.win_w = ww
            self.win_h = wh
            self.dirty = True

    def build(mut self, pipe: Int) raises:
        self.pipe = pipe
        self.dirty = True

    def sync_rd(mut self, rd: Int):
        # world is the source of truth; slider follows
        if rd != self.render_dist:
            self.render_dist = rd
            self.dirty = True

    def sync_win_mode(mut self, mode: Int):
        # window is the source of truth; the segmented buttons follow
        # (called at startup and after the F11 hotkey flips fullscreen)
        if mode >= VKE_WINDOW_WINDOWED and mode <= VKE_WINDOW_FULLSCREEN:
            if mode != self.win_mode:
                self.win_mode = mode
                self.dirty = True

    def toggle(mut self) -> Bool:
        # returns the new open state (main switches the mouse mode)
        self.open = not self.open
        self.dirty = True
        self.drag = False
        self.drag2 = False
        return self.open

    # ---- vertex emission ----

    def _vert(mut self, x: Float64, y: Float64, u: Float64, v: Float64,
              r: Float64, g: Float64, b: Float64, a: Float64):
        var i = self.vert_count * 8
        self.verts[unsafe_offset=i] = Float32(x)
        self.verts[unsafe_offset=i + 1] = Float32(y)
        self.verts[unsafe_offset=i + 2] = Float32(u)
        self.verts[unsafe_offset=i + 3] = Float32(v)
        self.verts[unsafe_offset=i + 4] = Float32(r)
        self.verts[unsafe_offset=i + 5] = Float32(g)
        self.verts[unsafe_offset=i + 6] = Float32(b)
        self.verts[unsafe_offset=i + 7] = Float32(a)
        self.vert_count += 1

    def _rect(mut self, x: Float64, y: Float64, w: Float64, h: Float64,
              r: Float64, g: Float64, b: Float64, a: Float64):
        # two CCW triangles; uv sentinel (-1,-1) = solid color in ui.frag
        var x1 = x + w
        var y1 = y + h
        self._vert(x, y, -1.0, -1.0, r, g, b, a)
        self._vert(x, y1, -1.0, -1.0, r, g, b, a)
        self._vert(x1, y1, -1.0, -1.0, r, g, b, a)
        self._vert(x, y, -1.0, -1.0, r, g, b, a)
        self._vert(x1, y1, -1.0, -1.0, r, g, b, a)
        self._vert(x1, y, -1.0, -1.0, r, g, b, a)

    def _rect_border(mut self, x: Float64, y: Float64, w: Float64,
                     h: Float64, t: Float64, r: Float64, g: Float64,
                     b: Float64, a: Float64):
        # 4 border strips (cheap 2px frame around panel/buttons)
        self._rect(x, y, w, t, r, g, b, a)
        self._rect(x, y + h - t, w, t, r, g, b, a)
        self._rect(x, y, t, h, r, g, b, a)
        self._rect(x + w - t, y, t, h, r, g, b, a)

    def _glyph(mut self, code: Int, x: Float64, y: Float64, s: Float64,
               r: Float64, g: Float64, b: Float64, a: Float64):
        # one quad into the atlas cell for `code`
        if code <= FONT_FIRST or code > FONT_LAST:
            return    # space (and anything missing): advance only
        var cell = code - FONT_FIRST
        var col = cell % FONT_COLS
        var row = cell // FONT_COLS
        var aw = Float64(FONT_COLS * FONT_CELL)
        var ah = Float64(FONT_ROWS * FONT_CELL)
        var u0 = (Float64(col) * FONT_CELL + 1.0) / aw
        var v0 = (Float64(row) * FONT_CELL + 1.0) / ah
        var u1 = (Float64(col) * FONT_CELL + Float64(FONT_CELL) - 1.0) / aw
        var v1 = (Float64(row) * FONT_CELL + Float64(FONT_CELL) - 1.0) / ah
        var x1 = x + Float64(FONT_CELL - 2) * s
        var y1 = y + Float64(FONT_CELL - 2) * s
        self._vert(x, y, u0, v0, r, g, b, a)
        self._vert(x, y1, u0, v1, r, g, b, a)
        self._vert(x1, y1, u1, v1, r, g, b, a)
        self._vert(x, y, u0, v0, r, g, b, a)
        self._vert(x1, y1, u1, v1, r, g, b, a)
        self._vert(x1, y, u1, v0, r, g, b, a)

    def _text(mut self, s: String, x: Float64, y: Float64, scale: Float64,
              r: Float64, g: Float64, b: Float64, a: Float64):
        # draws s at (x, y)
        var cx = x
        var n = s.byte_length()
        for i in range(n):
            var code = ord(s[byte=i])
            self._glyph(code, cx, y, scale, r, g, b, a)
            cx += Float64(FONT_ADV) * scale

    def _text_width(self, s: String, scale: Float64) -> Float64:
        return (Float64(s.byte_length()) - 1.0) * Float64(FONT_ADV) * scale \
            + Float64(FONT_CELL - 2) * scale

    def _text_centered(mut self, s: String, mid_x: Float64, y: Float64,
                       scale: Float64, r: Float64, g: Float64, b: Float64,
                       a: Float64) raises:
        self._text(s, mid_x - self._text_width(s, scale) * 0.5, y, scale,
                   r, g, b, a)

    def _hit(self, mx: Float64, my: Float64, rect: Rect) -> Bool:
        return mx >= rect[0] and mx < rect[0] + rect[2] \
            and my >= rect[1] and my < rect[1] + rect[3]

    # ---- input ----

    def handle(mut self, mx: Int, my: Int, bits: Int, lheld: Bool) raises \
        -> UIResult:
        # called once per frame while the menu is open; bits are the
        # vke_poll_events() event bits (LCLICK = pressed this frame)
        #
        # mx/my come from SDL_GetMouseState() in WINDOW coordinates; the
        # layout rects live in FRAMEBUFFER coordinates. On HiDPI desktops
        # the two differ (e.g. a 1600x900-logical window rendering into a
        # 3200x1800 swapchain), so map first -- identity when they match.
        var res = UIResult()
        if not self.open:
            return res
        self.refresh_size()
        var fx = Float64(mx) * Float64(self.fb_w) / Float64(self.win_w)
        var fy = Float64(my) * Float64(self.fb_h) / Float64(self.win_h)

        if (bits & VKE_EVT_LCLICK) != 0:
            if self._hit(fx, fy, self.r_minus):
                if self.render_dist > RENDER_DIST_CHUNKS_MIN:
                    self.render_dist -= 1
                    res.rd_changed = True
                    res.rd = self.render_dist
                    self.dirty = True
            elif self._hit(fx, fy, self.r_plus):
                if self.render_dist < RENDER_DIST_CHUNKS_MAX:
                    self.render_dist += 1
                    res.rd_changed = True
                    res.rd = self.render_dist
                    self.dirty = True
            elif self._hit(fx, fy, self.r_track):
                self.drag = True
                self._set_rd_from_slider(fx, res)
            elif self._hit(fx, fy, self.r_track2):
                self.drag2 = True
                # one-shot jump to the click position, then freeze the
                # drag anchor (see UIState.drag2_t0) so the subsequent
                # drag follows the mouse without fighting the resize
                self._set_mult_from_slider(fx, res)
                self.drag2_t0 = (self.scale_mult - UI_MULT_MIN) \
                    / (UI_MULT_MAX - UI_MULT_MIN)
                self.drag2_fx0 = fx
                self.drag2_tw0 = self.r_track2[2]
            elif self._hit(fx, fy, self.r_win0):
                self._pick_win_mode(VKE_WINDOW_WINDOWED, res)
            elif self._hit(fx, fy, self.r_win1):
                self._pick_win_mode(VKE_WINDOW_MAXIMIZED, res)
            elif self._hit(fx, fy, self.r_win2):
                self._pick_win_mode(VKE_WINDOW_FULLSCREEN, res)
            elif self._hit(fx, fy, self.r_resume):
                self.open = False      # RESUME
                self.dirty = True
            elif self._hit(fx, fy, self.r_exit):
                res.exit = True        # EXIT GAME

        if self.drag:
            if lheld:
                self._set_rd_from_slider(fx, res)
            else:
                self.drag = False
        if self.drag2:
            if lheld:
                self._set_mult_from_anchor(fx, res)
            else:
                self.drag2 = False
        return res

    def _set_rd_from_slider(mut self, fx: Float64, mut res: UIResult):
        var t = (fx - self.r_track[0]) / self.r_track[2]
        if t < 0.0:
            t = 0.0
        if t > 1.0:
            t = 1.0
        var v = RENDER_DIST_CHUNKS_MIN + Int(
            floor(t * Float64(RENDER_DIST_CHUNKS_MAX - RENDER_DIST_CHUNKS_MIN)
                  + 0.5)
        )
        if v != self.render_dist:
            self.render_dist = v
            res.rd_changed = True
            res.rd = v
            self.dirty = True

    def _set_mult_from_slider(mut self, fx: Float64, mut res: UIResult):
        # absolute mapping (click jump): track fraction from the mouse
        # position through the CURRENT track geometry
        var t = (fx - self.r_track2[0]) / self.r_track2[2]
        self._apply_mult(t, res)

    def _set_mult_from_anchor(mut self, fx: Float64, mut res: UIResult):
        # drag mapping: mouse DELTAS relative to the mousedown anchor
        # (frozen track geometry) -- independent of the live panel
        # resize the drag itself causes
        var t = self.drag2_t0 + (fx - self.drag2_fx0) / self.drag2_tw0
        self._apply_mult(t, res)

    def _apply_mult(mut self, mut t: Float64, mut res: UIResult):
        if t < 0.0:
            t = 0.0
        if t > 1.0:
            t = 1.0
        var m = UI_MULT_MIN + t * (UI_MULT_MAX - UI_MULT_MIN)
        var step = Int(floor(m * 20.0 + 0.5))    # nearest 0.05
        m = Float64(step) / 20.0
        if m != self.scale_mult:
            self.scale_mult = m
            self.dirty = True
            res.gui_scale_pct = Int(floor(m * 100.0 + 0.5))

    def _fmt_scale(self, m: Float64) -> String:
        # "1.25x"-style label for the GUI-scale multiplier
        var hund = Int(floor(m * 100.0 + 0.5))
        var rem = hund % 100
        var out = String(hund // 100) + String(".")
        if rem < 10:
            out += String("0")
        out += String(rem) + String("x")
        return out

    def _pick_win_mode(mut self, mode: Int, mut res: UIResult):
        # window-mode segmented button: report the pick (main.mojo
        # applies it to the live window + persists it) and highlight it
        if mode != self.win_mode:
            self.win_mode = mode
            res.win_mode = mode
            self.dirty = True

    # ---- buttons ----

    def _button(mut self, x: Float64, y: Float64, w: Float64, h: Float64,
                label: String, fill_r: Float64, fill_g: Float64,
                fill_b: Float64) raises:
        var s = self.scale
        self._rect(x, y, w, h, fill_r, fill_g, fill_b, 1.0)
        self._rect_border(x, y, w, h, 2.0 * s, 0.14, 0.14, 0.16, 1.0)
        var lw = self._text_width(label, s)
        self._text(label, x + w * 0.5 - lw * 0.5,
                   y + h * 0.5 - Float64(FONT_CELL - 2) * s * 0.5,
                   s, 0.94, 0.95, 0.96, 1.0)

    # ---- mesh rebuild ----

    def rebuild(mut self) raises:
        # bake the whole menu into the vertex buffer
        self.vert_count = 0
        var w = Float64(self.fb_w)
        var h = Float64(self.fb_h)

        # GUI scale: the monitor-dependent auto-scale (design proportion,
        # e.g. ~1.12 on a 1632x918 window) times the user's slider
        # multiplier, clamped so the panel ALWAYS fits the framebuffer
        # (panel 780x740 design units + margin) no matter the slider.
        var auto_s = min(w / DESIGN_W, h / DESIGN_H)
        var s = auto_s * self.scale_mult
        var s_fit = min(w / 820.0, h / 780.0)
        s = max(UI_MULT_MIN, min(s, s_fit, UI_SCALE_MAX))
        self.scale = s

        # dim the world behind the menu
        self._rect(0.0, 0.0, w, h, 0.03, 0.03, 0.05, 0.62)

        # panel + frame
        var pw = 780.0 * s
        var ph = 740.0 * s
        var px = (w - pw) * 0.5
        var py = (h - ph) * 0.5
        self._rect(px, py, pw, ph, 0.07, 0.08, 0.10, 0.96)
        self._rect_border(px, py, pw, ph, 2.0 * s, 0.48, 0.49, 0.53, 1.0)

        var midx = px + pw * 0.5

        # title
        self._text_centered(String("GAME PAUSED"), midx, py + 34.0 * s, 2.0 * s,
                            0.92, 0.93, 0.95, 1.0)
        self._text_centered(String("SETTINGS"), midx, py + 92.0 * s, s,
                            0.62, 0.64, 0.68, 1.0)

        # ---- render distance row ----
        var rowy = py + 152.0 * s
        self._text(String("Render Distance"), px + 44.0 * s, rowy, s,
                   0.85, 0.86, 0.88, 1.0)
        var val = String("") + String(self.render_dist) + String(" chunks")
        var vw = self._text_width(val, s)
        self._text(val, px + pw - 44.0 * s - vw, rowy, s,
                   0.55, 0.85, 0.55, 1.0)

        # - / + steppers
        var bs = 44.0 * s
        var my_ = rowy + 58.0 * s
        self.r_minus = Rect(px + 44.0 * s, my_, bs, bs)
        self._button(px + 44.0 * s, my_, bs, bs, String("-"),
                     0.30, 0.31, 0.34)
        self.r_plus = Rect(px + pw - 44.0 * s - bs, my_, bs, bs)
        self._button(px + pw - 44.0 * s - bs, my_, bs, bs, String("+"),
                     0.30, 0.31, 0.34)

        # slider track + fill + handle
        var tx = px + 44.0 * s + bs + 26.0 * s
        var tw = pw - 2.0 * (44.0 * s + bs + 26.0 * s)
        var ty = my_ + bs * 0.5 - 7.0 * s
        self.r_track = Rect(tx, ty - 14.0 * s, tw, 42.0 * s)
        self._rect(tx, ty, tw, 14.0 * s, 0.13, 0.14, 0.16, 1.0)
        var frac = Float64(self.render_dist - RENDER_DIST_CHUNKS_MIN) \
            / Float64(RENDER_DIST_CHUNKS_MAX - RENDER_DIST_CHUNKS_MIN)
        self._rect(tx, ty, tw * frac, 14.0 * s, 0.36, 0.66, 0.36, 1.0)
        var hx = tx + tw * frac - 9.0 * s
        self._rect(hx, ty - 8.0 * s, 18.0 * s, 30.0 * s, 0.88, 0.89, 0.91, 1.0)

        # range hints under the slider
        var lo = String("") + String(RENDER_DIST_CHUNKS_MIN)
        var hi = String("") + String(RENDER_DIST_CHUNKS_MAX)
        self._text(lo, tx, ty + 20.0 * s, s, 0.5, 0.52, 0.55, 1.0)
        self._text(hi, tx + tw - self._text_width(hi, s), ty + 20.0 * s, s,
                   0.5, 0.52, 0.55, 1.0)

        # ---- gui scale row ----
        # a multiplier on the monitor auto-scale; the whole menu (this
        # panel included) resizes live as it is dragged
        var rowy2 = py + 300.0 * s
        self._text(String("GUI Scale"), px + 44.0 * s, rowy2, s,
                   0.85, 0.86, 0.88, 1.0)
        var val2 = self._fmt_scale(self.scale_mult)
        var vw2 = self._text_width(val2, s)
        self._text(val2, px + pw - 44.0 * s - vw2, rowy2, s,
                   0.55, 0.85, 0.55, 1.0)

        # full-width slider track + fill + handle
        var tx2 = px + 44.0 * s
        var tw2 = pw - 88.0 * s
        var ty2 = rowy2 + 58.0 * s + bs * 0.5 - 7.0 * s
        self.r_track2 = Rect(tx2, ty2 - 14.0 * s, tw2, 42.0 * s)
        self._rect(tx2, ty2, tw2, 14.0 * s, 0.13, 0.14, 0.16, 1.0)
        var frac2 = (self.scale_mult - UI_MULT_MIN) \
            / (UI_MULT_MAX - UI_MULT_MIN)
        self._rect(tx2, ty2, tw2 * frac2, 14.0 * s, 0.36, 0.55, 0.82, 1.0)
        var hx2 = tx2 + tw2 * frac2 - 9.0 * s
        self._rect(hx2, ty2 - 8.0 * s, 18.0 * s, 30.0 * s,
                   0.88, 0.89, 0.91, 1.0)

        # range hints under the slider
        var lo2 = self._fmt_scale(UI_MULT_MIN)
        var hi2 = self._fmt_scale(UI_MULT_MAX)
        self._text(lo2, tx2, ty2 + 20.0 * s, s, 0.5, 0.52, 0.55, 1.0)
        self._text(hi2, tx2 + tw2 - self._text_width(hi2, s),
                   ty2 + 20.0 * s, s, 0.5, 0.52, 0.55, 1.0)

        # ---- window mode row ----
        # three segmented buttons: WINDOWED / MAXIMIZED / FULLSCREEN (the
        # current one is highlighted green); clicking reports the pick
        # through UIResult and main.mojo applies + persists it. F11 also
        # toggles fullscreen at any time (main.mojo).
        var rowy3 = py + 448.0 * s
        self._text(String("Window"), px + 44.0 * s, rowy3, s,
                   0.85, 0.86, 0.88, 1.0)
        var bwx = 190.0 * s
        var bwh = 46.0 * s
        var bw_gap = 14.0 * s
        var bx3 = px + pw - 44.0 * s - (bwx * 3.0 + bw_gap * 2.0)
        var by3 = rowy3 + 46.0 * s
        self.r_win0 = Rect(bx3, by3, bwx, bwh)
        self.r_win1 = Rect(bx3 + bwx + bw_gap, by3, bwx, bwh)
        self.r_win2 = Rect(bx3 + 2.0 * (bwx + bw_gap), by3, bwx, bwh)
        var fr = 0.30
        var fg = 0.31
        var fb = 0.34
        if self.win_mode == 0:
            fr = 0.33
            fg = 0.50
            fb = 0.33
        self._button(bx3, by3, bwx, bwh, String("WINDOWED"), fr, fg, fb)
        fr = 0.30
        fg = 0.31
        fb = 0.34
        if self.win_mode == 1:
            fr = 0.33
            fg = 0.50
            fb = 0.33
        self._button(bx3 + bwx + bw_gap, by3, bwx, bwh, String("MAXIMIZED"),
                     fr, fg, fb)
        fr = 0.30
        fg = 0.31
        fb = 0.34
        if self.win_mode == 2:
            fr = 0.33
            fg = 0.50
            fb = 0.33
        self._button(bx3 + 2.0 * (bwx + bw_gap), by3, bwx, bwh,
                     String("FULLSCREEN"), fr, fg, fb)

        # ---- buttons ----
        var bw = 340.0 * s
        var bh = 56.0 * s
        var bx = midx - bw * 0.5
        self.r_resume = Rect(bx, py + 570.0 * s, bw, bh)
        self._button(bx, py + 570.0 * s, bw, bh, String("RESUME"),
                     0.30, 0.31, 0.34)
        self.r_exit = Rect(bx, py + 570.0 * s + bh + 20.0 * s, bw, bh)
        self._button(bx, py + 570.0 * s + bh + 20.0 * s, bw, bh,
                     String("EXIT GAME"), 0.42, 0.16, 0.15)

        # footer hints
        self._text_centered(
            String("ESC resume | F11 fullscreen | sliders: drag / - +"),
            midx, py + ph - 46.0 * s, s, 0.55, 0.57, 0.60, 1.0,
        )

        # upload (no fence wait: a torn menu frame is preferable to a
        # per-drag stall; capacity was sized at create time)
        var bytes = self.vert_count * 8 * 4
        if self.mesh == 0:
            self.mesh = vke_mesh_create_f32(self.verts, bytes,
                                            self.vert_count)
        else:
            vke_mesh_replace_f32_unsync(self.mesh, self.verts, bytes,
                                        self.vert_count)
        self.dirty = False

    # ---- in-game HUD (Minecraft-style hotbar + dig progress) ----

    def build_hud(mut self, sel: Int, progress: Float64,
                  breaking: Bool) raises:
        # bake the HUD into its own (small) dynamic mesh: a 7-slot hotbar
        # (keys 1..7), the selected block's name and, while digging, a
        # progress bar + block name. Uses the same vertex scratch and
        # emitters as the menu; the menu rebuild resets vert_count, so
        # the two meshes never share a frame's emission.
        self.vert_count = 0
        var w = Float64(self.fb_w)
        var h = Float64(self.fb_h)
        var auto_s = min(w / DESIGN_W, h / DESIGN_H)
        var s = auto_s * self.scale_mult
        s = max(UI_MULT_MIN, min(s, UI_SCALE_MAX, 1.2))   # HUD stays small

        # hotbar panel + slots, centered at the bottom
        var slot = HUD_SLOT * s
        var gap = HUD_GAP * s
        var bar_w = Float64(HUD_SLOTS) * slot + Float64(HUD_SLOTS - 1) * gap
        var x0 = (w - bar_w) * 0.5
        var y0 = h - HUD_MARGIN * s - slot
        self._rect(x0 - 8.0 * s, y0 - 8.0 * s, bar_w + 16.0 * s,
                   slot + 16.0 * s, 0.04, 0.04, 0.06, 0.55)
        var stage = Int(floor(min(1.0, max(0.0, progress)) * 10.0))
        for i in range(HUD_SLOTS):
            var id = SAND + i
            var sx = x0 + Float64(i) * (slot + gap)
            if id == sel:
                self._rect(sx, y0, slot, slot, 0.30, 0.32, 0.35, 0.95)
                self._rect_border(sx, y0, slot, slot, 2.0 * s,
                                  0.95, 0.96, 0.98, 1.0)
            else:
                self._rect(sx, y0, slot, slot, 0.13, 0.14, 0.16, 0.90)
                self._rect_border(sx, y0, slot, slot, 2.0 * s,
                                  0.30, 0.31, 0.34, 1.0)
            var code = hud_block_code(id)
            var cw = self._text_width(code, 0.75 * s)
            self._text(code, sx + slot * 0.5 - cw * 0.5,
                       y0 + slot * 0.5 - Float64(FONT_CELL - 2) * 0.75 * s
                           * 0.5,
                       0.75 * s, 0.88, 0.89, 0.91, 1.0)
            var key = String("") + String(i + 1)
            self._text(key, sx + 4.0 * s, y0 + 2.0 * s, 0.45 * s,
                       0.45, 0.47, 0.50, 1.0)

        # selected block name above the hotbar
        var name = String("Block: ") + hud_block_name(sel)
        self._text_centered(name, w * 0.5, y0 - 40.0 * s, s,
                            0.92, 0.93, 0.95, 1.0)

        # ---- cross-hair (Minecraft-style plus at the EXACT frame center) ----
        # The dig/place ray (voxel_handler.ray_cast) starts at the camera
        # and follows cam.forward -- the geometric center of the screen.
        # Without a marker the exact aim point was invisible, which made
        # block targeting feel buggy and inconsistent; the cross-hair now
        # shows precisely where interaction is calculated from. A dark
        # shadow behind the white bars keeps it visible against both the
        # sky and bright terrain.
        var ccx = w * 0.5
        var ccy = h * 0.5
        var arm = 5.0 * s            # half length of one cross arm
        var th = 1.0 * s             # half thickness of the white bars
        if th < 1.0:
            th = 1.0
        # shadow (slightly larger, translucent black)
        self._rect(ccx - arm - 1.0 * s, ccy - th - 1.0 * s,
                   2.0 * arm + 2.0 * s, 2.0 * th + 2.0 * s,
                   0.0, 0.0, 0.0, 0.28)
        self._rect(ccx - th - 1.0 * s, ccy - arm - 1.0 * s,
                   2.0 * th + 2.0 * s, 2.0 * arm + 2.0 * s,
                   0.0, 0.0, 0.0, 0.28)
        # white cross bars
        self._rect(ccx - arm, ccy - th, 2.0 * arm, 2.0 * th,
                   0.95, 0.95, 0.95, 0.92)
        self._rect(ccx - th, ccy - arm, 2.0 * th, 2.0 * arm,
                   0.95, 0.95, 0.95, 0.92)

        # dig progress bar (while LMB digging is in progress)
        if breaking:
            var bw = 240.0 * s
            var bh = 10.0 * s
            var bx = (w - bw) * 0.5
            var by = y0 - 22.0 * s
            self._rect(bx, by, bw, bh, 0.06, 0.06, 0.08, 0.85)
            self._rect(bx + 1.5 * s, by + 1.5 * s,
                       (bw - 3.0 * s) * progress, bh - 3.0 * s,
                       0.36, 0.66, 0.36, 1.0)

        var bytes = self.vert_count * 8 * 4
        if self.hud_mesh == 0:
            self.hud_mesh = vke_mesh_create_f32(self.verts, bytes,
                                                self.vert_count)
        else:
            vke_mesh_replace_f32_unsync(self.hud_mesh, self.verts, bytes,
                                        self.vert_count)
        self.hud_vert_count = self.vert_count
        self.hud_sel = sel
        self.hud_stage = stage
        self.hud_w = self.fb_w
        self.hud_h = self.fb_h

    def render_hud(mut self, handler: VoxelHandler) raises:
        # called every frame while the ESC menu is CLOSED (scene.render):
        # rebuild only when the displayed state changes (selection, dig
        # stage, framebuffer size, or an active dig animating the bar)
        self.refresh_size()
        var sel = handler.new_voxel_id
        var progress = handler.break_progress
        if progress < 0.0:
            progress = 0.0
        if progress > 1.0:
            progress = 1.0
        var breaking = progress > 0.0
        var stage = Int(floor(progress * 10.0))
        if self.hud_mesh == 0 or sel != self.hud_sel \
            or stage != self.hud_stage or breaking \
            or self.hud_w != self.fb_w or self.hud_h != self.fb_h:
            self.build_hud(sel, progress, breaking)
        vke_pipeline_bind(self.pipe)
        vke_push_misc(
            Float32(1.0 / Float64(self.fb_w)),
            Float32(1.0 / Float64(self.fb_h)),
            0.0, 0.0,
        )
        vke_mesh_draw(self.hud_mesh, self.hud_vert_count)

    # ---- render ----

    def render(mut self) raises:
        if not self.open:
            return
        # catch swapchain/window size changes every frame (resize, HiDPI,
        # monitor switch) before laying out or uploading anything
        self.refresh_size()
        if self.dirty:
            self.rebuild()
        vke_pipeline_bind(self.pipe)
        vke_push_misc(
            Float32(1.0 / Float64(self.fb_w)),
            Float32(1.0 / Float64(self.fb_h)),
            0.0, 0.0,
        )
        vke_mesh_draw(self.mesh, self.vert_count)
