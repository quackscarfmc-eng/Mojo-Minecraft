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
