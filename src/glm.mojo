# glm.mojo -- minimal PyGLM replacement (only what the original project used:
# vec3, ivec3, mat4, dot/cross/normalize, perspective/lookAt/translate,
# radians/fract/sign, clamp).
#
# Matrices are column-major like glm: element i = column i//4, row i%4.
# mat4_perspective builds a VULKAN-native matrix (Y axis flipped, depth
# range 0..1) so shaders need no gl_Position fixups.

from std.math import sqrt, tan, floor

comptime Vec3 = SIMD[DType.float32, 4]   # glm.vec3 (4th lane unused: Mojo 1.2 SIMD sizes must be powers of 2)
comptime IVec3 = SIMD[DType.int32, 4]   # glm.ivec3 (same padding)
comptime Mat4 = SIMD[DType.float32, 16] # glm.mat4
comptime Vec4 = SIMD[DType.float32, 4]

def vec3(x: Float32, y: Float32, z: Float32) -> Vec3:
    return Vec3(x, y, z, 0.0)

def ivec3(x: Int, y: Int, z: Int) -> IVec3:
    return IVec3(Int32(x), Int32(y), Int32(z), Int32(0))

def splat3(x: Float32) -> Vec3:
    return Vec3(x, x, x, x)  # 4th lane padded, never read

def dot3(a: Vec3, b: Vec3) -> Float32:
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]

def cross3(a: Vec3, b: Vec3) -> Vec3:
    return Vec3(
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
        0.0,
    )

def length3(a: Vec3) -> Float32:
    return sqrt(dot3(a, a))

def normalize3(a: Vec3) -> Vec3:
    var l = length3(a)
    if l > 0.0:
        return Vec3(a[0] / l, a[1] / l, a[2] / l, 0.0)
    return a

def vscale3(a: Vec3, s: Float32) -> Vec3:
    return Vec3(a[0] * s, a[1] * s, a[2] * s, 0.0)

# ---- float helpers replicating glm/Python math behavior ----

def radians(deg: Float64) -> Float64:
    return deg * 3.141592653589793 / 180.0

def fclamp(x: Float64, lo: Float64, hi: Float64) -> Float64:
    if x < lo:
        return lo
    if x > hi:
        return hi
    return x

def fract(x: Float64) -> Float64:
    # glm.fract / GLSL fract: x - floor(x)
    return x - floor(x)

def sign_f64(x: Float64) -> Float64:
    # glm.sign
    if x > 0.0:
        return 1.0
    if x < 0.0:
        return -1.0
    return 0.0

# Python modulo: always non-negative for b > 0 (C-style % differs on a < 0)
def pymod(a: Int, b: Int) -> Int:
    var r = a % b
    if r < 0:
        r += b
    return r

# ---- matrices ----

def splat16(x: Float32) -> Mat4:
    return Mat4(
        x, x, x, x, x, x, x, x,
        x, x, x, x, x, x, x, x,
    )

def mat4_identity() -> Mat4:
    var m = splat16(Float32(0))
    m[0] = 1.0
    m[5] = 1.0
    m[10] = 1.0
    m[15] = 1.0
    return m

def mat4_translate(t: Vec3) -> Mat4:
    # glm.translate(glm.mat4(), v)
    var m = mat4_identity()
    m[12] = t[0]
    m[13] = t[1]
    m[14] = t[2]
    return m

def mat4_perspective(fov: Float32, aspect: Float32, near: Float32,
                    far: Float32) -> Mat4:
    # glm.perspective equivalent, VULKAN variant:
    #   m[5] = -f        : clip-space Y points down
    #   m[10], m[14]     : depth range 0..1 instead of -1..1
    var f = Float32(1.0 / tan(Float64(fov) * 0.5))
    var m = splat16(Float32(0))
    m[0] = f / aspect
    m[5] = -f
    m[10] = far / (near - far)
    m[11] = -1.0
    m[14] = near * far / (near - far)
    return m

def mat4_look_at(eye: Vec3, center: Vec3, up: Vec3) -> Mat4:
    # glm.lookAt (right-handed, camera looking down -Z)
    var f = normalize3(center - eye)
    var s = normalize3(cross3(f, up))
    var u = cross3(s, f)
    var m = splat16(Float32(0))
    m[0] = s[0]
    m[4] = s[1]
    m[8] = s[2]
    m[1] = u[0]
    m[5] = u[1]
    m[9] = u[2]
    m[2] = -f[0]
    m[6] = -f[1]
    m[10] = -f[2]
    m[12] = -dot3(s, eye)
    m[13] = -dot3(u, eye)
    m[14] = dot3(f, eye)
    m[15] = 1.0
    return m
