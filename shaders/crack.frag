#version 450
/* crack.frag -- procedural Minecraft destroy-stage overlay. No texture:
 * the block face is quantized to a 16x16 "texel" grid (like Minecraft's
 * 16x16 block textures), and two value-noise octaves evaluated per cell
 * form crack-ish blotches whose coverage grows with the dig progress
 * (push.misc.x, forwarded by crack.vert). The overlay is alpha-blended
 * dark pixels over the block, like the crack sprites in Minecraft. */

layout(location = 0) out vec4 fragColor;

layout(location = 0) in vec2 v_uv;
layout(location = 1) in float v_progress;

float hash21(vec2 p) {
    return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453);
}

/* smooth value noise on a coarse lattice */
float vnoise(vec2 p) {
    vec2 i = floor(p);
    vec2 f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    float a = hash21(i);
    float b = hash21(i + vec2(1.0, 0.0));
    float c = hash21(i + vec2(0.0, 1.0));
    float d = hash21(i + vec2(1.0, 1.0));
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}

void main() {
    /* quantize to the 16x16 per-face cell grid (evaluate the noise once
     * per "texel" so the pattern reads pixelated like Minecraft) */
    vec2 cell = floor(v_uv * 16.0);
    vec2 cc = (cell + 0.5) / 16.0;
    float n1 = vnoise(cc * 5.0 + vec2(13.7, 7.1));
    float n2 = vnoise(cc * 9.0 + vec2(41.3, 27.9));
    float crack = min(n1, n2);

    /* coverage threshold sweeps from ~none at progress 0 to ~all at 1 */
    float stage = clamp(v_progress, 0.0, 1.0);
    float on = step(1.0 - stage * 0.92, crack);

    fragColor = vec4(0.03, 0.02, 0.01, 0.55 * on);
}
