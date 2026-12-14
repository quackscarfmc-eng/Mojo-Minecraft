# world_objects/voxel_marker.mojo -- translated from
# world_objects/voxel_marker.py
#
# SELECTION-BOX REWORK (v7, slimmed in v8): the marker is Minecraft's
# block outline drawn ON the block texture -- a frame of 12 thin
# square-section bars (SelectionFrameMesh, one centered on each cube
# edge) rendered as opaque black triangles through the "voxel_marker"
# pipeline. Each bar straddles the block surface (half inside, half
# outside): the outline covers the outer strip of the block's own
# faces instead of floating a few pixels above them, and edges buried
# against solid neighbors stay depth-occluded, like Minecraft. The
# v8 pass slimmed the bars to 0.02 blocks (40% of v7's 0.05): the
# frame stays a clearly visible on-texture border but no longer reads
# as chunky/blocky. The v4..v6 history: bold-red textured cube ->
# thin black 1-px line -> 2-px wide line; the line still read as too
# faint (and GPUs without the optional wideLines feature drew 1 px),
# and it hovered 0.002 blocks outside the surface, which read as
# "floating above the texture". Triangle bars need no optional GPU
# features.
#
# While the player holds LMB to dig, a second (textured, flush-on-the-
# face) cube drawn through the "crack" pipeline overlays a
# destroy-stage crack pattern that grows with the dig progress
# (world.update_interaction / voxel_handler.break_progress).

from glm import Vec3, Mat4, vec3, mat4_translate
from meshes.cube_mesh import CubeMesh, SelectionFrameMesh
from voxel_handler import VoxelHandler
from vk import (
    vke_scratch_f32, vke_push_model, vke_push_misc, vke_pipeline_bind,
)

struct VoxelMarker(ImplicitlyCopyable):
    var position: Vec3
    var m_model: Mat4
    var mesh: SelectionFrameMesh   # bold on-texture selection outline
    var crack_mesh: CubeMesh # same cube shape, drawn through the crack
    var crack_pipe: Int        # "crack" pipeline handle (set by build)

    def __init__(out self) raises:
        self.position = vec3(0.0, 0.0, 0.0)
        self.m_model = mat4_translate(self.position)
        self.mesh = SelectionFrameMesh()
        self.crack_mesh = CubeMesh()
        self.crack_pipe = 0

    def build(mut self, crack_pipe: Int) raises:
        self.mesh.create()
        self.crack_mesh.create()
        self.crack_pipe = crack_pipe

    def update(mut self, handler: VoxelHandler):
        # the outline always sits on the block under the crosshair (the
        # dig/place targets both derive from it: placing goes against its
        # hit face, digging breaks it)
        if handler.voxel_id != 0:
            self.position = vec3(
                Float32(handler.voxel_world_pos[0]),
                Float32(handler.voxel_world_pos[1]),
                Float32(handler.voxel_world_pos[2]),
            )

    def set_uniform(self, handler: VoxelHandler) raises:
        # the outline is a flat black triangle draw: only the model
        # matrix matters (the color is baked into the shaders; the bar
        # geometry already sits on the block faces)
        var _ = handler
        var m = self.get_model_matrix()
        var buf = vke_scratch_f32(64)
        for i in range(16):
            buf[unsafe_offset=i] = m[i]
        vke_push_model(buf)

    def get_model_matrix(self) -> Mat4:
        return mat4_translate(self.position)

    def _crack_set_uniform(mut self, progress: Float64) raises:
        # crack pipeline: push misc.x = dig progress (0..1); the crack
        # shader grows the destroy-stage pattern from it
        var p = progress
        if p < 0.0:
            p = 0.0
        if p > 1.0:
            p = 1.0
        vke_push_misc(Float32(p), 0.0, 0.0, 0.0)
        var m = self.get_model_matrix()
        var buf = vke_scratch_f32(64)
        for i in range(16):
            buf[unsafe_offset=i] = m[i]
        vke_push_model(buf)

    def render(mut self, handler: VoxelHandler) raises:
        if handler.voxel_id != 0:
            self.set_uniform(handler)
            self.mesh.render()
            # Minecraft-style crack overlay while LMB digging is in
            # progress (bedrock / no dig -> progress 0 -> skipped)
            if handler.break_progress > 0.0 and self.crack_pipe != 0:
                vke_pipeline_bind(self.crack_pipe)
                self._crack_set_uniform(handler.break_progress)
                self.crack_mesh.render()
