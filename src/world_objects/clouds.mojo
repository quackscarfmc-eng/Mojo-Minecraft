# world_objects/clouds.mojo -- translated from world_objects/clouds.py
#
# INFINITE-WORLD UPDATE: the cloud layer is one static mesh covering
# CLOUD_GRID noise cells (25 blocks each -> 38.4 km on a side) built
# around a world-space center cell. When the player strays farther than
# CLOUD_REBUILD_DIST from that center, the layer is rebuilt from the
# world-space cloud noise around the player's current cell (a rare,
# sub-second hitch; the pattern itself is world-fixed). render() pushes
# the layer's model translation (clouds.vert applies push.m_model).

from meshes.cloud_mesh import CloudMesh
from noise import NoiseState
from camera import Camera
from settings import CLOUD_SCALE, CLOUD_REBUILD_DIST
from glm import Vec3, vec3, mat4_translate
from vk import vke_scratch_f32, vke_push_model

struct Clouds(ImplicitlyCopyable):
    var mesh: CloudMesh
    var center_cx: Int    # world noise-cell the layer is built around
    var center_cz: Int

    def __init__(out self) raises:
        self.mesh = CloudMesh()
        self.center_cx = 0
        self.center_cz = 0

    def build(mut self, mut state: NoiseState, cx: Int, cz: Int) raises:
        self.center_cx = cx
        self.center_cz = cz
        self.mesh.rebuild(state, cx, cz)

    def update(mut self, cam: Camera, mut state: NoiseState) raises:
        # rebuild the layer when the player walks out of its coverage
        var px = Int(cam.position[0]) // CLOUD_SCALE
        var pz = Int(cam.position[2]) // CLOUD_SCALE
        var dx = px - self.center_cx
        var dz = pz - self.center_cz
        if dx * dx + dz * dz > (CLOUD_REBUILD_DIST // CLOUD_SCALE) * \
            (CLOUD_REBUILD_DIST // CLOUD_SCALE):
            self.build(state, px, pz)

    def render(self) raises:
        # model translation: local cell * CLOUD_SCALE + offset -> world
        # (cloud vertices are local cells 0..CLOUD_GRID; clouds.vert
        # scales xz by params.z and then applies this matrix)
        var t = vec3(
            Float32(self.center_cx) * Float32(CLOUD_SCALE), 0.0,
            Float32(self.center_cz) * Float32(CLOUD_SCALE),
        )
        var buf = vke_scratch_f32(64)
        var m = mat4_translate(t)
        for i in range(16):
            buf[unsafe_offset=i] = m[i]
        vke_push_model(buf)
        self.mesh.render()
