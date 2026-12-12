#version 450
/* Vulkan port of shaders/quad.vert (not loaded by the engine in either the
 * original or this port -- kept translated for 1:1 parity).
 * Original "3f 3f" vertex format (position + color). */

layout(location = 0) in vec3 in_position;
layout(location = 1) in vec3 in_color;

layout(set = 0, binding = 0, std140) uniform Globals {
    mat4 m_proj;
    mat4 m_view;
    vec4 bg_color_center;
    vec4 params;
    vec4 fog;
} globals;

layout(push_constant) uniform Push {
    mat4 m_model;
    vec4 misc;
} push;

layout(location = 0) out vec3 color;

void main() {
    color = in_color;
    gl_Position = globals.m_proj * globals.m_view * push.m_model *
                  vec4(in_position, 1.0);
}
