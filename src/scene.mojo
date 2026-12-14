# scene.mojo -- translated from scene.py
#
# ctx.disable(mgl.CULL_FACE) / ctx.enable(mgl.CULL_FACE) around the
# clouds+water draws becomes binding pipelines that were created with
# VKE_PIPE_CULL off (clouds, water) / on (chunks, marker).
#
# INFINITE-WORLD UPDATE: build() preloads the streamed world around the
# spawn point (player.set_spawn ran before this), the water/cloud layers
# follow the camera, and the ESC settings menu (ui.mojo) draws last with
# its own no-depth pipeline. The cloud layer's world cell center starts
# on the spawn column so clouds are overhead from frame one.

from world import World
from world_objects.voxel_marker import VoxelMarker
from world_objects.water import Water
from world_objects.clouds import Clouds
from ui import UIState
from camera import Camera
from noise import NoiseState
from shader_program import Pipelines
from settings import CLOUD_SCALE
from vk import vke_pipeline_bind, vke_env_flag

struct Scene:
    var world: World
    var voxel_marker: VoxelMarker
    var water: Water
    var clouds: Clouds
    var ui: UIState
    var pipes: Pipelines

    def __init__(out self, pipes: Pipelines) raises:
        # the original Scene.__init__ built the world here; the world build
        # needs the noise state, so use build() below instead.
        self.pipes = pipes
        self.world = World()
        self.voxel_marker = VoxelMarker()
        self.water = Water()
        self.clouds = Clouds()
        self.ui = UIState()

    def build(mut self, mut state: NoiseState, seed: Int, spawn_cx: Int,
              spawn_cz: Int) raises:
        # the streamed world generates with THIS state (perm tables + seed):
        # find_spawn, the camera-underground test and every streamed column
        # must all see the same noise field
        self.world.gen_state = state
        self.world.seed = seed
        # synchronous first ring of the streamed world around the spawn
        self.world.preload_area(spawn_cx, spawn_cz)
        self.voxel_marker.build(self.pipes.crack)
        self.water.build()
        self.clouds.build(state, spawn_cx, spawn_cz)
        self.ui.build(self.pipes.ui)

    def update(mut self, cam: Camera, mut state: NoiseState,
               delta_ms: Float64 = -1.0) raises:
        # delta_ms: last frame's duration (VKE_TIME frame timer) --
        # world.update scales its streaming budgets with it
        self.world.update(cam, delta_ms)
        self.voxel_marker.update(self.world.voxel_handler)
        self.clouds.update(cam, state)

    def render(mut self, cam: Camera) raises:
        # PROBE: ui first (debug only)
        if self.ui.open and vke_env_flag("VKE_UI_FIRST"):
            self.ui.render()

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
            self.water.render(cam)
        # (ctx.enable(mgl.CULL_FACE) is implicit: the marker pipeline
        #  was created with culling enabled)

        # voxel selection outline + dig crack overlay
        vke_pipeline_bind(self.pipes.voxel_marker)
        if not vke_env_flag("VKE_NO_MARKER"):
            self.voxel_marker.render(self.world.voxel_handler)

        # in-game HUD (block hotbar + dig progress), drawn on top of the
        # world with the menu's no-depth ui pipeline
        if not self.ui.open and not vke_env_flag("VKE_NO_HUD"):
            self.ui.render_hud(self.world.voxel_handler)

        # settings menu (drawn last, no depth interaction)
        if self.ui.open and not vke_env_flag("VKE_UI_FIRST"):
            self.ui.render()
