#version 450
/* Vulkan port of shaders/voxel_marker.vert.
 * mode_id comes in via the Push block (misc.x); m_model via Push too. */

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
    vec4 misc;              /* x: mode_id */
} push;

const vec3 marker_colors[2] = vec3[2](vec3(1, 0, 0), vec3(0, 0, 1));

layout(location = 0) out vec3 marker_color;
layout(location = 1) out vec2 uv;

void main() {
    uv = in_tex_coord_0;
    int mode_id = int(push.misc.x);
    marker_color = marker_colors[mode_id];
    gl_Position = globals.m_proj * globals.m_view * push.m_model *
                  vec4((in_position - 0.5) * 1.01 + 0.5, 1.0);
}
