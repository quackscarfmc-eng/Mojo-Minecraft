# world_objects/voxel_marker.mojo -- translated from
# world_objects/voxel_marker.py

from glm import Vec3, Mat4, vec3, mat4_translate
from meshes.cube_mesh import CubeMesh
from voxel_handler import VoxelHandler
from vk import vke_scratch_f32, vke_push_model, vke_push_misc

struct VoxelMarker(ImplicitlyCopyable):
    var position: Vec3
    var m_model: Mat4
    var mesh: CubeMesh

    def __init__(out self) raises:
        self.position = vec3(0.0, 0.0, 0.0)
        self.m_model = mat4_translate(self.position)
        self.mesh = CubeMesh()

    def build(mut self) raises:
        self.mesh.create()

    def update(mut self, handler: VoxelHandler):
        if handler.voxel_id != 0:
            if handler.interaction_mode:
                self.position = vec3(
                    Float32(handler.voxel_world_pos[0] + handler.voxel_normal[0]),
                    Float32(handler.voxel_world_pos[1] + handler.voxel_normal[1]),
                    Float32(handler.voxel_world_pos[2] + handler.voxel_normal[2]),
                )
            else:
                self.position = vec3(
                    Float32(handler.voxel_world_pos[0]),
                    Float32(handler.voxel_world_pos[1]),
                    Float32(handler.voxel_world_pos[2]),
                )

    def set_uniform(self, handler: VoxelHandler) raises:
        # program['mode_id'] + program['m_model'] -> push constants
        var mode_id = 0.0
        if handler.interaction_mode:
            mode_id = 1.0
        vke_push_misc(Float32(mode_id), 0.0, 0.0, 0.0)
        var m = self.get_model_matrix()
        var buf = vke_scratch_f32(64)
        for i in range(16):
            buf[unsafe_offset=i] = m[i]
        vke_push_model(buf)

    def get_model_matrix(self) -> Mat4:
        return mat4_translate(self.position)

    def render(self, handler: VoxelHandler) raises:
        if handler.voxel_id != 0:
            self.set_uniform(handler)
            self.mesh.render()
