#version 450
/* Vulkan port of shaders/chunk.frag. Uniforms bg_color/water_line moved
 * into the Globals UBO; sampler2DArray bound at set=0 binding=1. */

layout(location = 0) out vec4 fragColor;

const vec3 gamma = vec3(2.2);
const vec3 inv_gamma = 1 / gamma;

layout(set = 0, binding = 0, std140) uniform Globals {
    mat4 m_proj;
    mat4 m_view;
    vec4 bg_color_center;   /* rgb (w unused) */
    vec4 params;            /* water_line, water_area, cloud_scale, u_time */
    vec4 fog;               /* x: chunk fog coef, y: water alpha coef */
} globals;

layout(set = 0, binding = 1) uniform sampler2DArray u_texture_array_0;

layout(location = 0) flat in int voxel_id;   /* must match chunk.vert: */
layout(location = 1) flat in int face_id;    /* voxel_id@0, face_id@1  */
layout(location = 2) in vec2 uv;
layout(location = 3) in float shading;
layout(location = 4) in vec3 frag_world_pos;
layout(location = 5) in vec3 v_view_pos;
layout(location = 6) in float v_alpha;

void main() {
    vec2 face_uv = uv;
    face_uv.x = uv.x / 3.0 - min(face_id, 2) / 3.0;

    vec3 tex_col = texture(u_texture_array_0, vec3(face_uv, voxel_id)).rgb;
    tex_col = pow(tex_col, gamma);

    tex_col *= shading;

    // underwater effect
    if (frag_world_pos.y < globals.params.x) tex_col *= vec3(0.0, 0.3, 1.0);

    //fog
    // the streamed world has no far world edge; the fog exists to hide
    // the chunk-loading frontier. fog.x/fog.y are START/END distances in
    // RADIAL view-space blocks (length(v_view_pos), not gl_FragCoord.z/w:
    // view depth would leave the off-axis frame edges under-fogged and
    // let chunks pop through there). shader_program.update() derives the
    // envelope from the world's MESHED frontier every frame, so newly
    // meshed chunks always appear strictly behind the fully-opaque band
    // -- no visible pop-in/pop-out even while streaming lags behind a
    // freshly raised render distance.
    float fog_dist = length(v_view_pos);
    float fog_f = smoothstep(globals.fog.x, globals.fog.y, fog_dist);
    tex_col = mix(tex_col, globals.bg_color_center.rgb, fog_f);

    tex_col = pow(tex_col, inv_gamma);
    /* alpha = the per-draw "half render" fade (see chunk.vert); the
     * terrain pipeline is alpha-blended so chunks past the render
     * distance cutoff dissolve into the sky instead of vanishing. */
    fragColor = vec4(tex_col, v_alpha);
}
