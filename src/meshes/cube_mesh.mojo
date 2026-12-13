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


# SELECTION-BOX REWORK: the block outline under the crosshair is now a
# WIREFRAME cube (12 edges = 24 vertices) drawn through the LINE_LIST
# "voxel_marker" pipeline (VKE_PIPE_LINES) -- a thin 1-px black box,
# Minecraft-style. The old textured cube (frame.png + additive red
# tint) drew its edges as texture borders, which thinned out and
# dropped out at grazing angles ("doesn't always show clearly, or at
# all on some edges of blocks"). Geometry lines cannot drop out.
comptime LINE_CUBE_VERT_COUNT = 24


def line_cube_vertex_data() raises -> Pointer[Float32, MutUntrackedOrigin]:
    # the 12 edges of the unit cube as consecutive vertex pairs, in the
    # pipeline's 5-float layout (u, v unused for lines, x, y, z in [0,1])
    #   bottom ring, top ring, then the 4 vertical edges
    var table = [
        # bottom ring (y = 0)
        0, 0, 0, 0, 0,   1, 0, 1, 0, 0,
        1, 0, 1, 0, 0,   1, 0, 1, 0, 1,
        1, 0, 1, 0, 1,   0, 0, 0, 0, 1,
        0, 0, 0, 0, 1,   0, 0, 0, 0, 0,
        # top ring (y = 1)
        0, 0, 0, 1, 0,   1, 0, 1, 1, 0,
        1, 0, 1, 1, 0,   1, 0, 1, 1, 1,
        1, 0, 1, 1, 1,   0, 0, 0, 1, 1,
        0, 0, 0, 1, 1,   0, 0, 0, 1, 0,
        # vertical edges
        0, 0, 0, 0, 0,   0, 0, 0, 1, 0,
        1, 0, 1, 0, 0,   1, 0, 1, 1, 0,
        1, 0, 1, 0, 1,   1, 0, 1, 1, 1,
        0, 0, 0, 0, 1,   0, 0, 0, 1, 1,
    ]
    var data = vke_scratch_f32(LINE_CUBE_VERT_COUNT * 5 * 4)
    for i in range(LINE_CUBE_VERT_COUNT * 5):
        data[unsafe_offset=i] = Float32(table[i])
    return data


struct LineCubeMesh(ImplicitlyCopyable):
    var mesh: BaseMesh

    def __init__(out self):
        self.mesh = BaseMesh()

    def create(mut self) raises:
        self.mesh.count = LINE_CUBE_VERT_COUNT
        var data = line_cube_vertex_data()
        self.mesh.handle = vke_mesh_create_f32(
            data, LINE_CUBE_VERT_COUNT * 5 * 4, LINE_CUBE_VERT_COUNT
        )

    def render(self) raises:
        self.mesh.render()
