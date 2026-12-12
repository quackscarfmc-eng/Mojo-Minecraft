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
# The menu pauses the player (movement + mouse look) but keeps streaming
# the world and rendering the scene behind it. Interaction model:
#   ESC            -> toggle the menu (main.mojo)
#   click + drag   -> set the render distance (2..32 chunks)
#   - / + buttons  -> step the render distance by one chunk
#   RESUME         -> close the menu
#   EXIT GAME      -> quit (main.mojo exits the loop)

from std.math import floor

from settings import (
    RENDER_DIST_CHUNKS_MIN, RENDER_DIST_CHUNKS_MAX,
)
from vk import (
    vke_malloc_f32, vke_mesh_create_f32, vke_mesh_replace_f32_unsync,
    vke_mesh_draw, vke_fb_size, vke_pipeline_bind, vke_push_misc,
    vke_env_flag, VKE_EVT_LCLICK,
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

struct UIResult(ImplicitlyCopyable):
    var rd_changed: Bool
    var rd: Int
    var exit: Bool

    def __init__(out self):
        self.rd_changed = False
        self.rd = 0
        self.exit = False


struct UIState(ImplicitlyCopyable):
    var open: Bool
    var render_dist: Int        # chunks (mirrors World.render_dist_chunks)
    var exit_requested: Bool
    var drag: Bool              # slider handle held
    var dirty: Bool             # mesh needs a rebuild
    var pipe: Int               # "ui" pipeline handle (set by scene.build)
    var mesh: Int               # vertex buffer handle
    var vert_count: Int
    var verts: Pointer[Float32, MutUntrackedOrigin]
    var fb_w: Int
    var fb_h: Int
    # layout rects (x, y, w, h) -- filled during rebuild
    var r_track: Rect
    var r_minus: Rect
    var r_plus: Rect
    var r_resume: Rect
    var r_exit: Rect

    def __init__(out self) raises:
        self.open = False
        self.render_dist = RENDER_DIST_CHUNKS_MIN
        self.exit_requested = False
        self.drag = False
        self.dirty = True
        self.pipe = 0
        self.mesh = 0
        self.vert_count = 0
        self.verts = vke_malloc_f32(UI_SCRATCH_FLOATS)
        var (w, h) = vke_fb_size()
        self.fb_w = w
        self.fb_h = h
        self.r_track = Rect(0.0, 0.0, 0.0, 0.0)
        self.r_minus = Rect(0.0, 0.0, 0.0, 0.0)
        self.r_plus = Rect(0.0, 0.0, 0.0, 0.0)
        self.r_resume = Rect(0.0, 0.0, 0.0, 0.0)
        self.r_exit = Rect(0.0, 0.0, 0.0, 0.0)

    def build(mut self, pipe: Int) raises:
        self.pipe = pipe
        self.dirty = True

    def sync_rd(mut self, rd: Int):
        # world is the source of truth; slider follows
        if rd != self.render_dist:
            self.render_dist = rd
            self.dirty = True

    def toggle(mut self) -> Bool:
        # returns the new open state (main switches the mouse mode)
        self.open = not self.open
        self.dirty = True
        self.drag = False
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
              r: Float64, g: Float64, b: Float64, a: Float64) -> Float64:
        # draws s at (x, y), returns the x just past the last glyph
        var cx = x
        var n = s.byte_length()
        for i in range(n):
            var code = ord(s[byte=i])
            self._glyph(code, cx, y, scale, r, g, b, a)
            cx += Float64(FONT_ADV) * scale
        return cx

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
        var res = UIResult()
        if not self.open:
            return res
        var fx = Float64(mx)
        var fy = Float64(my)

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

    # ---- buttons ----

    def _button(mut self, x: Float64, y: Float64, w: Float64, h: Float64,
                label: String, fill_r: Float64, fill_g: Float64,
                fill_b: Float64) raises:
        self._rect(x, y, w, h, fill_r, fill_g, fill_b, 1.0)
        self._rect_border(x, y, w, h, 2.0, 0.14, 0.14, 0.16, 1.0)
        var lw = self._text_width(label, 1.0)
        self._text(label, x + w * 0.5 - lw * 0.5,
                   y + h * 0.5 - Float64(FONT_CELL - 2) * 0.5,
                   1.0, 0.94, 0.95, 0.96, 1.0)

    # ---- mesh rebuild ----

    def rebuild(mut self) raises:
        # bake the whole menu into the vertex buffer
        self.vert_count = 0
        var w = Float64(self.fb_w)
        var h = Float64(self.fb_h)

        # dim the world behind the menu
        self._rect(0.0, 0.0, w, h, 0.03, 0.03, 0.05, 0.62)

        # panel + frame
        var pw = 780.0
        var ph = 520.0
        var px = (w - pw) * 0.5
        var py = (h - ph) * 0.5
        self._rect(px, py, pw, ph, 0.07, 0.08, 0.10, 0.96)
        self._rect_border(px, py, pw, ph, 2.0, 0.48, 0.49, 0.53, 1.0)

        var midx = px + pw * 0.5

        # title
        self._text_centered(String("GAME PAUSED"), midx, py + 34.0, 2.0,
                            0.92, 0.93, 0.95, 1.0)
        self._text_centered(String("SETTINGS"), midx, py + 92.0, 1.0,
                            0.62, 0.64, 0.68, 1.0)

        # ---- render distance row ----
        var rowy = py + 152.0
        self._text(String("Render Distance"), px + 44.0, rowy, 1.0,
                   0.85, 0.86, 0.88, 1.0)
        var val = String("") + String(self.render_dist) + String(" chunks")
        var vw = self._text_width(val, 1.0)
        self._text(val, px + pw - 44.0 - vw, rowy, 1.0,
                   0.55, 0.85, 0.55, 1.0)

        # - / + steppers
        var bs = 44.0
        var my_ = rowy + 58.0
        self.r_minus = Rect(px + 44.0, my_, bs, bs)
        self._button(px + 44.0, my_, bs, bs, String("-"),
                     0.30, 0.31, 0.34)
        self.r_plus = Rect(px + pw - 44.0 - bs, my_, bs, bs)
        self._button(px + pw - 44.0 - bs, my_, bs, bs, String("+"),
                     0.30, 0.31, 0.34)

        # slider track + fill + handle
        var tx = px + 44.0 + bs + 26.0
        var tw = pw - 2.0 * (44.0 + bs + 26.0)
        var ty = my_ + bs * 0.5 - 7.0
        self.r_track = Rect(tx, ty - 14.0, tw, 42.0)
        self._rect(tx, ty, tw, 14.0, 0.13, 0.14, 0.16, 1.0)
        var frac = Float64(self.render_dist - RENDER_DIST_CHUNKS_MIN) \
            / Float64(RENDER_DIST_CHUNKS_MAX - RENDER_DIST_CHUNKS_MIN)
        self._rect(tx, ty, tw * frac, 14.0, 0.36, 0.66, 0.36, 1.0)
        var hx = tx + tw * frac - 9.0
        self._rect(hx, ty - 8.0, 18.0, 30.0, 0.88, 0.89, 0.91, 1.0)

        # range hints under the slider
        var lo = String("") + String(RENDER_DIST_CHUNKS_MIN)
        var hi = String("") + String(RENDER_DIST_CHUNKS_MAX)
        self._text(lo, tx, ty + 20.0, 1.0, 0.5, 0.52, 0.55, 1.0)
        self._text(hi, tx + tw - self._text_width(hi, 1.0), ty + 20.0, 1.0,
                   0.5, 0.52, 0.55, 1.0)

        # ---- buttons ----
        var bw = 340.0
        var bh = 56.0
        var bx = midx - bw * 0.5
        self.r_resume = Rect(bx, py + 288.0, bw, bh)
        self._button(bx, py + 288.0, bw, bh, String("RESUME"),
                     0.30, 0.31, 0.34)
        self.r_exit = Rect(bx, py + 288.0 + bh + 20.0, bw, bh)
        self._button(bx, py + 288.0 + bh + 20.0, bw, bh, String("EXIT GAME"),
                     0.42, 0.16, 0.15)

        # footer hints
        self._text_centered(
            String("ESC resume | drag slider or use - / + | F fly | LMB dig | RMB build"),
            midx, py + ph - 46.0, 1.0, 0.55, 0.57, 0.60, 1.0,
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

    # ---- render ----

    def render(mut self) raises:
        if not self.open:
            return
        if self.dirty:
            self.rebuild()
        vke_pipeline_bind(self.pipe)
        vke_push_misc(
            Float32(1.0 / Float64(self.fb_w)),
            Float32(1.0 / Float64(self.fb_h)),
            0.0, 0.0,
        )
        vke_mesh_draw(self.mesh, self.vert_count)
