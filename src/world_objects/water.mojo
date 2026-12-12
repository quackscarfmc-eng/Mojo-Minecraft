# world_objects/water.mojo -- translated from world_objects/water.py
#
# INFINITE-WORLD UPDATE: the water is one big quad (WATER_AREA blocks on
# a side) whose model matrix is re-centered on the camera every frame
# (snapped to whole blocks so the per-block texture repeat never swims).
# The shader derives its UVs from world coordinates, so the surface is
# stable no matter where the quad sits. render() pushes the model matrix
# before drawing (water.vert applies push.m_model).

from std.math import floor

from meshes.quad_mesh import QuadMesh
from glm import Vec3, Mat4, vec3, mat4_translate
from camera import Camera
from settings import WATER_AREA
from vk import vke_scratch_f32, vke_push_model

struct Water(ImplicitlyCopyable):
    var mesh: QuadMesh

    def __init__(out self) raises:
        self.mesh = QuadMesh()

    def build(mut self) raises:
        self.mesh.create()

    def render(self, cam: Camera) raises:
        # recenter the plane under the camera: top-left corner snapped to
        # whole blocks (uv = world xz, so integer snapping = no swim)
        var half = Float64(WATER_AREA) * 0.5
        var tx = Float32(floor(Float64(cam.position[0]) - half))
        var tz = Float32(floor(Float64(cam.position[2]) - half))
        var m = mat4_translate(vec3(tx, 0.0, tz))
        var buf = vke_scratch_f32(64)
        for i in range(16):
            buf[unsafe_offset=i] = m[i]
        vke_push_model(buf)
        self.mesh.render()
