# frustum.mojo -- translated from frustum.py
#
# The Python Frustum held a reference to the Camera; Mojo structs cannot
# hold circular references, so the camera vectors are passed to the test
# instead (frustum.mojo stays import-cycle free).

from glm import Vec3, dot3
from settings import V_FOV, NEAR, FAR, CHUNK_SPHERE_RADIUS

from std.math import cos, tan, sqrt

struct Frustum(ImplicitlyCopyable):
    var factor_y: Float64
    var tan_y: Float64
    var factor_x: Float64
    var tan_x: Float64

    def __init__(out self, aspect: Float64):
        # derived from the ACTUAL framebuffer aspect (the monitor-derived
        # window is rarely exactly 16:9): a stale hardcoded aspect would
        # make the culler narrow/wide relative to the projection and
        # chunks would pop at the left/right screen edges. (Fields must
        # be initialized inline -- a mut-self helper call is not allowed
        # before the struct is fully constructed.)
        var half_y = V_FOV * 0.5
        self.factor_y = 1.0 / cos(half_y)
        self.tan_y = tan(half_y)

        var tan_x = self.tan_y * aspect    # tan(half_x)
        self.tan_x = tan_x
        self.factor_x = sqrt(1.0 + tan_x * tan_x)    # 1 / cos(half_x)

    def set_fov(mut self, aspect: Float64, vfov: Float64):
        # re-derive from a (possibly sprint-widened) vertical FOV and the
        # live framebuffer aspect, so the cull frustum always matches the
        # projection exactly
        var half_y = vfov * 0.5
        self.factor_y = 1.0 / cos(half_y)
        self.tan_y = tan(half_y)

        var tan_x = self.tan_y * aspect    # tan(half_x)
        self.tan_x = tan_x
        self.factor_x = sqrt(1.0 + tan_x * tan_x)    # 1 / cos(half_x)

def frustum_is_on_frustum(f: Frustum, position: Vec3, forward: Vec3,
                         up: Vec3, right: Vec3, center: Vec3) -> Bool:
    # vector to sphere center
    var sphere_vec = center - position

    # outside the NEAR and FAR planes?
    var sz = Float64(dot3(sphere_vec, forward))
    if not ((NEAR - CHUNK_SPHERE_RADIUS <= sz) and (sz <= FAR + CHUNK_SPHERE_RADIUS)):
        return False

    # outside the TOP and BOTTOM planes?
    var sy = Float64(dot3(sphere_vec, up))
    var dist_y = f.factor_y * CHUNK_SPHERE_RADIUS + sz * f.tan_y
    if not ((-dist_y <= sy) and (sy <= dist_y)):
        return False

    # outside the LEFT and RIGHT planes?
    var sx = Float64(dot3(sphere_vec, right))
    var dist_x = f.factor_x * CHUNK_SPHERE_RADIUS + sz * f.tan_x
    if not ((-dist_x <= sx) and (sx <= dist_x)):
        return False

    return True
