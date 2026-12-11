# meshes/quad_mesh.mojo -- translated from meshes/quad_mesh.py
#
# vbo_format '2u1 3u1' (uint8 tex coords + uint8 positions) becomes
# float32 attributes (VKE_VFMT_F32_2_F32_3): same 0/1 values, wider
# types; see shaders/water.vert and README.

from meshes.base_mesh import BaseMesh
from vk import vke_scratch_f32, vke_mesh_create_f32

struct QuadMesh(ImplicitlyCopyable):
    var mesh: BaseMesh

    def __init__(out self):
        self.mesh = BaseMesh()

    def get_vertex_data(self) raises -> Int:
        # tex coords: (0,0) (1,1) (1,0) (0,0) (0,1) (1,1)
        # positions: (0,0,0) (1,0,1) (1,0,0) (0,0,0) (0,0,1) (1,0,1)
        var tex = [
            0.0, 0.0, 1.0, 1.0, 1.0, 0.0,
            0.0, 0.0, 0.0, 1.0, 1.0, 1.0,
        ]
        var pos = [
            0.0, 0.0, 0.0, 1.0, 0.0, 1.0, 1.0, 0.0, 0.0,
            0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 1.0, 0.0, 1.0,
        ]
        var count = 6
        var data = vke_scratch_f32(count * 5 * 4)
        for i in range(count):
            data[unsafe_offset=i * 5] = Float32(tex[i * 2])
            data[unsafe_offset=i * 5 + 1] = Float32(tex[i * 2 + 1])
            data[unsafe_offset=i * 5 + 2] = Float32(pos[i * 3])
            data[unsafe_offset=i * 5 + 3] = Float32(pos[i * 3 + 1])
            data[unsafe_offset=i * 5 + 4] = Float32(pos[i * 3 + 2])
        return count

    def create(mut self) raises:
        var count = self.get_vertex_data()
        self.mesh.count = count
        var data = vke_scratch_f32(count * 5 * 4)
        self.mesh.handle = vke_mesh_create_f32(data, count * 5 * 4, count)

    def render(self) raises:
        self.mesh.render()
