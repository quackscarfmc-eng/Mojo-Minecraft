#version 450
/* Vulkan port of shaders/water.vert. water_area/water_line moved into
 * the Globals UBO (params.y / params.x). Unused m_view_proj dropped. */

layout(location = 0) in vec2 in_tex_coord;
layout(location = 1) in vec3 in_position;

layout(set = 0, binding = 0, std140) uniform Globals {
    mat4 m_proj;
    mat4 m_view;
    vec4 bg_color_center;
    vec4 params;            /* water_line, water_area, cloud_scale, u_time */
} globals;

layout(location = 0) out vec2 uv;

void main() {
    vec3 pos = in_position;
    pos.xz *= globals.params.y;
    pos.xz -= 0.33 * globals.params.y;

    pos.y += globals.params.x;
    uv = in_tex_coord * globals.params.y;
    gl_Position = globals.m_proj * globals.m_view * vec4(pos, 1.0);
}
