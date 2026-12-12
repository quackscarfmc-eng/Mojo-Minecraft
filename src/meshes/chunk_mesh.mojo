# meshes/chunk_mesh.mojo -- chunk vertex-buffer wrapper.
#
# EXTREME-SCALE UPDATE: each chunk owns TWO vertex buffers -- the SURFACE
# mesh (terrain skin, always drawn) and the CAVE mesh (sealed cavern
# interiors, drawn only while the camera is underground; see
# chunk_mesh_builder.build_chunk_mesh for the face classification).

from meshes.base_mesh import BaseMesh
from meshes.chunk_mesh_builder import build_chunk_mesh
from vk import vke_scratch_u32, vke_mesh_create, vke_mesh_replace, vke_free_u32


def _upload(mut mesh: BaseMesh, data: Pointer[UInt32, MutUntrackedOrigin],
            count: Int) raises:
    mesh.count = count
    if count == 0:
        return
    if mesh.handle == 0:
        mesh.handle = vke_mesh_create(data, count * 4, count)
    else:
        vke_mesh_replace(mesh.handle, data, count * 4, count)


struct ChunkMesh(ImplicitlyCopyable):
    # vbo_format '1u4' -> VKE_VFMT_U32_1 (one packed uint32 per vertex)
    var surface: BaseMesh   # terrain skin: always drawn
    var cave: BaseMesh      # cave interiors: drawn only underground

    def __init__(out self):
        self.surface = BaseMesh()
        self.cave = BaseMesh()

    def rebuild(mut self, world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                heightmap: Pointer[Int32, MutUntrackedOrigin],
                chunk_index: Int, chunk_pos_x: Int, chunk_pos_y: Int,
                chunk_pos_z: Int, upload: Bool) raises:
        # mesh into the shared scratch (surface) + a dedicated cave buffer,
        # then upload both (upload=False under VKE_BENCH: build the data,
        # skip the GPU)
        var (s_count, c_count, cave_data) = build_chunk_mesh(
            world_voxels, heightmap, chunk_index, chunk_pos_x,
            chunk_pos_y, chunk_pos_z
        )
        var surface_data = vke_scratch_u32(s_count * 4)
        if upload:
            _upload(self.surface, surface_data, s_count)
            _upload(self.cave, cave_data, c_count)
        else:
            self.surface.count = s_count
            self.cave.count = c_count
        vke_free_u32(cave_data)

    def render(self) raises:
        self.surface.render()
        self.cave.render()
