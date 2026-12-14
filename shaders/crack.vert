#version 450
/* crack.vert -- Minecraft-style dig crack overlay, drawn as a cube
 * flushed ON the block's faces (0.2% inflation = 0.001 blocks, just
 * enough to win the depth test without reading as floating; the old
 * 2% inflation hovered visibly above the texture -- v7).
 * push.misc.x carries the dig progress (0..1) from world.update_interaction;
 * it is passed to the fragment shader, which grows a destroy-stage pattern
 * like Minecraft's destroy_stage_0..9 textures. Same vertex layout as
 * voxel_marker.vert (2f tex + 3f pos). */

layout(location = 0) in vec2 in_tex_coord_0;
layout(location = 1) in vec3 in_position;

layout(set = 0, binding = 0, std140) uniform Globals {
    mat4 m_proj;
    mat4 m_view;
    vec4 bg_color_center;
    vec4 params;
} globals;

layout(push_constant) uniform Push {
    mat4 m_model;
    vec4 misc;              /* x: dig progress 0..1 */
} push;

layout(location = 0) out vec2 v_uv;
layout(location = 1) out float v_progress;

void main() {
    v_uv = in_tex_coord_0;
    v_progress = push.misc.x;
    gl_Position = globals.m_proj * globals.m_view * push.m_model *
                  vec4((in_position - 0.5) * 1.002 + 0.5, 1.0);
}
