#version 450
/* Vulkan port of shaders/chunk.frag. Uniforms bg_color/water_line moved
 * into the Globals UBO; sampler2DArray bound at set=0 binding=1. */

layout(location = 0) out vec4 fragColor;

const vec3 gamma = vec3(2.2);
const vec3 inv_gamma = 1 / gamma;

layout(set = 0, binding = 0, std140) uniform Globals {
    mat4 m_proj;
    mat4 m_view;
    vec4 bg_color_center;   /* rgb + world center in w */
    vec4 params;            /* water_line, water_area, cloud_scale, u_time */
} globals;

layout(set = 0, binding = 1) uniform sampler2DArray u_texture_array_0;

layout(location = 0) flat in int voxel_id;   /* must match chunk.vert: */
layout(location = 1) flat in int face_id;    /* voxel_id@0, face_id@1  */
layout(location = 2) in vec2 uv;
layout(location = 3) in float shading;
layout(location = 4) in vec3 frag_world_pos;

void main() {
    vec2 face_uv = uv;
    face_uv.x = uv.x / 3.0 - min(face_id, 2) / 3.0;

    vec3 tex_col = texture(u_texture_array_0, vec3(face_uv, voxel_id)).rgb;
    tex_col = pow(tex_col, gamma);

    tex_col *= shading;

    // underwater effect
    if (frag_world_pos.y < globals.params.x) tex_col *= vec3(0.0, 0.3, 1.0);

    //fog
    // extreme-scale retune: the original constant (1e-5) saturated at
    // ~1000 blocks -- tuned for a 960-wide world, it erased the giant
    // ridgelines this generator builds 300-800 blocks out. 3e-6 keeps
    // ~21% haze at 300, ~59% at 600 and melts the horizon (~96%) at 1400.
    float fog_dist = gl_FragCoord.z / gl_FragCoord.w;
    tex_col = mix(tex_col, globals.bg_color_center.rgb,
                  (1.0 - exp2(-0.000003 * fog_dist * fog_dist)));

    tex_col = pow(tex_col, inv_gamma);
    fragColor = vec4(tex_col, 1.0);
}
