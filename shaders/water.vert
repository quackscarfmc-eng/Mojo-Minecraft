#version 450
/* Vulkan port of shaders/water.vert. water_area/water_line moved into
 * the Globals UBO (params.y / params.x).
 *
 * INFINITE-WORLD UPDATE: the water plane follows the camera. Its model
 * matrix (push.m_model, pure xz translation snapped to whole blocks) is
 * pushed by world_objects/water.mojo every frame, and the UVs are now
 * derived from WORLD coordinates, so the texture pattern stays glued to
 * the world however far the player roams (1 repeat per block, matching
 * the original uv = in_tex_coord * water_area over an equally-sized
 * quad). */

layout(location = 0) in vec2 in_tex_coord;
layout(location = 1) in vec3 in_position;

layout(set = 0, binding = 0, std140) uniform Globals {
    mat4 m_proj;
    mat4 m_view;
    vec4 bg_color_center;
    vec4 params;            /* water_line, water_area, cloud_scale, u_time */
    vec4 fog;
} globals;

layout(push_constant) uniform Push {
    mat4 m_model;           /* xz translation snapped to whole blocks */
    vec4 misc;              /* unused */
} push;

layout(location = 0) out vec2 uv;
layout(location = 1) out vec3 v_view_pos;

void main() {
    /* local quad (0..1)^2 -> span water_area blocks -> world via model */
    vec3 pos = vec3(in_position.x, 0.0, in_position.z) * globals.params.y;
    vec4 world = push.m_model * vec4(pos, 1.0);
    world.y += globals.params.x;
    uv = world.xz;                  /* world coords: per-block repeat */
    /* radial view-space distance for the fog (see chunk.frag) */
    vec4 view_pos = globals.m_view * vec4(world.xyz, 1.0);
    v_view_pos = view_pos.xyz;
    gl_Position = globals.m_proj * view_pos;
}
