# scene.mojo -- translated from scene.py
#
# ctx.disable(mgl.CULL_FACE) / ctx.enable(mgl.CULL_FACE) around the
# clouds+water draws becomes binding pipelines that were created with
# VKE_PIPE_CULL off (clouds, water) / on (chunks, marker).

from world import World
from world_objects.voxel_marker import VoxelMarker
from world_objects.water import Water
from world_objects.clouds import Clouds
from camera import Camera
from noise import NoiseState
from shader_program import Pipelines
from vk import vke_pipeline_bind, vke_env_flag

struct Scene:
    var world: World
    var voxel_marker: VoxelMarker
    var water: Water
    var clouds: Clouds
    var pipes: Pipelines

    def __init__(out self, pipes: Pipelines) raises:
        # the original Scene.__init__ built the world here; the world build
        # needs the noise state, so use build() below instead.
        self.pipes = pipes
        self.world = World()
        self.voxel_marker = VoxelMarker()
        self.water = Water()
        self.clouds = Clouds()

    def build(mut self, mut state: NoiseState) raises:
        self.world.build_chunks(state)
        self.voxel_marker.build()
        self.water.build()
        self.clouds.build(state)
        # upload=True: send every non-empty chunk mesh to the GPU (the
        # VKE_BENCH path builds the same world without a GPU, see main.mojo)
        self.world.build_chunk_mesh(True)

    def update(mut self, cam: Camera) raises:
        self.world.update(cam)
        self.voxel_marker.update(self.world.voxel_handler)
        self.clouds.update()

    def render(mut self, cam: Camera) raises:
        # chunks rendering
        if not vke_env_flag("VKE_NO_CHUNK_DRAW"):
            vke_pipeline_bind(self.pipes.chunk)
            self.world.render(cam)

        # rendering without cull face
        vke_pipeline_bind(self.pipes.clouds)
        if not vke_env_flag("VKE_NO_CLOUDS"):
            self.clouds.render()
        vke_pipeline_bind(self.pipes.water)
        if not vke_env_flag("VKE_NO_WATER"):
            self.water.render()
        # (ctx.enable(mgl.CULL_FACE) is implicit: the marker pipeline
        #  was created with culling enabled)

        # voxel selection
        vke_pipeline_bind(self.pipes.voxel_marker)
        if not vke_env_flag("VKE_NO_MARKER"):
            self.voxel_marker.render(self.world.voxel_handler)
