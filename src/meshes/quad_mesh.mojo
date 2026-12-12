# meshes/quad_mesh.mojo -- translated from meshes/quad_mesh.py
#
# vbo_format '2u1 3u1' (uint8 tex coords + uint8 positions) becomes
# float32 attributes (VKE_VFMT_F32_2_F32_3): same 0/1 values, wider
# types; see shaders/water.vert and README.
#
# REFACTOR: the quad is a compile-time constant, so it is now one
# literal interleaved table written straight into the scratch buffer
# (the old version filled the scratch twice through two separate
# temporary arrays).

from meshes.base_mesh import BaseMesh
from vk import vke_scratch_f32, vke_mesh_create_f32

comptime QUAD_VERT_COUNT = 6


def quad_vertex_data() raises -> Pointer[Float32, MutUntrackedOrigin]:
    # tex coords: (0,0) (1,1) (1,0) (0,0) (0,1) (1,1)
    # positions:  (0,0,0) (1,0,1) (1,0,0) (0,0,0) (0,0,1) (1,0,1)
    var table = [
        0, 0, 0, 0, 0,
        1, 1, 1, 0, 1,
        1, 0, 1, 0, 0,
        0, 0, 0, 0, 0,
        0, 1, 0, 0, 1,
        1, 1, 1, 0, 1,
    ]
    var data = vke_scratch_f32(QUAD_VERT_COUNT * 5 * 4)
    for i in range(QUAD_VERT_COUNT * 5):
        data[unsafe_offset=i] = Float32(table[i])
    return data


struct QuadMesh(ImplicitlyCopyable):
    var mesh: BaseMesh

    def __init__(out self):
        self.mesh = BaseMesh()

    def create(mut self) raises:
        self.mesh.count = QUAD_VERT_COUNT
        var data = quad_vertex_data()
        self.mesh.handle = vke_mesh_create_f32(
            data, QUAD_VERT_COUNT * 5 * 4, QUAD_VERT_COUNT
        )

    def render(self) raises:
        self.mesh.render()
