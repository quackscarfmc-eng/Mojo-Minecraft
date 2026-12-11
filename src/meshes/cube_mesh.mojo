# meshes/cube_mesh.mojo -- translated from meshes/cube_mesh.py
#
# vbo_format '2f2 3f2' (half-floats) becomes float32 attributes
# (VKE_VFMT_F32_2_F32_3) -- same values, wider type; see README.
# The vertex/index tables are one-time allocations (they are tiny and
# built once at startup, like the numpy arrays in the original).

from meshes.base_mesh import BaseMesh
from vk import (
    vke_scratch_f32, vke_mesh_create_f32, vke_malloc_f32, vke_malloc_i32,
)

struct CubeMesh(ImplicitlyCopyable):
    var mesh: BaseMesh

    def __init__(out self):
        self.mesh = BaseMesh()

    def get_data(self, vertices: Pointer[Float32, MutUntrackedOrigin],
                 indices: Pointer[Int32, MutUntrackedOrigin],
                 tri_count: Int) raises -> Pointer[Float32, MutUntrackedOrigin]:
        # [vertices[ind] for triangle in indices for ind in triangle] --
        # the ORIGINAL indexed Python tuples (3 components per vertex)
        var out = vke_malloc_f32(tri_count * 3 * 3)
        var k = 0
        for t in range(tri_count):
            for j in range(3):
                var ind = Int(indices[unsafe_offset=t * 3 + j])
                out[unsafe_offset=k] = vertices[unsafe_offset=ind * 3]
                out[unsafe_offset=k + 1] = vertices[unsafe_offset=ind * 3 + 1]
                out[unsafe_offset=k + 2] = vertices[unsafe_offset=ind * 3 + 2]
                k += 3
        return out

    def get_data2(self, vertices: Pointer[Float32, MutUntrackedOrigin],
                  indices: Pointer[Int32, MutUntrackedOrigin],
                  tri_count: Int) raises -> Pointer[Float32, MutUntrackedOrigin]:
        # same expansion for 2-component (tex coord) vertices: the original
        # indexed Python 2-tuples, so the stride here is 2, NOT 3 (a fixed
        # stride of 3 reads past the 4x2 tex table and produced garbage
        # marker UVs -- the selection box rendered as random opaque
        # triangles instead of a thin frame outline)
        var out = vke_malloc_f32(tri_count * 3 * 2)
        var k = 0
        for t in range(tri_count):
            for j in range(3):
                var ind = Int(indices[unsafe_offset=t * 3 + j])
                out[unsafe_offset=k] = vertices[unsafe_offset=ind * 2]
                out[unsafe_offset=k + 1] = vertices[unsafe_offset=ind * 2 + 1]
                k += 2
        return out

    def get_vertex_data(self) raises -> Int:
        # vertices table (8 x 3), flat like the original python list
        var vtable = [
            0, 0, 1, 1, 0, 1, 1, 1, 1, 0, 1, 1,
            0, 1, 0, 0, 0, 0, 1, 0, 0, 1, 1, 0,
        ]
        var vertices = vke_malloc_f32(8 * 3)
        for i in range(24):
            vertices[unsafe_offset=i] = Float32(vtable[i])

        # indices table (12 triangles x 3), flat
        var idx_list = [
            0, 2, 3, 0, 1, 2,
            1, 7, 2, 1, 6, 7,
            6, 5, 4, 4, 7, 6,
            3, 4, 5, 3, 5, 0,
            3, 7, 4, 3, 2, 7,
            0, 6, 1, 0, 5, 6,
        ]
        var indices = vke_malloc_i32(12 * 3)
        for i in range(36):
            indices[unsafe_offset=i] = Int32(idx_list[i])

        var vertex_data = self.get_data(vertices, indices, 12)

        # tex coord vertices (4 x 2)
        var tex_table = [0, 0, 1, 0, 1, 1, 0, 1]
        var tex_vertices = vke_malloc_f32(4 * 2)
        for i in range(8):
            tex_vertices[unsafe_offset=i] = Float32(tex_table[i])

        # tex coord indices (12 triangles x 3)
        var tex_idx_list = [
            0, 2, 3, 0, 1, 2,
            0, 2, 3, 0, 1, 2,
            0, 1, 2, 2, 3, 0,
            2, 3, 0, 2, 0, 1,
            0, 2, 3, 0, 1, 2,
            3, 1, 2, 3, 0, 1,
        ]
        var tex_indices = vke_malloc_i32(12 * 3)
        for i in range(36):
            tex_indices[unsafe_offset=i] = Int32(tex_idx_list[i])

        var tex_coord_data = self.get_data2(tex_vertices, tex_indices, 12)

        # np.hstack([tex_coord_data, vertex_data]) -> interleaved 5 floats
        var count = 36
        var data = vke_scratch_f32(count * 5 * 4)
        for i in range(count):
            data[unsafe_offset=i * 5] = tex_coord_data[unsafe_offset=i * 2]
            data[unsafe_offset=i * 5 + 1] = tex_coord_data[unsafe_offset=i * 2 + 1]
            data[unsafe_offset=i * 5 + 2] = vertex_data[unsafe_offset=i * 3]
            data[unsafe_offset=i * 5 + 3] = vertex_data[unsafe_offset=i * 3 + 1]
            data[unsafe_offset=i * 5 + 4] = vertex_data[unsafe_offset=i * 3 + 2]
        return count

    def create(mut self) raises:
        var count = self.get_vertex_data()
        self.mesh.count = count
        var data = vke_scratch_f32(count * 5 * 4)
        self.mesh.handle = vke_mesh_create_f32(data, count * 5 * 4, count)

    def render(self) raises:
        self.mesh.render()
