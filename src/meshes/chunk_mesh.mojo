# meshes/chunk_mesh.mojo -- translated from meshes/chunk_mesh.py

from meshes.base_mesh import BaseMesh
from meshes.chunk_mesh_builder import build_chunk_mesh
from vk import vke_scratch_u32, vke_mesh_create, vke_mesh_replace

struct ChunkMesh(ImplicitlyCopyable):
    # vbo_format '1u4' -> VKE_VFMT_U32_1 (one packed uint32 per vertex)
    var mesh: BaseMesh

    def __init__(out self):
        self.mesh = BaseMesh()

    def rebuild(mut self, world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                chunk_index: Int, chunk_pos_x: Int, chunk_pos_y: Int,
                chunk_pos_z: Int) raises:
        # get_vertex_data(): mesh into the shared scratch, then upload
        var count = build_chunk_mesh(world_voxels, chunk_index, chunk_pos_x,
                                     chunk_pos_y, chunk_pos_z)
        self.mesh.count = count
        if count == 0:
            # empty chunk: matches the original (is_empty chunks never
            # render; the original still allocated a 1-element buffer)
            return
        var data = vke_scratch_u32(count * 4)
        if self.mesh.handle == 0:
            self.mesh.handle = vke_mesh_create(data, count * 4, count)
        else:
            vke_mesh_replace(self.mesh.handle, data, count * 4, count)

    def render(self) raises:
        self.mesh.render()
