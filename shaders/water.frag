#version 450
/* Vulkan port of shaders/water.frag. water.png at binding 3; the original
 * declared-but-unused `uniform float water_line` is dropped.
 * INFINITE-WORLD UPDATE: the alpha fade now follows the render distance
 * (globals.fog.y, recomputed per frame) so the recentered water plane
 * always fades out under the same fog envelope as the terrain. */

layout(location = 0) out vec4 fragColor;

const vec3 gamma = vec3(2.2);
const vec3 inv_gamma = 1 / gamma;

layout(set = 0, binding = 0, std140) uniform Globals {
    mat4 m_proj;
    mat4 m_view;
    vec4 bg_color_center;
    vec4 params;            /* water_line, water_area, cloud_scale, u_time */
    vec4 fog;               /* y: water alpha fade coefficient */
} globals;

layout(set = 0, binding = 3) uniform sampler2D u_texture_0;

layout(location = 0) in vec2 uv;

void main() {
    vec3 tex_col = texture(u_texture_0, uv).rgb;
    tex_col = pow(tex_col, gamma);

    // fog
    float fog_dist = gl_FragCoord.z / gl_FragCoord.w;
    float alpha = mix(0.5, 0.0, 1.0 - exp(-globals.fog.y * fog_dist * fog_dist));

    // gamma corretion
    tex_col = pow(tex_col, inv_gamma);
    fragColor = vec4(tex_col, alpha);
}
