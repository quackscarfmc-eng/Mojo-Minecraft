# meshes/cube_mesh.mojo -- translated from meshes/cube_mesh.py
#
# vbo_format '2f2 3f2' (half-floats) becomes float32 attributes
# (VKE_VFMT_F32_2_F32_3) -- same values, wider type; see README.
#
# REFACTOR: the old port expanded its indexed vertex/index tables
# through two helper functions and four heap allocations (which were
# never freed). The expanded result is a compile-time constant, so it
# is now one literal interleaved table -- (u, v, x, y, z) per vertex,
# 12 triangles = 36 vertices -- written straight into the scratch
# buffer: no helpers, no heap, no leak, byte-identical vertex stream.

from meshes.base_mesh import BaseMesh
from settings import SELECTION_BAR_T, SELECTION_BAR_MITER
from vk import vke_scratch_f32, vke_mesh_create_f32

comptime CUBE_VERT_COUNT = 36


def cube_vertex_data() raises -> Pointer[Float32, MutUntrackedOrigin]:
    # the original get_vertex_data() output, expanded once by hand:
    # the 4x2 tex table and the 8x3 position table interleaved through
    # the 12-triangle index tables into the pipeline's 5-float layout
    # (get_data2 used stride 2 for tex, get_data stride 3 for positions)
    var table = [
        0, 0, 0, 0, 1,  1, 1, 1, 1, 1,  0, 1, 0, 1, 1,
        0, 0, 0, 0, 1,  1, 0, 1, 0, 1,  1, 1, 1, 1, 1,
        0, 0, 1, 0, 1,  1, 1, 1, 1, 0,  1, 1, 1, 1, 1,
        0, 0, 1, 0, 1,  1, 0, 1, 0, 0,  1, 1, 1, 1, 0,
        0, 0, 1, 0, 0,  1, 0, 0, 0, 0,  1, 1, 0, 1, 0,
        1, 1, 0, 1, 0,  0, 1, 1, 1, 0,  0, 0, 1, 0, 0,
        1, 1, 0, 1, 1,  0, 1, 0, 1, 0,  0, 0, 0, 0, 0,
        1, 1, 0, 1, 1,  0, 0, 0, 0, 0,  1, 0, 0, 0, 1,
        0, 0, 0, 1, 1,  1, 1, 1, 1, 0,  0, 1, 0, 1, 0,
        0, 0, 0, 1, 1,  1, 0, 1, 1, 1,  1, 1, 1, 1, 0,
        0, 1, 0, 0, 1,  1, 0, 1, 0, 0,  1, 1, 1, 0, 1,
        0, 1, 0, 0, 1,  0, 0, 0, 0, 0,  1, 0, 1, 0, 0,
    ]
    var data = vke_scratch_f32(CUBE_VERT_COUNT * 5 * 4)
    for i in range(CUBE_VERT_COUNT * 5):
        data[unsafe_offset=i] = Float32(table[i])
    return data


struct CubeMesh(ImplicitlyCopyable):
    var mesh: BaseMesh

    def __init__(out self):
        self.mesh = BaseMesh()

    def create(mut self) raises:
        self.mesh.count = CUBE_VERT_COUNT
        var data = cube_vertex_data()
        self.mesh.handle = vke_mesh_create_f32(
            data, CUBE_VERT_COUNT * 5 * 4, CUBE_VERT_COUNT
        )

    def render(self) raises:
        self.mesh.render()


# SELECTION-BOX REWORK (v7, slimmed in v8): the block outline
# under the crosshair is a 3D frame -- 12 thin square-section
# BARS (0.02-block cross-section in v8, down from v7's 0.05),
# one centered on each cube edge, drawn as plain triangles through
# the (now triangle-topology) "voxel_marker" pipeline. Each bar
# STRADDLES the block surface: the outer half covers the outer
# strip of the block's own texture (the outline reads as a border
# drawn ON the face, not a hairline floating a few pixels above it),
# while the buried half is depth-hidden by the block itself. Edges
# pressed against solid neighbor blocks stay depth-occluded, like
# Minecraft's selection box. Bars of the three edge families carry
# slightly different cross-section offsets so no two bars ever share
# an exposed face plane where they meet at a corner (coplanar faces
# would z-fight); there is no depth-bias trickery and no reliance on
# the optional wideLines feature (the v6 2-px line still read as too
# faint, and GPUs without wideLines drew 1 px).
comptime FRAME_VERT_COUNT = 12 * 36


def _frame_emit_box(data: Pointer[Float32, MutUntrackedOrigin], base: Int,
                    x0: Float64, y0: Float64, z0: Float64,
                    x1: Float64, y1: Float64, z1: Float64) -> Int:
    # append one axis-aligned box (6 faces = 12 triangles = 36 vertices)
    # in the pipeline's 5-float (u, v, x, y, z) layout; u/v stay 0 (the
    # outline draws flat black). Winding does not matter: the outline
    # pipeline draws without back-face culling. Returns the next float
    # index. Corner bit convention: idx = bit_x | bit_y<<1 | bit_z<<2.
    var xs = [x0, x1]
    var ys = [y0, y1]
    var zs = [z0, z1]
    var quads = [
        3, 7, 6, 2,   # +Y
        0, 4, 5, 1,   # -Y
        1, 3, 7, 5,   # +X
        0, 2, 6, 4,   # -X
        4, 5, 7, 6,   # +Z
        0, 1, 3, 2,   # -Z
    ]
    var w = base
    for q in range(0, 6):
        var c0 = quads[q * 4]
        var c1 = quads[q * 4 + 1]
        var c2 = quads[q * 4 + 2]
        var c3 = quads[q * 4 + 3]
        var tri = [c0, c1, c2, c0, c2, c3]
        for k in range(0, 6):
            var idx = tri[k]
            data[unsafe_offset=w] = Float32(0.0)
            data[unsafe_offset=w + 1] = Float32(0.0)
            data[unsafe_offset=w + 2] = Float32(xs[idx & 1])
            data[unsafe_offset=w + 3] = Float32(ys[(idx >> 1) & 1])
            data[unsafe_offset=w + 4] = Float32(zs[(idx >> 2) & 1])
            w += 5
    return w


def selection_frame_vertex_data() raises -> Pointer[Float32, MutUntrackedOrigin]:
    # the 12 cube-edge bars around the unit cube [0,1]^3. Cross-section
    # half-sizes and length overshoots per family (t = SELECTION_BAR_T/2,
    # m = SELECTION_BAR_MITER), chosen so that along every axis the
    # three families expose pairwise DISTINCT face planes:
    #   X bars: cross (y, z) = (t, t);   length caps x = +-t
    #   Y bars: cross (x, z) = (t-m, t+m); length caps y = +-(t+m)
    #   Z bars: cross (x, y) = (t+m, t-m); length caps z = +-(t-m)
    var t = SELECTION_BAR_T * 0.5
    var m = SELECTION_BAR_MITER
    var data = vke_scratch_f32(FRAME_VERT_COUNT * 5 * 4)
    var base = 0
    # family X: 4 bars along x at each (y, z) block edge
    for ey in range(0, 2):
        for ez in range(0, 2):
            var y0 = Float64(ey) - t
            var y1 = Float64(ey) + t
            var z0 = Float64(ez) - t
            var z1 = Float64(ez) + t
            base = _frame_emit_box(data, base, -t, y0, z0, 1.0 + t, y1, z1)
    # family Y: 4 vertical bars at each (x, z) block edge
    for ex in range(0, 2):
        for ez in range(0, 2):
            var x0 = Float64(ex) - (t - m)
            var x1 = Float64(ex) + (t - m)
            var z0 = Float64(ez) - (t + m)
            var z1 = Float64(ez) + (t + m)
            base = _frame_emit_box(data, base, x0, -(t + m), z0,
                                   x1, 1.0 + (t + m), z1)
    # family Z: 4 bars along z at each (x, y) block edge
    for ex in range(0, 2):
        for ey in range(0, 2):
            var x0 = Float64(ex) - (t + m)
            var x1 = Float64(ex) + (t + m)
            var y0 = Float64(ey) - (t - m)
            var y1 = Float64(ey) + (t - m)
            base = _frame_emit_box(data, base, x0, y0, -(t - m),
                                   x1, y1, 1.0 + (t - m))
    return data


struct SelectionFrameMesh(ImplicitlyCopyable):
    var mesh: BaseMesh

    def __init__(out self):
        self.mesh = BaseMesh()

    def create(mut self) raises:
        self.mesh.count = FRAME_VERT_COUNT
        var data = selection_frame_vertex_data()
        self.mesh.handle = vke_mesh_create_f32(
            data, FRAME_VERT_COUNT * 5 * 4, FRAME_VERT_COUNT
        )

    def render(self) raises:
        self.mesh.render()
