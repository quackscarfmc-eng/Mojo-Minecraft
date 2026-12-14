# camera.mojo -- translated from camera.py (PyGLM -> glm.mojo)

from std.math import abs, cos, sin

from glm import (
    Vec3, Mat4, vec3, dot3, cross3, normalize3, vscale3,
    mat4_identity, mat4_perspective, mat4_look_at, radians, fclamp,
)
from frustum import Frustum
from settings import (
    V_FOV, ASPECT_RATIO, NEAR, FAR, PITCH_MAX,
)

struct Camera(ImplicitlyCopyable):
    var position: Vec3
    var yaw: Float64
    var pitch: Float64
    var up: Vec3
    var right: Vec3
    var forward: Vec3
    var m_proj: Mat4
    var m_view: Mat4
    var aspect: Float64          # framebuffer aspect (re-projection basis)
    var fov_mult: Float64        # FOV multiplier (sprinting eases it toward
                                 # MC_SPRINT_FOV_MULT like Minecraft's FOV
                                 # effect; 1.0 = the base vertical FOV)
    var frustum: Frustum

    def __init__(out self, position: Vec3, yaw: Float64, pitch: Float64):
        self.position = position
        self.yaw = radians(yaw)
        self.pitch = radians(pitch)

        self.up = vec3(0.0, 1.0, 0.0)
        self.right = vec3(1.0, 0.0, 0.0)
        self.forward = vec3(0.0, 0.0, -1.0)

        self.aspect = ASPECT_RATIO
        self.fov_mult = 1.0
        # Vulkan-native perspective (see glm.mojo mat4_perspective)
        self.m_proj = mat4_perspective(
            Float32(V_FOV), Float32(ASPECT_RATIO), Float32(NEAR), Float32(FAR)
        )
        self.m_view = mat4_identity()

        self.frustum = Frustum(ASPECT_RATIO)

    def _rebuild_projection(mut self):
        # projection + cull frustum from the CURRENT aspect and FOV
        # multiplier (sprint zoom), kept in sync so the culler never pops
        # chunks at the wider-angle screen edges
        var vfov = V_FOV * self.fov_mult
        self.m_proj = mat4_perspective(
            Float32(vfov), Float32(self.aspect), Float32(NEAR), Float32(FAR)
        )
        self.frustum.set_fov(self.aspect, vfov)

    def set_aspect(mut self, aspect: Float64):
        # keep the projection + cull frustum in sync with the real
        # framebuffer aspect; a no-op when the size did not change
        if aspect <= 0.0:
            return
        if abs(aspect - self.aspect) < 0.001:
            return
        self.aspect = aspect
        self._rebuild_projection()

    def set_fov_mult(mut self, mult: Float64):
        # sprint FOV effect: rebuild the projection only when the eased
        # multiplier actually moved (a handful of times per sprint)
        var m = mult
        if m < 0.5:
            m = 0.5
        if m > 2.0:
            m = 2.0
        if abs(m - self.fov_mult) < 0.0005:
            return
        self.fov_mult = m
        self._rebuild_projection()

    def update(mut self):
        self.update_vectors()
        self.update_view_matrix()

    def update_view_matrix(mut self):
        self.m_view = mat4_look_at(self.position, self.position + self.forward,
                                   self.up)

    def update_vectors(mut self):
        var cy = Float32(cos(self.yaw))
        var sy = Float32(sin(self.yaw))
        var cp = Float32(cos(self.pitch))
        var sp = Float32(sin(self.pitch))
        self.forward = normalize3(vec3(cy * cp, sp, sy * cp))

        self.right = normalize3(cross3(self.forward, vec3(0.0, 1.0, 0.0)))
        self.up = normalize3(cross3(self.right, self.forward))

    def rotate_pitch(mut self, delta_y: Float64):
        self.pitch -= delta_y
        self.pitch = fclamp(self.pitch, -PITCH_MAX, PITCH_MAX)

    def rotate_yaw(mut self, delta_x: Float64):
        self.yaw += delta_x

    def move_left(mut self, velocity: Float64):
        self.position -= vscale3(self.right, Float32(velocity))

    def move_right(mut self, velocity: Float64):
        self.position += vscale3(self.right, Float32(velocity))

    def move_up(mut self, velocity: Float64):
        self.position += vscale3(self.up, Float32(velocity))

    def move_down(mut self, velocity: Float64):
        self.position -= vscale3(self.up, Float32(velocity))

    def move_forward(mut self, velocity: Float64):
        self.position += vscale3(self.forward, Float32(velocity))

    def move_back(mut self, velocity: Float64):
        self.position -= vscale3(self.forward, Float32(velocity))
