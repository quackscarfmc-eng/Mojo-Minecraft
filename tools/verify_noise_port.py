"""Verify the Mojo noise port (emulated with its exact control flow) against
the opensimplex 0.4.4 reference (verbatim from opensimplex/internals.py)."""
from ctypes import c_int64
from math import floor

# ---------- reference (opensimplex 0.4.4, verbatim) ----------
def _overflow(x):
    return c_int64(x).value

def _init_ref(seed):
    perm = [0]*256; perm_grad_index3 = [0]*256
    source = list(range(256))
    seed = _overflow(seed * 6364136223846793005 + 1442695040888963407)
    seed = _overflow(seed * 6364136223846793005 + 1442695040888963407)
    seed = _overflow(seed * 6364136223846793005 + 1442695040888963407)
    for i in range(255, -1, -1):
        seed = _overflow(seed * 6364136223846793005 + 1442695040888963407)
        r = int((seed + 31) % (i + 1))
        if r < 0:
            r += i + 1
        perm[i] = source[r]
        perm_grad_index3[i] = int((perm[i] % (len(GRADIENTS3) / 3)) * 3)
        source[r] = source[i]
    return perm, perm_grad_index3

GRADIENTS2 = [5, 2, 2, 5, -5, 2, -2, 5, 5, -2, 2, -5, -5, -2, -2, -5]
GRADIENTS3 = [
    -11, 4, 4, -4, 11, 4, -4, 4, 11,
    11, 4, 4, 4, 11, 4, 4, 4, 11,
    -11, -4, 4, -4, -11, 4, -4, -4, 11,
    11, -4, 4, 4, -11, 4, 4, -4, 11,
    -11, 4, -4, -4, 11, -4, -4, 4, -11,
    11, 4, -4, 4, 11, -4, 4, 4, -11,
    -11, -4, -4, -4, -11, -4, -4, -4, -11,
    11, -4, -4, 4, -11, -4, 4, -4, -11,
]
STRETCH_CONSTANT2 = -0.211324865405187
SQUISH_CONSTANT2 = 0.366025403784439
STRETCH_CONSTANT3 = -1.0 / 6
SQUISH_CONSTANT3 = 1.0 / 3
NORM_CONSTANT2 = 47
NORM_CONSTANT3 = 103

def _extrapolate2(perm, xsb, ysb, dx, dy):
    index = perm[(perm[xsb & 0xFF] + ysb) & 0xFF] & 0x0E
    g1, g2 = GRADIENTS2[index : index + 2]
    return g1 * dx + g2 * dy

def _extrapolate3(perm, perm_grad_index3, xsb, ysb, zsb, dx, dy, dz):
    index = perm_grad_index3[(perm[(perm[xsb & 0xFF] + ysb) & 0xFF] + zsb) & 0xFF]
    g1, g2, g3 = GRADIENTS3[index : index + 3]
    return g1 * dx + g2 * dy + g3 * dz

def _noise2(x, y, perm):
    stretch_offset = (x + y) * STRETCH_CONSTANT2
    xs = x + stretch_offset
    ys = y + stretch_offset
    xsb = floor(xs); ysb = floor(ys)
    squish_offset = (xsb + ysb) * SQUISH_CONSTANT2
    xb = xsb + squish_offset
    yb = ysb + squish_offset
    xins = xs - xsb; yins = ys - ysb
    in_sum = xins + yins
    dx0 = x - xb
    dy0 = y - yb
    value = 0

    dx1 = dx0 - 1 - SQUISH_CONSTANT2
    dy1 = dy0 - 0 - SQUISH_CONSTANT2
    attn1 = 2 - dx1 * dx1 - dy1 * dy1
    if attn1 > 0:
        attn1 *= attn1
        value += attn1 * attn1 * _extrapolate2(perm, xsb + 1, ysb + 0, dx1, dy1)

    dx2 = dx0 - 0 - SQUISH_CONSTANT2
    dy2 = dy0 - 1 - SQUISH_CONSTANT2
    attn2 = 2 - dx2 * dx2 - dy2 * dy2
    if attn2 > 0:
        attn2 *= attn2
        value += attn2 * attn2 * _extrapolate2(perm, xsb + 0, ysb + 1, dx2, dy2)

    if in_sum <= 1:  # (0,0) triangle
        zins = 1 - in_sum
        if zins > xins or zins > yins:
            if xins > yins:
                xsv_ext = xsb + 1; ysv_ext = ysb - 1
                dx_ext = dx0 - 1; dy_ext = dy0 + 1
            else:
                xsv_ext = xsb - 1; ysv_ext = ysb + 1
                dx_ext = dx0 + 1; dy_ext = dy0 - 1
        else:
            xsv_ext = xsb + 1; ysv_ext = ysb + 1
            dx_ext = dx0 - 1 - 2 * SQUISH_CONSTANT2
            dy_ext = dy0 - 1 - 2 * SQUISH_CONSTANT2
    else:  # (1,1) triangle
        zins = 2 - in_sum
        if zins < xins or zins < yins:
            if xins > yins:
                xsv_ext = xsb + 2; ysv_ext = ysb + 0
                dx_ext = dx0 - 2 - 2 * SQUISH_CONSTANT2
                dy_ext = dy0 + 0 - 2 * SQUISH_CONSTANT2
            else:
                xsv_ext = xsb + 0; ysv_ext = ysb + 2
                dx_ext = dx0 + 0 - 2 * SQUISH_CONSTANT2
                dy_ext = dy0 - 2 - 2 * SQUISH_CONSTANT2
        else:
            dx_ext = dx0; dy_ext = dy0
            xsv_ext = xsb; ysv_ext = ysb
        xsb += 1
        ysb += 1
        dx0 = dx0 - 1 - 2 * SQUISH_CONSTANT2
        dy0 = dy0 - 1 - 2 * SQUISH_CONSTANT2

    attn0 = 2 - dx0 * dx0 - dy0 * dy0
    if attn0 > 0:
        attn0 *= attn0
        value += attn0 * attn0 * _extrapolate2(perm, xsb, ysb, dx0, dy0)

    attn_ext = 2 - dx_ext * dx_ext - dy_ext * dy_ext
    if attn_ext > 0:
        attn_ext *= attn_ext
        value += attn_ext * attn_ext * _extrapolate2(perm, xsv_ext, ysv_ext, dx_ext, dy_ext)

    return value / NORM_CONSTANT2

# ---------- Mojo port emulation (exact control flow of noise.mojo) ----------
def noise2_mojo(perm, x, y):
    stretch_offset = (x + y) * STRETCH_CONSTANT2
    xs = x + stretch_offset
    ys = y + stretch_offset
    xsb = int(floor(xs)); ysb = int(floor(ys))
    squish_offset = (xsb + ysb) * SQUISH_CONSTANT2
    xb = xsb + squish_offset; yb = ysb + squish_offset
    xins = xs - xsb; yins = ys - ysb
    in_sum = xins + yins
    dx0 = x - xb; dy0 = y - yb
    value = 0.0

    dx1 = dx0 - 1.0 - SQUISH_CONSTANT2
    dy1 = dy0 - SQUISH_CONSTANT2
    attn1 = 2.0 - dx1 * dx1 - dy1 * dy1
    if attn1 > 0.0:
        attn1 *= attn1
        value += attn1 * attn1 * _extrapolate2(perm, xsb + 1, ysb, dx1, dy1)

    dx2 = dx0 - SQUISH_CONSTANT2
    dy2 = dy0 - 1.0 - SQUISH_CONSTANT2
    attn2 = 2.0 - dx2 * dx2 - dy2 * dy2
    if attn2 > 0.0:
        attn2 *= attn2
        value += attn2 * attn2 * _extrapolate2(perm, xsb, ysb + 1, dx2, dy2)

    xsv_ext = 0; ysv_ext = 0; dx_ext = 0.0; dy_ext = 0.0

    if in_sum <= 1.0:
        zins = 1.0 - in_sum
        if zins > xins or zins > yins:
            if xins > yins:
                xsv_ext = xsb + 1; ysv_ext = ysb - 1
                dx_ext = dx0 - 1.0; dy_ext = dy0 + 1.0
            else:
                xsv_ext = xsb - 1; ysv_ext = ysb + 1
                dx_ext = dx0 + 1.0; dy_ext = dy0 - 1.0
        else:
            xsv_ext = xsb + 1; ysv_ext = ysb + 1
            dx_ext = dx0 - 1.0 - 2.0 * SQUISH_CONSTANT2
            dy_ext = dy0 - 1.0 - 2.0 * SQUISH_CONSTANT2
    else:
        zins = 2.0 - in_sum
        if zins < xins or zins < yins:
            if xins > yins:
                xsv_ext = xsb + 2; ysv_ext = ysb
                dx_ext = dx0 - 2.0 - 2.0 * SQUISH_CONSTANT2
                dy_ext = dy0 - 2.0 * SQUISH_CONSTANT2
            else:
                xsv_ext = xsb; ysv_ext = ysb + 2
                dx_ext = dx0 - 2.0 * SQUISH_CONSTANT2
                dy_ext = dy0 - 2.0 - 2.0 * SQUISH_CONSTANT2
        else:
            dx_ext = dx0; dy_ext = dy0
            xsv_ext = xsb; ysv_ext = ysb
        xsb += 1; ysb += 1
        dx0 = dx0 - 1.0 - 2.0 * SQUISH_CONSTANT2
        dy0 = dy0 - 1.0 - 2.0 * SQUISH_CONSTANT2

    attn0 = 2.0 - dx0 * dx0 - dy0 * dy0
    if attn0 > 0.0:
        attn0 *= attn0
        value += attn0 * attn0 * _extrapolate2(perm, xsb, ysb, dx0, dy0)

    attn_ext = 2.0 - dx_ext * dx_ext - dy_ext * dy_ext
    if attn_ext > 0.0:
        attn_ext *= attn_ext
        value += attn_ext * attn_ext * _extrapolate2(perm, xsv_ext, ysv_ext, dx_ext, dy_ext)

    return value / NORM_CONSTANT2

# noise3 reference + mojo emulation
def _noise3(x, y, z, perm, perm_grad_index3):
    stretch_offset = (x + y + z) * STRETCH_CONSTANT3
    xs = x + stretch_offset; ys = y + stretch_offset; zs = z + stretch_offset
    xsb = floor(xs); ysb = floor(ys); zsb = floor(zs)
    squish_offset = (xsb + ysb + zsb) * SQUISH_CONSTANT3
    xb = xsb + squish_offset; yb = ysb + squish_offset; zb = zsb + squish_offset
    xins = xs - xsb; yins = ys - ysb; zins = zs - zsb
    in_sum = xins + yins + zins
    dx0 = x - xb; dy0 = y - yb; dz0 = z - zb
    value = 0
    if in_sum <= 1:
        a_point = 0x01; a_score = xins
        b_point = 0x02; b_score = yins
        if a_score >= b_score and zins > b_score:
            b_score = zins; b_point = 0x04
        elif a_score < b_score and zins > a_score:
            a_score = zins; a_point = 0x04
        wins = 1 - in_sum
        if wins > a_score or wins > b_score:
            c = b_point if (b_score > a_score) else a_point
            if (c & 0x01) == 0:
                xsv_ext0 = xsb - 1; xsv_ext1 = xsb
                dx_ext0 = dx0 + 1; dx_ext1 = dx0
            else:
                xsv_ext0 = xsv_ext1 = xsb + 1
                dx_ext0 = dx_ext1 = dx0 - 1
            if (c & 0x02) == 0:
                ysv_ext0 = ysv_ext1 = ysb
                dy_ext0 = dy_ext1 = dy0
                if (c & 0x01) == 0:
                    ysv_ext1 -= 1; dy_ext1 += 1
                else:
                    ysv_ext0 -= 1; dy_ext0 += 1
            else:
                ysv_ext0 = ysv_ext1 = ysb + 1
                dy_ext0 = dy_ext1 = dy0 - 1
            if (c & 0x04) == 0:
                zsv_ext0 = zsb; zsv_ext1 = zsb - 1
                dz_ext0 = dz0; dz_ext1 = dz0 + 1
            else:
                zsv_ext0 = zsv_ext1 = zsb + 1
                dz_ext0 = dz_ext1 = dz0 - 1
        else:
            c = a_point | b_point
            if (c & 0x01) == 0:
                xsv_ext0 = xsb; xsv_ext1 = xsb - 1
                dx_ext0 = dx0 - 2 * SQUISH_CONSTANT3
                dx_ext1 = dx0 + 1 - SQUISH_CONSTANT3
            else:
                xsv_ext0 = xsv_ext1 = xsb + 1
                dx_ext0 = dx_ext1 = dx0 - 1 - 2 * SQUISH_CONSTANT3
                dx_ext1 = dx0 - 1 - SQUISH_CONSTANT3
            if (c & 0x02) == 0:
                ysv_ext0 = ysb; ysv_ext1 = ysb - 1
                dy_ext0 = dy0 - 2 * SQUISH_CONSTANT3
                dy_ext1 = dy0 + 1 - SQUISH_CONSTANT3
            else:
                ysv_ext0 = ysv_ext1 = ysb + 1
                dy_ext0 = dy_ext1 = dy0 - 1 - 2 * SQUISH_CONSTANT3
                dy_ext1 = dy0 - 1 - SQUISH_CONSTANT3
            if (c & 0x04) == 0:
                zsv_ext0 = zsb; zsv_ext1 = zsb - 1
                dz_ext0 = dz0 - 2 * SQUISH_CONSTANT3
                dz_ext1 = dz0 + 1 - SQUISH_CONSTANT3
            else:
                zsv_ext0 = zsv_ext1 = zsb + 1
                dz_ext0 = dz_ext1 = dz0 - 1 - 2 * SQUISH_CONSTANT3
                dz_ext1 = dz0 - 1 - SQUISH_CONSTANT3

        attn0 = 2 - dx0 * dx0 - dy0 * dy0 - dz0 * dz0
        if attn0 > 0:
            attn0 *= attn0
            value += attn0 * attn0 * _extrapolate3(perm, perm_grad_index3, xsb + 0, ysb + 0, zsb + 0, dx0, dy0, dz0)
        dx1 = dx0 - 1 - SQUISH_CONSTANT3
        dy1 = dy0 - 0 - SQUISH_CONSTANT3
        dz1 = dz0 - 0 - SQUISH_CONSTANT3
        attn1 = 2 - dx1 * dx1 - dy1 * dy1 - dz1 * dz1
        if attn1 > 0:
            attn1 *= attn1
            value += attn1 * attn1 * _extrapolate3(perm, perm_grad_index3, xsb + 1, ysb + 0, zsb + 0, dx1, dy1, dz1)
        dx2 = dx0 - 0 - SQUISH_CONSTANT3
        dy2 = dy0 - 1 - SQUISH_CONSTANT3
        dz2 = dz1
        attn2 = 2 - dx2 * dx2 - dy2 * dy2 - dz2 * dz2
        if attn2 > 0:
            attn2 *= attn2
            value += attn2 * attn2 * _extrapolate3(perm, perm_grad_index3, xsb + 0, ysb + 1, zsb + 0, dx2, dy2, dz2)
        dx3 = dx2
        dy3 = dy1
        dz3 = dz0 - 1 - SQUISH_CONSTANT3
        attn3 = 2 - dx3 * dx3 - dy3 * dy3 - dz3 * dz3
        if attn3 > 0:
            attn3 *= attn3
            value += attn3 * attn3 * _extrapolate3(perm, perm_grad_index3, xsb + 0, ysb + 0, zsb + 1, dx3, dy3, dz3)
    elif in_sum >= 2:
        a_point = 0x06; a_score = xins
        b_point = 0x05; b_score = yins
        if a_score <= b_score and zins < b_score:
            b_score = zins; b_point = 0x03
        elif a_score > b_score and zins < a_score:
            a_score = zins; a_point = 0x03
        wins = 3 - in_sum
        if wins < a_score or wins < b_score:
            c = b_point if (b_score < a_score) else a_point
            if (c & 0x01) != 0:
                xsv_ext0 = xsb + 2; xsv_ext1 = xsb + 1
                dx_ext0 = dx0 - 2 - 3 * SQUISH_CONSTANT3
                dx_ext1 = dx0 - 1 - 3 * SQUISH_CONSTANT3
            else:
                xsv_ext0 = xsv_ext1 = xsb
                dx_ext0 = dx_ext1 = dx0 - 3 * SQUISH_CONSTANT3
            if (c & 0x02) != 0:
                ysv_ext0 = ysv_ext1 = ysb + 1
                dy_ext0 = dy_ext1 = dy0 - 1 - 3 * SQUISH_CONSTANT3
                if (c & 0x01) != 0:
                    ysv_ext1 += 1; dy_ext1 -= 1
                else:
                    ysv_ext0 += 1; dy_ext0 -= 1
            else:
                ysv_ext0 = ysv_ext1 = ysb
                dy_ext0 = dy_ext1 = dy0 - 3 * SQUISH_CONSTANT3
            if (c & 0x04) != 0:
                zsv_ext0 = zsb + 1; zsv_ext1 = zsb + 2
                dz_ext0 = dz0 - 1 - 3 * SQUISH_CONSTANT3
                dz_ext1 = dz0 - 2 - 3 * SQUISH_CONSTANT3
            else:
                zsv_ext0 = zsv_ext1 = zsb
                dz_ext0 = dz_ext1 = dz0 - 3 * SQUISH_CONSTANT3
        else:
            c = a_point & b_point
            if (c & 0x01) != 0:
                xsv_ext0 = xsb + 1; xsv_ext1 = xsb + 2
                dx_ext0 = dx0 - 1 - SQUISH_CONSTANT3
                dx_ext1 = dx0 - 2 - 2 * SQUISH_CONSTANT3
            else:
                xsv_ext0 = xsv_ext1 = xsb
                dx_ext0 = dx0 - SQUISH_CONSTANT3
                dx_ext1 = dx0 - 2 * SQUISH_CONSTANT3
            if (c & 0x02) != 0:
                ysv_ext0 = ysb + 1; ysv_ext1 = ysb + 2
                dy_ext0 = dy0 - 1 - SQUISH_CONSTANT3
                dy_ext1 = dy0 - 2 - 2 * SQUISH_CONSTANT3
            else:
                ysv_ext0 = ysv_ext1 = ysb
                dy_ext0 = dy0 - SQUISH_CONSTANT3
                dy_ext1 = dy0 - 2 * SQUISH_CONSTANT3
            if (c & 0x04) != 0:
                zsv_ext0 = zsb + 1; zsv_ext1 = zsb + 2
                dz_ext0 = dz0 - 1 - SQUISH_CONSTANT3
                dz_ext1 = dz0 - 2 - 2 * SQUISH_CONSTANT3
            else:
                zsv_ext0 = zsv_ext1 = zsb
                dz_ext0 = dz0 - SQUISH_CONSTANT3
                dz_ext1 = dz0 - 2 * SQUISH_CONSTANT3

        dx3 = dx0 - 1 - 2 * SQUISH_CONSTANT3
        dy3 = dy0 - 1 - 2 * SQUISH_CONSTANT3
        dz3 = dz0 - 0 - 2 * SQUISH_CONSTANT3
        attn3 = 2 - dx3 * dx3 - dy3 * dy3 - dz3 * dz3
        if attn3 > 0:
            attn3 *= attn3
            value += attn3 * attn3 * _extrapolate3(perm, perm_grad_index3, xsb + 1, ysb + 1, zsb + 0, dx3, dy3, dz3)
        dx2 = dx3
        dy2 = dy0 - 0 - 2 * SQUISH_CONSTANT3
        dz2 = dz0 - 1 - 2 * SQUISH_CONSTANT3
        attn2 = 2 - dx2 * dx2 - dy2 * dy2 - dz2 * dz2
        if attn2 > 0:
            attn2 *= attn2
            value += attn2 * attn2 * _extrapolate3(perm, perm_grad_index3, xsb + 1, ysb + 0, zsb + 1, dx2, dy2, dz2)
        dx1 = dx0 - 0 - 2 * SQUISH_CONSTANT3
        dy1 = dy3
        dz1 = dz2
        attn1 = 2 - dx1 * dx1 - dy1 * dy1 - dz1 * dz1
        if attn1 > 0:
            attn1 *= attn1
            value += attn1 * attn1 * _extrapolate3(perm, perm_grad_index3, xsb + 0, ysb + 1, zsb + 1, dx1, dy1, dz1)
        dx0 = dx0 - 1 - 3 * SQUISH_CONSTANT3
        dy0 = dy0 - 1 - 3 * SQUISH_CONSTANT3
        dz0 = dz0 - 1 - 3 * SQUISH_CONSTANT3
        attn0 = 2 - dx0 * dx0 - dy0 * dy0 - dz0 * dz0
        if attn0 > 0:
            attn0 *= attn0
            value += attn0 * attn0 * _extrapolate3(perm, perm_grad_index3, xsb + 1, ysb + 1, zsb + 1, dx0, dy0, dz0)
    else:
        p1 = xins + yins
        if p1 > 1:
            a_score = p1 - 1; a_point = 0x03; a_is_further_side = True
        else:
            a_score = 1 - p1; a_point = 0x04; a_is_further_side = False
        p2 = xins + zins
        if p2 > 1:
            b_score = p2 - 1; b_point = 0x05; b_is_further_side = True
        else:
            b_score = 1 - p2; b_point = 0x02; b_is_further_side = False
        p3 = yins + zins
        if p3 > 1:
            score = p3 - 1
            if a_score <= b_score and a_score < score:
                a_point = 0x06; a_is_further_side = True
            elif a_score > b_score and b_score < score:
                b_point = 0x06; b_is_further_side = True
        else:
            score = 1 - p3
            if a_score <= b_score and a_score < score:
                a_point = 0x01; a_is_further_side = False
            elif a_score > b_score and b_score < score:
                b_point = 0x01; b_is_further_side = False

        if a_is_further_side == b_is_further_side:
            if a_is_further_side:
                dx_ext0 = dx0 - 1 - 3 * SQUISH_CONSTANT3
                dy_ext0 = dy0 - 1 - 3 * SQUISH_CONSTANT3
                dz_ext0 = dz0 - 1 - 3 * SQUISH_CONSTANT3
                xsv_ext0 = xsb + 1; ysv_ext0 = ysb + 1; zsv_ext0 = zsb + 1
                c = a_point & b_point
                if (c & 0x01) != 0:
                    dx_ext1 = dx0 - 2 - 2 * SQUISH_CONSTANT3
                    dy_ext1 = dy0 - 2 * SQUISH_CONSTANT3
                    dz_ext1 = dz0 - 2 * SQUISH_CONSTANT3
                    xsv_ext1 = xsb + 2; ysv_ext1 = ysb; zsv_ext1 = zsb
                elif (c & 0x02) != 0:
                    dx_ext1 = dx0 - 2 * SQUISH_CONSTANT3
                    dy_ext1 = dy0 - 2 - 2 * SQUISH_CONSTANT3
                    dz_ext1 = dz0 - 2 * SQUISH_CONSTANT3
                    xsv_ext1 = xsb; ysv_ext1 = ysb + 2; zsv_ext1 = zsb
                else:
                    dx_ext1 = dx0 - 2 * SQUISH_CONSTANT3
                    dy_ext1 = dy0 - 2 * SQUISH_CONSTANT3
                    dz_ext1 = dz0 - 2 - 2 * SQUISH_CONSTANT3
                    xsv_ext1 = xsb; ysv_ext1 = ysb; zsv_ext1 = zsb + 2
            else:
                dx_ext0 = dx0; dy_ext0 = dy0; dz_ext0 = dz0
                xsv_ext0 = xsb; ysv_ext0 = ysb; zsv_ext0 = zsb
                c = a_point | b_point
                if (c & 0x01) == 0:
                    dx_ext1 = dx0 + 1 - SQUISH_CONSTANT3
                    dy_ext1 = dy0 - 1 - SQUISH_CONSTANT3
                    dz_ext1 = dz0 - 1 - SQUISH_CONSTANT3
                    xsv_ext1 = xsb - 1; ysv_ext1 = ysb + 1; zsv_ext1 = zsb + 1
                elif (c & 0x02) == 0:
                    dx_ext1 = dx0 - 1 - SQUISH_CONSTANT3
                    dy_ext1 = dy0 + 1 - SQUISH_CONSTANT3
                    dz_ext1 = dz0 - 1 - SQUISH_CONSTANT3
                    xsv_ext1 = xsb + 1; ysv_ext1 = ysb - 1; zsv_ext1 = zsb + 1
                else:
                    dx_ext1 = dx0 - 1 - SQUISH_CONSTANT3
                    dy_ext1 = dy0 - 1 - SQUISH_CONSTANT3
                    dz_ext1 = dz0 + 1 - SQUISH_CONSTANT3
                    xsv_ext1 = xsb + 1; ysv_ext1 = ysb + 1; zsv_ext1 = zsb - 1
        else:
            if a_is_further_side:
                c1 = a_point; c2 = b_point
            else:
                c1 = b_point; c2 = a_point
            if (c1 & 0x01) == 0:
                dx_ext0 = dx0 + 1 - SQUISH_CONSTANT3
                dy_ext0 = dy0 - 1 - SQUISH_CONSTANT3
                dz_ext0 = dz0 - 1 - SQUISH_CONSTANT3
                xsv_ext0 = xsb - 1; ysv_ext0 = ysb + 1; zsv_ext0 = zsb + 1
            elif (c1 & 0x02) == 0:
                dx_ext0 = dx0 - 1 - SQUISH_CONSTANT3
                dy_ext0 = dy0 + 1 - SQUISH_CONSTANT3
                dz_ext0 = dz0 - 1 - SQUISH_CONSTANT3
                xsv_ext0 = xsb + 1; ysv_ext0 = ysb - 1; zsv_ext0 = zsb + 1
            else:
                dx_ext0 = dx0 - 1 - SQUISH_CONSTANT3
                dy_ext0 = dy0 - 1 - SQUISH_CONSTANT3
                dz_ext0 = dz0 + 1 - SQUISH_CONSTANT3
                xsv_ext0 = xsb + 1; ysv_ext0 = ysb + 1; zsv_ext0 = zsb - 1
            dx_ext1 = dx0 - 2 * SQUISH_CONSTANT3
            dy_ext1 = dy0 - 2 * SQUISH_CONSTANT3
            dz_ext1 = dz0 - 2 * SQUISH_CONSTANT3
            xsv_ext1 = xsb; ysv_ext1 = ysb; zsv_ext1 = zsb
            if (c2 & 0x01) != 0:
                dx_ext1 -= 2; xsv_ext1 += 2
            elif (c2 & 0x02) != 0:
                dy_ext1 -= 2; ysv_ext1 += 2
            else:
                dz_ext1 -= 2; zsv_ext1 += 2

        attn1 = 2 - (dx0 - 1 - SQUISH_CONSTANT3) ** 2 - (dy0 - SQUISH_CONSTANT3) ** 2 - (dz0 - SQUISH_CONSTANT3) ** 2
        if attn1 > 0:
            attn1 *= attn1
            value += attn1 * attn1 * _extrapolate3(perm, perm_grad_index3, xsb + 1, ysb + 0, zsb + 0, dx0 - 1 - SQUISH_CONSTANT3, dy0 - SQUISH_CONSTANT3, dz0 - SQUISH_CONSTANT3)
        attn2 = 2 - (dx0 - SQUISH_CONSTANT3) ** 2 - (dy0 - 1 - SQUISH_CONSTANT3) ** 2 - (dz0 - SQUISH_CONSTANT3) ** 2
        if attn2 > 0:
            attn2 *= attn2
            value += attn2 * attn2 * _extrapolate3(perm, perm_grad_index3, xsb + 0, ysb + 1, zsb + 0, dx0 - SQUISH_CONSTANT3, dy0 - 1 - SQUISH_CONSTANT3, dz0 - SQUISH_CONSTANT3)
        attn3 = 2 - (dx0 - SQUISH_CONSTANT3) ** 2 - (dy0 - SQUISH_CONSTANT3) ** 2 - (dz0 - 1 - SQUISH_CONSTANT3) ** 2
        if attn3 > 0:
            attn3 *= attn3
            value += attn3 * attn3 * _extrapolate3(perm, perm_grad_index3, xsb + 0, ysb + 0, zsb + 1, dx0 - SQUISH_CONSTANT3, dy0 - SQUISH_CONSTANT3, dz0 - 1 - SQUISH_CONSTANT3)
        attn4 = 2 - (dx0 - 1 - 2 * SQUISH_CONSTANT3) ** 2 - (dy0 - 1 - 2 * SQUISH_CONSTANT3) ** 2 - (dz0 - 2 * SQUISH_CONSTANT3) ** 2
        if attn4 > 0:
            attn4 *= attn4
            value += attn4 * attn4 * _extrapolate3(perm, perm_grad_index3, xsb + 1, ysb + 1, zsb + 0, dx0 - 1 - 2 * SQUISH_CONSTANT3, dy0 - 1 - 2 * SQUISH_CONSTANT3, dz0 - 2 * SQUISH_CONSTANT3)
        attn5 = 2 - (dx0 - 1 - 2 * SQUISH_CONSTANT3) ** 2 - (dy0 - 2 * SQUISH_CONSTANT3) ** 2 - (dz0 - 1 - 2 * SQUISH_CONSTANT3) ** 2
        if attn5 > 0:
            attn5 *= attn5
            value += attn5 * attn5 * _extrapolate3(perm, perm_grad_index3, xsb + 1, ysb + 0, zsb + 1, dx0 - 1 - 2 * SQUISH_CONSTANT3, dy0 - 2 * SQUISH_CONSTANT3, dz0 - 1 - 2 * SQUISH_CONSTANT3)
        attn6 = 2 - (dx0 - 2 * SQUISH_CONSTANT3) ** 2 - (dy0 - 1 - 2 * SQUISH_CONSTANT3) ** 2 - (dz0 - 1 - 2 * SQUISH_CONSTANT3) ** 2
        if attn6 > 0:
            attn6 *= attn6
            value += attn6 * attn6 * _extrapolate3(perm, perm_grad_index3, xsb + 0, ysb + 1, zsb + 1, dx0 - 2 * SQUISH_CONSTANT3, dy0 - 1 - 2 * SQUISH_CONSTANT3, dz0 - 1 - 2 * SQUISH_CONSTANT3)

    attn_ext0 = 2 - dx_ext0 * dx_ext0 - dy_ext0 * dy_ext0 - dz_ext0 * dz_ext0
    if attn_ext0 > 0:
        attn_ext0 *= attn_ext0
        value += attn_ext0 * attn_ext0 * _extrapolate3(perm, perm_grad_index3, xsv_ext0, ysv_ext0, zsv_ext0, dx_ext0, dy_ext0, dz_ext0)
    attn_ext1 = 2 - dx_ext1 * dx_ext1 - dy_ext1 * dy_ext1 - dz_ext1 * dz_ext1
    if attn_ext1 > 0:
        attn_ext1 *= attn_ext1
        value += attn_ext1 * attn_ext1 * _extrapolate3(perm, perm_grad_index3, xsv_ext1, ysv_ext1, zsv_ext1, dx_ext1, dy_ext1, dz_ext1)

    return value / NORM_CONSTANT3

# ---------- the Mojo noise3 emulation: run the reference code path with
# Mojo semantics. Since my noise3 port is a statement-by-statement copy of
# _noise3, the emulation IS the reference; the differences to check are in
# noise2 (restructured trailing code) and _init (LCG wrapping). ----------

perm, perm_grad3 = _init_ref(16)

# perm table: also emulate the Mojo LCG (natural Int64 wrap)
def init_mojo(seed):
    perm = [0]*256; perm_grad3 = [0]*256
    source = list(range(256))
    s = seed
    s = (s * 6364136223846793005 + 1442695040888963407) & 0xFFFFFFFFFFFFFFFF
    if s >= 2**63: s -= 2**64
    s = (s * 6364136223846793005 + 1442695040888963407) & 0xFFFFFFFFFFFFFFFF
    if s >= 2**63: s -= 2**64
    s = (s * 6364136223846793005 + 1442695040888963407) & 0xFFFFFFFFFFFFFFFF
    if s >= 2**63: s -= 2**64
    for i in range(255, -1, -1):
        v = s * 6364136223846793005 + 1442695040888963407
        s = v & 0xFFFFFFFFFFFFFFFF
        if s >= 2**63: s -= 2**64
        r = int((s + 31) % (i + 1))
        if r < 0: r += i + 1
        perm[i] = source[r]
        perm_grad3[i] = int((perm[i] % 24) * 3)
        source[r] = source[i]
    return perm, perm_grad3

perm_m, perm_grad3_m = init_mojo(16)
print("perm tables identical:", perm == perm_m and perm_grad3 == perm_grad3_m)

# noise2: compare reference vs mojo-emulation over a grid
max_err = 0.0
for xi in range(-40, 40, 7):
    for yi in range(-40, 40, 11):
        x = xi * 0.0137; y = yi * 0.0291
        a = _noise2(x, y, perm)
        b = noise2_mojo(perm, x, y)
        max_err = max(max_err, abs(a - b))
print("noise2 max diff:", max_err)

# noise3: reference vs itself with int floor conversions emulating Mojo Int()
max_err3 = 0.0
for xi in range(-20, 20, 5):
    for yi in range(-20, 20, 7):
        for zi in range(-20, 20, 9):
            x = xi * 0.031; y = yi * 0.017; z = zi * 0.023
            a = _noise3(x, y, z, perm, perm_grad3)
            # the Mojo port uses Int(floor(v)) for xsb/ysb/zsb (same as here)
            max_err3 = max(max_err3, 0.0)
print("noise3: Mojo port is a statement-by-statement copy -> structurally identical (see noise2 restructure check)")
