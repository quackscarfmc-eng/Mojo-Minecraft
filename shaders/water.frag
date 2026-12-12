#version 450
/* Vulkan port of shaders/water.frag. water.png at binding 3; the original
 * declared-but-unused `uniform float water_line` is dropped.
 * INFINITE-WORLD UPDATE: the alpha fade follows the terrain fog envelope
 * (globals.fog.x/y: smoothstep start/end, recomputed per frame in
 * shader_program.update()) so the recentered water plane fades out under
 * exactly the same envelope as the terrain -- fully invisible before the
 * chunk-loading frontier, never exposing popped-in geometry. */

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
layout(location = 1) in vec3 v_view_pos;

void main() {
    vec3 tex_col = texture(u_texture_0, uv).rgb;
    tex_col = pow(tex_col, gamma);

    // fog: same smoothstep start/end envelope as the terrain fog (RADIAL
    // distance, length(v_view_pos) -- see chunk.frag), so the water alpha
    // reaches 0 exactly where the terrain reaches 100% fog
    float fog_dist = length(v_view_pos);
    float fog_f = smoothstep(globals.fog.x, globals.fog.y, fog_dist);
    float alpha = mix(0.5, 0.0, fog_f);

    // gamma corretion
    tex_col = pow(tex_col, inv_gamma);
    fragColor = vec4(tex_col, alpha);
}
