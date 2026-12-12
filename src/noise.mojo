# noise.mojo -- faithful port of opensimplex 0.4.4 internals
# (opensimplex/internals.py: _init, _noise2, _noise3 + constants.py).
#
# The original project called:
#   perm, perm_grad_index3 = _init(seed=SEED)
#   noise2(x, y) == _noise2(x, y, perm)
#   noise3(x, y, z) == _noise3(x, y, z, perm, perm_grad_index3)
#
# This port reproduces the same permutation table and the same noise
# values, so the generated terrain is IDENTICAL to the Python original.
# (Int64 arithmetic wraps exactly like Python's c_int64 overflow helper.)

from std.math import floor

from mem import mem_malloc_i32, mem_free

comptime STRETCH_CONSTANT2: Float64 = -0.211324865405187
comptime SQUISH_CONSTANT2: Float64 = 0.366025403784439
comptime STRETCH_CONSTANT3: Float64 = -0.16666666666666666  # -1.0 / 6
comptime SQUISH_CONSTANT3: Float64 = 0.3333333333333333      # 1.0 / 3
comptime NORM_CONSTANT2: Float64 = 47.0
comptime NORM_CONSTANT3: Float64 = 103.0

comptime LCG_MUL: Int64 = 6364136223846793005
comptime LCG_ADD: Int64 = 1442695040888963407

struct NoiseState(ImplicitlyCopyable):
    var perm: Pointer[Int32, MutUntrackedOrigin]
    var perm_grad3: Pointer[Int32, MutUntrackedOrigin]
    var grads2: Pointer[Int32, MutUntrackedOrigin]
    var grads3: Pointer[Int32, MutUntrackedOrigin]
    var rng: UInt64

    def __init__(out self, seed: Int) raises:
        self.perm = mem_malloc_i32(256)
        self.perm_grad3 = mem_malloc_i32(256)
        self.grads2 = mem_malloc_i32(16)
        self.grads3 = mem_malloc_i32(72)
        self.rng = UInt64(seed) ^ 0x9E3779B97F4A7C15

        # GRADIENTS2 (2D gradients, 8 x 2)
        var g2 = [5, 2, 2, 5, -5, 2, -2, 5, 5, -2, 2, -5, -5, -2, -2, -5]
        for i in range(16):
            self.grads2[unsafe_offset=i] = Int32(g2[i])

        # GRADIENTS3 (3D gradients, 24 x 3)
        var g3 = [
            -11, 4, 4, -4, 11, 4, -4, 4, 11,
            11, 4, 4, 4, 11, 4, 4, 4, 11,
            -11, -4, 4, -4, -11, 4, -4, -4, 11,
            11, -4, 4, 4, -11, 4, 4, -4, 11,
            -11, 4, -4, -4, 11, -4, -4, 4, -11,
            11, 4, -4, 4, 11, -4, 4, 4, -11,
            -11, -4, -4, -4, -11, -4, -4, -4, -11,
            11, -4, -4, 4, -11, -4, 4, -4, -11,
        ]
        for i in range(72):
            self.grads3[unsafe_offset=i] = Int32(g3[i])

        # opensimplex _init(seed): LCG-driven permutation
        var source = mem_malloc_i32(256)
        for i in range(256):
            self.perm[unsafe_offset=i] = 0
            self.perm_grad3[unsafe_offset=i] = 0
            source[unsafe_offset=i] = Int32(i)

        var s = Int64(seed)
        s = s * LCG_MUL + LCG_ADD
        s = s * LCG_MUL + LCG_ADD
        s = s * LCG_MUL + LCG_ADD
        for i in range(255, -1, -1):
            s = s * LCG_MUL + LCG_ADD
            var r = Int((s + 31) % Int64(i + 1))
            if r < 0:
                r += i + 1
            self.perm[unsafe_offset=i] = source[unsafe_offset=r]
            self.perm_grad3[unsafe_offset=i] = Int32(
                (Int(self.perm[unsafe_offset=i]) % 24) * 3
            )
            source[unsafe_offset=r] = source[unsafe_offset=i]
        mem_free(source)    # all entries were copied into perm/perm_grad3

# ---- RNG (replaces `from random import random` in terrain_gen.py) ----
# Deterministic xorshift64*; the original used numba's (itself
# non-reproducible) RNG, so tree placement is deterministic per run here.

def rand01(mut state: NoiseState) -> Float64:
    var x = state.rng
    x ^= x >> 12
    x ^= x << 25
    x ^= x >> 27
    state.rng = x
    var z = x * 2685821657736338717
    return Float64(z >> 11) / 9007199254740992.0

# ---- extrapolation ----

def extrapolate2(state: NoiseState, xsb: Int, ysb: Int,
                 dx: Float64, dy: Float64) -> Float64:
    var idx = Int(
        state.perm[
            unsafe_offset=(Int(state.perm[unsafe_offset=xsb & 0xFF]) + ysb) & 0xFF
        ]
    ) & 0x0E
    var g1 = Float64(state.grads2[unsafe_offset=idx])
    var g2 = Float64(state.grads2[unsafe_offset=idx + 1])
    return g1 * dx + g2 * dy

def extrapolate3(state: NoiseState, xsb: Int, ysb: Int, zsb: Int,
                dx: Float64, dy: Float64, dz: Float64) -> Float64:
    var idx = Int(
        state.perm_grad3[
            unsafe_offset=(Int(
                state.perm[
                    unsafe_offset=(Int(state.perm[unsafe_offset=xsb & 0xFF]) + ysb) & 0xFF
                ]
            ) + zsb) & 0xFF
        ]
    )
    var g1 = Float64(state.grads3[unsafe_offset=idx])
    var g2 = Float64(state.grads3[unsafe_offset=idx + 1])
    var g3 = Float64(state.grads3[unsafe_offset=idx + 2])
    return g1 * dx + g2 * dy + g3 * dz

# ---- _noise2 ----

def noise2(state: NoiseState, x: Float64, y: Float64) -> Float64:
    # Place input coordinates onto grid.
    var stretch_offset = (x + y) * STRETCH_CONSTANT2
    var xs = x + stretch_offset
    var ys = y + stretch_offset

    var xsb = Int(floor(xs))
    var ysb = Int(floor(ys))

    var squish_offset = Float64(xsb + ysb) * SQUISH_CONSTANT2
    var xb = Float64(xsb) + squish_offset
    var yb = Float64(ysb) + squish_offset

    var xins = xs - Float64(xsb)
    var yins = ys - Float64(ysb)

    var in_sum = xins + yins

    var dx0 = x - xb
    var dy0 = y - yb

    var value = 0.0

    # Contribution (1,0)
    var dx1 = dx0 - 1.0 - SQUISH_CONSTANT2
    var dy1 = dy0 - SQUISH_CONSTANT2
    var attn1 = 2.0 - dx1 * dx1 - dy1 * dy1
    if attn1 > 0.0:
        attn1 *= attn1
        value += attn1 * attn1 * extrapolate2(state, xsb + 1, ysb, dx1, dy1)

    # Contribution (0,1)
    var dx2 = dx0 - SQUISH_CONSTANT2
    var dy2 = dy0 - 1.0 - SQUISH_CONSTANT2
    var attn2 = 2.0 - dx2 * dx2 - dy2 * dy2
    if attn2 > 0.0:
        attn2 *= attn2
        value += attn2 * attn2 * extrapolate2(state, xsb, ysb + 1, dx2, dy2)

    var xsv_ext: Int
    var ysv_ext: Int
    var dx_ext: Float64
    var dy_ext: Float64

    if in_sum <= 1.0:  # We're inside the triangle (2-Simplex) at (0,0)
        var zins = 1.0 - in_sum
        if zins > xins or zins > yins:  # (0,0) is one of the closest two
            if xins > yins:
                xsv_ext = xsb + 1
                ysv_ext = ysb - 1
                dx_ext = dx0 - 1.0
                dy_ext = dy0 + 1.0
            else:
                xsv_ext = xsb - 1
                ysv_ext = ysb + 1
                dx_ext = dx0 + 1.0
                dy_ext = dy0 - 1.0
        else:  # (1,0) and (0,1) are the closest two vertices.
            xsv_ext = xsb + 1
            ysv_ext = ysb + 1
            dx_ext = dx0 - 1.0 - 2.0 * SQUISH_CONSTANT2
            dy_ext = dy0 - 1.0 - 2.0 * SQUISH_CONSTANT2
    else:  # We're inside the triangle (2-Simplex) at (1,1)
        var zins = 2.0 - in_sum
        if zins < xins or zins < yins:  # (0,0) is one of the closest two
            if xins > yins:
                xsv_ext = xsb + 2
                ysv_ext = ysb
                dx_ext = dx0 - 2.0 - 2.0 * SQUISH_CONSTANT2
                dy_ext = dy0 - 2.0 * SQUISH_CONSTANT2
            else:
                xsv_ext = xsb
                ysv_ext = ysb + 2
                dx_ext = dx0 - 2.0 * SQUISH_CONSTANT2
                dy_ext = dy0 - 2.0 - 2.0 * SQUISH_CONSTANT2
        else:  # (1,0) and (0,1) are the closest two vertices.
            dx_ext = dx0
            dy_ext = dy0
            xsv_ext = xsb
            ysv_ext = ysb
        xsb += 1
        ysb += 1
        dx0 = dx0 - 1.0 - 2.0 * SQUISH_CONSTANT2
        dy0 = dy0 - 1.0 - 2.0 * SQUISH_CONSTANT2

    # Contribution (0,0) or (1,1)
    var attn0 = 2.0 - dx0 * dx0 - dy0 * dy0
    if attn0 > 0.0:
        attn0 *= attn0
        value += attn0 * attn0 * extrapolate2(state, xsb, ysb, dx0, dy0)

    # Extra Vertex
    var attn_ext = 2.0 - dx_ext * dx_ext - dy_ext * dy_ext
    if attn_ext > 0.0:
        attn_ext *= attn_ext
        value += attn_ext * attn_ext * extrapolate2(state, xsv_ext, ysv_ext,
                                                    dx_ext, dy_ext)

    return value / NORM_CONSTANT2

# ---- _noise3 ----

def noise3(state: NoiseState, x: Float64, y: Float64, z: Float64) -> Float64:
    # Place input coordinates on simplectic honeycomb.
    var stretch_offset = (x + y + z) * STRETCH_CONSTANT3
    var xs = x + stretch_offset
    var ys = y + stretch_offset
    var zs = z + stretch_offset

    var xsb = Int(floor(xs))
    var ysb = Int(floor(ys))
    var zsb = Int(floor(zs))

    var squish_offset = Float64(xsb + ysb + zsb) * SQUISH_CONSTANT3
    var xb = Float64(xsb) + squish_offset
    var yb = Float64(ysb) + squish_offset
    var zb = Float64(zsb) + squish_offset

    var xins = xs - Float64(xsb)
    var yins = ys - Float64(ysb)
    var zins = zs - Float64(zsb)

    var in_sum = xins + yins + zins

    var dx0 = x - xb
    var dy0 = y - yb
    var dz0 = z - zb

    var value = 0.0

    # extra vertex variables (assigned in every branch below)
    var xsv_ext0: Int
    var ysv_ext0: Int
    var zsv_ext0: Int
    var dx_ext0: Float64
    var dy_ext0: Float64
    var dz_ext0: Float64
    var xsv_ext1: Int
    var ysv_ext1: Int
    var zsv_ext1: Int
    var dx_ext1: Float64
    var dy_ext1: Float64
    var dz_ext1: Float64

    if in_sum <= 1.0:  # We're inside the tetrahedron (3-Simplex) at (0,0,0)

        # Determine which two of (0,0,1), (0,1,0), (1,0,0) are closest.
        var a_point = 0x01
        var a_score = xins
        var b_point = 0x02
        var b_score = yins
        if a_score >= b_score and zins > b_score:
            b_score = zins
            b_point = 0x04
        elif a_score < b_score and zins > a_score:
            a_score = zins
            a_point = 0x04

        # Now we determine the two lattice points not part of the tetrahedron
        # that may contribute. This depends on the closest two tetrahedral
        # vertices, including (0,0,0)
        var wins = 1.0 - in_sum
        if wins > a_score or wins > b_score:
            # (0,0,0) is one of the closest two tetrahedral vertices.
            var c = b_point if (b_score > a_score) else a_point
            # Our other closest vertex is the closest out of a and b.

            if (c & 0x01) == 0:
                xsv_ext0 = xsb - 1
                xsv_ext1 = xsb
                dx_ext0 = dx0 + 1.0
                dx_ext1 = dx0
            else:
                xsv_ext0 = xsv_ext1 = xsb + 1
                dx_ext0 = dx_ext1 = dx0 - 1.0

            if (c & 0x02) == 0:
                ysv_ext0 = ysv_ext1 = ysb
                dy_ext0 = dy_ext1 = dy0
                if (c & 0x01) == 0:
                    ysv_ext1 -= 1
                    dy_ext1 += 1.0
                else:
                    ysv_ext0 -= 1
                    dy_ext0 += 1.0
            else:
                ysv_ext0 = ysv_ext1 = ysb + 1
                dy_ext0 = dy_ext1 = dy0 - 1.0

            if (c & 0x04) == 0:
                zsv_ext0 = zsb
                zsv_ext1 = zsb - 1
                dz_ext0 = dz0
                dz_ext1 = dz0 + 1.0
            else:
                zsv_ext0 = zsv_ext1 = zsb + 1
                dz_ext0 = dz_ext1 = dz0 - 1.0
        else:
            # (0,0,0) is not one of the closest two tetrahedral vertices.
            var c = a_point | b_point
            # Our two extra vertices are determined by the closest two.

            if (c & 0x01) == 0:
                xsv_ext0 = xsb
                xsv_ext1 = xsb - 1
                dx_ext0 = dx0 - 2.0 * SQUISH_CONSTANT3
                dx_ext1 = dx0 + 1.0 - SQUISH_CONSTANT3
            else:
                xsv_ext0 = xsv_ext1 = xsb + 1
                dx_ext0 = dx0 - 1.0 - 2.0 * SQUISH_CONSTANT3
                dx_ext1 = dx0 - 1.0 - SQUISH_CONSTANT3

            if (c & 0x02) == 0:
                ysv_ext0 = ysb
                ysv_ext1 = ysb - 1
                dy_ext0 = dy0 - 2.0 * SQUISH_CONSTANT3
                dy_ext1 = dy0 + 1.0 - SQUISH_CONSTANT3
            else:
                ysv_ext0 = ysv_ext1 = ysb + 1
                dy_ext0 = dy0 - 1.0 - 2.0 * SQUISH_CONSTANT3
                dy_ext1 = dy0 - 1.0 - SQUISH_CONSTANT3

            if (c & 0x04) == 0:
                zsv_ext0 = zsb
                zsv_ext1 = zsb - 1
                dz_ext0 = dz0 - 2.0 * SQUISH_CONSTANT3
                dz_ext1 = dz0 + 1.0 - SQUISH_CONSTANT3
            else:
                zsv_ext0 = zsv_ext1 = zsb + 1
                dz_ext0 = dz0 - 1.0 - 2.0 * SQUISH_CONSTANT3
                dz_ext1 = dz0 - 1.0 - SQUISH_CONSTANT3

        # Contribution (0,0,0)
        var attn0 = 2.0 - dx0 * dx0 - dy0 * dy0 - dz0 * dz0
        if attn0 > 0.0:
            attn0 *= attn0
            value += attn0 * attn0 * extrapolate3(state, xsb, ysb, zsb,
                                                  dx0, dy0, dz0)

        # Contribution (1,0,0)
        var dx1 = dx0 - 1.0 - SQUISH_CONSTANT3
        var dy1 = dy0 - SQUISH_CONSTANT3
        var dz1 = dz0 - SQUISH_CONSTANT3
        var attn1 = 2.0 - dx1 * dx1 - dy1 * dy1 - dz1 * dz1
        if attn1 > 0.0:
            attn1 *= attn1
            value += attn1 * attn1 * extrapolate3(state, xsb + 1, ysb, zsb,
                                                  dx1, dy1, dz1)

        # Contribution (0,1,0)
        var dx2 = dx0 - SQUISH_CONSTANT3
        var dy2 = dy0 - 1.0 - SQUISH_CONSTANT3
        var dz2 = dz1
        var attn2 = 2.0 - dx2 * dx2 - dy2 * dy2 - dz2 * dz2
        if attn2 > 0.0:
            attn2 *= attn2
            value += attn2 * attn2 * extrapolate3(state, xsb, ysb + 1, zsb,
                                                  dx2, dy2, dz2)

        # Contribution (0,0,1)
        var dx3 = dx2
        var dy3 = dy1
        var dz3 = dz0 - 1.0 - SQUISH_CONSTANT3
        var attn3 = 2.0 - dx3 * dx3 - dy3 * dy3 - dz3 * dz3
        if attn3 > 0.0:
            attn3 *= attn3
            value += attn3 * attn3 * extrapolate3(state, xsb, ysb, zsb + 1,
                                                  dx3, dy3, dz3)

    elif in_sum >= 2.0:  # We're inside the tetrahedron (3-Simplex) at (1,1,1)

        # Determine which two tetrahedral vertices are the closest, out of
        # (1,1,0), (1,0,1), (0,1,1) but not (1,1,1).
        var a_point = 0x06
        var a_score = xins
        var b_point = 0x05
        var b_score = yins
        if a_score <= b_score and zins < b_score:
            b_score = zins
            b_point = 0x03
        elif a_score > b_score and zins < a_score:
            a_score = zins
            a_point = 0x03

        # Now we determine the two lattice points not part of the tetrahedron
        # that may contribute. This depends on the closest two tetrahedral
        # vertices, including (1,1,1)
        var wins = 3.0 - in_sum
        if wins < a_score or wins < b_score:
            # (1,1,1) is one of the closest two tetrahedral vertices.
            var c = b_point if (b_score < a_score) else a_point
            # Our other closest vertex is the closest out of a and b.

            if (c & 0x01) != 0:
                xsv_ext0 = xsb + 2
                xsv_ext1 = xsb + 1
                dx_ext0 = dx0 - 2.0 - 3.0 * SQUISH_CONSTANT3
                dx_ext1 = dx0 - 1.0 - 3.0 * SQUISH_CONSTANT3
            else:
                xsv_ext0 = xsv_ext1 = xsb
                dx_ext0 = dx_ext1 = dx0 - 3.0 * SQUISH_CONSTANT3

            if (c & 0x02) != 0:
                ysv_ext0 = ysv_ext1 = ysb + 1
                dy_ext0 = dy_ext1 = dy0 - 1.0 - 3.0 * SQUISH_CONSTANT3
                if (c & 0x01) != 0:
                    ysv_ext1 += 1
                    dy_ext1 -= 1.0
                else:
                    ysv_ext0 += 1
                    dy_ext0 -= 1.0
            else:
                ysv_ext0 = ysv_ext1 = ysb
                dy_ext0 = dy_ext1 = dy0 - 3.0 * SQUISH_CONSTANT3

            if (c & 0x04) != 0:
                zsv_ext0 = zsb + 1
                zsv_ext1 = zsb + 2
                dz_ext0 = dz0 - 1.0 - 3.0 * SQUISH_CONSTANT3
                dz_ext1 = dz0 - 2.0 - 3.0 * SQUISH_CONSTANT3
            else:
                zsv_ext0 = zsv_ext1 = zsb
                dz_ext0 = dz_ext1 = dz0 - 3.0 * SQUISH_CONSTANT3
        else:
            # (1,1,1) is not one of the closest two tetrahedral vertices.
            var c = a_point & b_point
            # Our two extra vertices are determined by the closest two.

            if (c & 0x01) != 0:
                xsv_ext0 = xsb + 1
                xsv_ext1 = xsb + 2
                dx_ext0 = dx0 - 1.0 - SQUISH_CONSTANT3
                dx_ext1 = dx0 - 2.0 - 2.0 * SQUISH_CONSTANT3
            else:
                xsv_ext0 = xsv_ext1 = xsb
                dx_ext0 = dx0 - SQUISH_CONSTANT3
                dx_ext1 = dx0 - 2.0 * SQUISH_CONSTANT3

            if (c & 0x02) != 0:
                ysv_ext0 = ysb + 1
                ysv_ext1 = ysb + 2
                dy_ext0 = dy0 - 1.0 - SQUISH_CONSTANT3
                dy_ext1 = dy0 - 2.0 - 2.0 * SQUISH_CONSTANT3
            else:
                ysv_ext0 = ysv_ext1 = ysb
                dy_ext0 = dy0 - SQUISH_CONSTANT3
                dy_ext1 = dy0 - 2.0 * SQUISH_CONSTANT3

            if (c & 0x04) != 0:
                zsv_ext0 = zsb + 1
                zsv_ext1 = zsb + 2
                dz_ext0 = dz0 - 1.0 - SQUISH_CONSTANT3
                dz_ext1 = dz0 - 2.0 - 2.0 * SQUISH_CONSTANT3
            else:
                zsv_ext0 = zsv_ext1 = zsb
                dz_ext0 = dz0 - SQUISH_CONSTANT3
                dz_ext1 = dz0 - 2.0 * SQUISH_CONSTANT3

        # Contribution (1,1,0)
        var dx3 = dx0 - 1.0 - 2.0 * SQUISH_CONSTANT3
        var dy3 = dy0 - 1.0 - 2.0 * SQUISH_CONSTANT3
        var dz3 = dz0 - 2.0 * SQUISH_CONSTANT3
        var attn3 = 2.0 - dx3 * dx3 - dy3 * dy3 - dz3 * dz3
        if attn3 > 0.0:
            attn3 *= attn3
            value += attn3 * attn3 * extrapolate3(state, xsb + 1, ysb + 1, zsb,
                                                  dx3, dy3, dz3)

        # Contribution (1,0,1)
        var dx2 = dx3
        var dy2 = dy0 - 2.0 * SQUISH_CONSTANT3
        var dz2 = dz0 - 1.0 - 2.0 * SQUISH_CONSTANT3
        var attn2 = 2.0 - dx2 * dx2 - dy2 * dy2 - dz2 * dz2
        if attn2 > 0.0:
            attn2 *= attn2
            value += attn2 * attn2 * extrapolate3(state, xsb + 1, ysb, zsb + 1,
                                                  dx2, dy2, dz2)

        # Contribution (0,1,1)
        var dx1 = dx0 - 2.0 * SQUISH_CONSTANT3
        var dy1 = dy3
        var dz1 = dz2
        var attn1 = 2.0 - dx1 * dx1 - dy1 * dy1 - dz1 * dz1
        if attn1 > 0.0:
            attn1 *= attn1
            value += attn1 * attn1 * extrapolate3(state, xsb, ysb + 1, zsb + 1,
                                                  dx1, dy1, dz1)

        # Contribution (1,1,1)
        dx0 = dx0 - 1.0 - 3.0 * SQUISH_CONSTANT3
        dy0 = dy0 - 1.0 - 3.0 * SQUISH_CONSTANT3
        dz0 = dz0 - 1.0 - 3.0 * SQUISH_CONSTANT3
        var attn0 = 2.0 - dx0 * dx0 - dy0 * dy0 - dz0 * dz0
        if attn0 > 0.0:
            attn0 *= attn0
            value += attn0 * attn0 * extrapolate3(state, xsb + 1, ysb + 1,
                                                  zsb + 1, dx0, dy0, dz0)

    else:  # We're inside the octahedron (Rectified 3-Simplex) in between.
        # Decide between point (0,0,1) and (1,1,0) as closest
        var p1 = xins + yins
        var a_score: Float64
        var a_point: Int
        var a_is_further_side: Bool
        if p1 > 1.0:
            a_score = p1 - 1.0
            a_point = 0x03
            a_is_further_side = True
        else:
            a_score = 1.0 - p1
            a_point = 0x04
            a_is_further_side = False

        # Decide between point (0,1,0) and (1,0,1) as closest
        var p2 = xins + zins
        var b_score: Float64
        var b_point: Int
        var b_is_further_side: Bool
        if p2 > 1.0:
            b_score = p2 - 1.0
            b_point = 0x05
            b_is_further_side = True
        else:
            b_score = 1.0 - p2
            b_point = 0x02
            b_is_further_side = False

        # The closest out of the two (1,0,0) and (0,1,1) will replace the
        # furthest out of the two decided above, if closer.
        var p3 = yins + zins
        if p3 > 1.0:
            var score = p3 - 1.0
            if a_score <= b_score and a_score < score:
                a_point = 0x06
                a_is_further_side = True
            elif a_score > b_score and b_score < score:
                b_point = 0x06
                b_is_further_side = True
        else:
            var score = 1.0 - p3
            if a_score <= b_score and a_score < score:
                a_point = 0x01
                a_is_further_side = False
            elif a_score > b_score and b_score < score:
                b_point = 0x01
                b_is_further_side = False

        # Where each of the two closest points are determines how the extra
        # two vertices are calculated.
        if a_is_further_side == b_is_further_side:
            if a_is_further_side:  # Both closest points on (1,1,1) side

                # One of the two extra points is (1,1,1)
                dx_ext0 = dx0 - 1.0 - 3.0 * SQUISH_CONSTANT3
                dy_ext0 = dy0 - 1.0 - 3.0 * SQUISH_CONSTANT3
                dz_ext0 = dz0 - 1.0 - 3.0 * SQUISH_CONSTANT3
                xsv_ext0 = xsb + 1
                ysv_ext0 = ysb + 1
                zsv_ext0 = zsb + 1

                # Other extra point is based on the shared axis.
                var c = a_point & b_point
                if (c & 0x01) != 0:
                    dx_ext1 = dx0 - 2.0 - 2.0 * SQUISH_CONSTANT3
                    dy_ext1 = dy0 - 2.0 * SQUISH_CONSTANT3
                    dz_ext1 = dz0 - 2.0 * SQUISH_CONSTANT3
                    xsv_ext1 = xsb + 2
                    ysv_ext1 = ysb
                    zsv_ext1 = zsb
                elif (c & 0x02) != 0:
                    dx_ext1 = dx0 - 2.0 * SQUISH_CONSTANT3
                    dy_ext1 = dy0 - 2.0 - 2.0 * SQUISH_CONSTANT3
                    dz_ext1 = dz0 - 2.0 * SQUISH_CONSTANT3
                    xsv_ext1 = xsb
                    ysv_ext1 = ysb + 2
                    zsv_ext1 = zsb
                else:
                    dx_ext1 = dx0 - 2.0 * SQUISH_CONSTANT3
                    dy_ext1 = dy0 - 2.0 * SQUISH_CONSTANT3
                    dz_ext1 = dz0 - 2.0 - 2.0 * SQUISH_CONSTANT3
                    xsv_ext1 = xsb
                    ysv_ext1 = ysb
                    zsv_ext1 = zsb + 2
            else:  # Both closest points on (0,0,0) side

                # One of the two extra points is (0,0,0)
                dx_ext0 = dx0
                dy_ext0 = dy0
                dz_ext0 = dz0
                xsv_ext0 = xsb
                ysv_ext0 = ysb
                zsv_ext0 = zsb

                # Other extra point is based on the omitted axis.
                var c = a_point | b_point
                if (c & 0x01) == 0:
                    dx_ext1 = dx0 + 1.0 - SQUISH_CONSTANT3
                    dy_ext1 = dy0 - 1.0 - SQUISH_CONSTANT3
                    dz_ext1 = dz0 - 1.0 - SQUISH_CONSTANT3
                    xsv_ext1 = xsb - 1
                    ysv_ext1 = ysb + 1
                    zsv_ext1 = zsb + 1
                elif (c & 0x02) == 0:
                    dx_ext1 = dx0 - 1.0 - SQUISH_CONSTANT3
                    dy_ext1 = dy0 + 1.0 - SQUISH_CONSTANT3
                    dz_ext1 = dz0 - 1.0 - SQUISH_CONSTANT3
                    xsv_ext1 = xsb + 1
                    ysv_ext1 = ysb - 1
                    zsv_ext1 = zsb + 1
                else:
                    dx_ext1 = dx0 - 1.0 - SQUISH_CONSTANT3
                    dy_ext1 = dy0 - 1.0 - SQUISH_CONSTANT3
                    dz_ext1 = dz0 + 1.0 - SQUISH_CONSTANT3
                    xsv_ext1 = xsb + 1
                    ysv_ext1 = ysb + 1
                    zsv_ext1 = zsb - 1
        else:  # One point on (0,0,0) side, one point on (1,1,1) side
            var c1: Int
            var c2: Int
            if a_is_further_side:
                c1 = a_point
                c2 = b_point
            else:
                c1 = b_point
                c2 = a_point

            # One contribution is a permutation of (1,1,-1)
            if (c1 & 0x01) == 0:
                dx_ext0 = dx0 + 1.0 - SQUISH_CONSTANT3
                dy_ext0 = dy0 - 1.0 - SQUISH_CONSTANT3
                dz_ext0 = dz0 - 1.0 - SQUISH_CONSTANT3
                xsv_ext0 = xsb - 1
                ysv_ext0 = ysb + 1
                zsv_ext0 = zsb + 1
            elif (c1 & 0x02) == 0:
                dx_ext0 = dx0 - 1.0 - SQUISH_CONSTANT3
                dy_ext0 = dy0 + 1.0 - SQUISH_CONSTANT3
                dz_ext0 = dz0 - 1.0 - SQUISH_CONSTANT3
                xsv_ext0 = xsb + 1
                ysv_ext0 = ysb - 1
                zsv_ext0 = zsb + 1
            else:
                dx_ext0 = dx0 - 1.0 - SQUISH_CONSTANT3
                dy_ext0 = dy0 - 1.0 - SQUISH_CONSTANT3
                dz_ext0 = dz0 + 1.0 - SQUISH_CONSTANT3
                xsv_ext0 = xsb + 1
                ysv_ext0 = ysb + 1
                zsv_ext0 = zsb - 1

            # One contribution is a permutation of (0,0,2)
            dx_ext1 = dx0 - 2.0 * SQUISH_CONSTANT3
            dy_ext1 = dy0 - 2.0 * SQUISH_CONSTANT3
            dz_ext1 = dz0 - 2.0 * SQUISH_CONSTANT3
            xsv_ext1 = xsb
            ysv_ext1 = ysb
            zsv_ext1 = zsb
            if (c2 & 0x01) != 0:
                dx_ext1 -= 2.0
                xsv_ext1 += 2
            elif (c2 & 0x02) != 0:
                dy_ext1 -= 2.0
                ysv_ext1 += 2
            else:
                dz_ext1 -= 2.0
                zsv_ext1 += 2

        # Contribution (1,0,0)
        var dx1 = dx0 - 1.0 - SQUISH_CONSTANT3
        var dy1 = dy0 - SQUISH_CONSTANT3
        var dz1 = dz0 - SQUISH_CONSTANT3
        var attn1 = 2.0 - dx1 * dx1 - dy1 * dy1 - dz1 * dz1
        if attn1 > 0.0:
            attn1 *= attn1
            value += attn1 * attn1 * extrapolate3(state, xsb + 1, ysb, zsb,
                                                  dx1, dy1, dz1)

        # Contribution (0,1,0)
        var dx2 = dx0 - SQUISH_CONSTANT3
        var dy2 = dy0 - 1.0 - SQUISH_CONSTANT3
        var dz2 = dz1
        var attn2 = 2.0 - dx2 * dx2 - dy2 * dy2 - dz2 * dz2
        if attn2 > 0.0:
            attn2 *= attn2
            value += attn2 * attn2 * extrapolate3(state, xsb, ysb + 1, zsb,
                                                  dx2, dy2, dz2)

        # Contribution (0,0,1)
        var dx3 = dx2
        var dy3 = dy1
        var dz3 = dz0 - 1.0 - SQUISH_CONSTANT3
        var attn3 = 2.0 - dx3 * dx3 - dy3 * dy3 - dz3 * dz3
        if attn3 > 0.0:
            attn3 *= attn3
            value += attn3 * attn3 * extrapolate3(state, xsb, ysb, zsb + 1,
                                                  dx3, dy3, dz3)

        # Contribution (1,1,0)
        var dx4 = dx0 - 1.0 - 2.0 * SQUISH_CONSTANT3
        var dy4 = dy0 - 1.0 - 2.0 * SQUISH_CONSTANT3
        var dz4 = dz0 - 2.0 * SQUISH_CONSTANT3
        var attn4 = 2.0 - dx4 * dx4 - dy4 * dy4 - dz4 * dz4
        if attn4 > 0.0:
            attn4 *= attn4
            value += attn4 * attn4 * extrapolate3(state, xsb + 1, ysb + 1,
                                                  zsb, dx4, dy4, dz4)

        # Contribution (1,0,1)
        var dx5 = dx4
        var dy5 = dy0 - 2.0 * SQUISH_CONSTANT3
        var dz5 = dz0 - 1.0 - 2.0 * SQUISH_CONSTANT3
        var attn5 = 2.0 - dx5 * dx5 - dy5 * dy5 - dz5 * dz5
        if attn5 > 0.0:
            attn5 *= attn5
            value += attn5 * attn5 * extrapolate3(state, xsb + 1, ysb,
                                                  zsb + 1, dx5, dy5, dz5)

        # Contribution (0,1,1)
        var dx6 = dx0 - 2.0 * SQUISH_CONSTANT3
        var dy6 = dy4
        var dz6 = dz5
        var attn6 = 2.0 - dx6 * dx6 - dy6 * dy6 - dz6 * dz6
        if attn6 > 0.0:
            attn6 *= attn6
            value += attn6 * attn6 * extrapolate3(state, xsb, ysb + 1,
                                                  zsb + 1, dx6, dy6, dz6)

    # First extra vertex
    var attn_ext0 = 2.0 - dx_ext0 * dx_ext0 - dy_ext0 * dy_ext0 - dz_ext0 * dz_ext0
    if attn_ext0 > 0.0:
        attn_ext0 *= attn_ext0
        value += attn_ext0 * attn_ext0 * extrapolate3(state, xsv_ext0,
                                                     ysv_ext0, zsv_ext0,
                                                     dx_ext0, dy_ext0,
                                                     dz_ext0)

    # Second extra vertex
    var attn_ext1 = 2.0 - dx_ext1 * dx_ext1 - dy_ext1 * dy_ext1 - dz_ext1 * dz_ext1
    if attn_ext1 > 0.0:
        attn_ext1 *= attn_ext1
        value += attn_ext1 * attn_ext1 * extrapolate3(state, xsv_ext1,
                                                     ysv_ext1, zsv_ext1,
                                                     dx_ext1, dy_ext1,
                                                     dz_ext1)

    return value / NORM_CONSTANT3
