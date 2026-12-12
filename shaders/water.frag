#version 450
/* Vulkan port of shaders/water.frag. water.png at binding 3; the original
 * declared-but-unused `uniform float water_line` is dropped. */

layout(location = 0) out vec4 fragColor;

const vec3 gamma = vec3(2.2);
const vec3 inv_gamma = 1 / gamma;

layout(set = 0, binding = 3) uniform sampler2D u_texture_0;

layout(location = 0) in vec2 uv;

void main() {
    vec3 tex_col = texture(u_texture_0, uv).rgb;
    tex_col = pow(tex_col, gamma);

    // fog
    float fog_dist = gl_FragCoord.z / gl_FragCoord.w;
    // extreme-scale retune: the ocean now stretches thousands of blocks;
    // soften the alpha fade (2e-6 -> 6e-7) so distant water stays visible
    float alpha = mix(0.5, 0.0, 1.0 - exp(-0.0000006 * fog_dist * fog_dist));

    // gamma corretion
    tex_col = pow(tex_col, inv_gamma);
    fragColor = vec4(tex_col, alpha);
}
