# meshes/base_mesh.mojo -- translated from meshes/base_mesh.py
#
# moderngl's ctx.buffer + ctx.vertex_array (VBO/VAO) becomes a single
# host-visible Vulkan vertex buffer managed by the C shim. The VAO role
# (attribute binding) is expressed by the pipeline's vertex input state
# (VKE_VFMT_* in vk.mojo / vk_shim.c).
#
# In the Python original, BaseMesh.get_vao() built the VBO from
# get_vertex_data(); in this port each mesh module fills the shim's
# shared scratch buffer and calls vke_mesh_create / vke_mesh_replace
# (see chunk_mesh.mojo, cloud_mesh.mojo, cube_mesh.mojo, quad_mesh.mojo).

from vk import vke_mesh_draw

struct BaseMesh(ImplicitlyCopyable):
    # vertex buffer handle in the shim (0 = not created)
    var handle: Int
    # number of vertices to draw
    var count: Int

    def __init__(out self):
        self.handle = 0
        self.count = 0

    def render(self) raises:
        # self.vao.render() -> vkCmdDraw on the vertex buffer
        vke_mesh_draw(self.handle, self.count)
