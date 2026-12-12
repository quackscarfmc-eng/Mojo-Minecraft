#version 450
/* Vulkan port of shaders/clouds.vert. cloud_scale/u_time moved into
 * the Globals UBO (params.z / params.w).
 *
 * INFINITE-WORLD UPDATE: the cloud layer is one static mesh of local
 * cells (0..CLOUD_GRID); clouds.render() pushes push.m_model = the
 * world-space translation of the layer's center cell, so the SAME world
 * noise pattern (baked at build time from world coordinates) simply
 * covers whichever window of the infinite world the player walks to. */

layout(location = 0) in uvec3 in_position;

layout(set = 0, binding = 0, std140) uniform Globals {
    mat4 m_proj;
    mat4 m_view;
    vec4 bg_color_center;
    vec4 params;            /* water_line, water_area, cloud_scale, u_time */
    vec4 fog;
} globals;

layout(push_constant) uniform Push {
    mat4 m_model;           /* layer origin in world blocks (xz) */
    vec4 misc;              /* unused */
} push;

void main() {
    vec3 pos = vec3(in_position);
    pos.xz *= globals.params.z;   /* cells -> blocks */

    float time = 300 * sin(0.01 * globals.params.w);
    pos.xz += time;               /* slow world-space drift */

    pos = (push.m_model * vec4(pos, 1.0)).xyz;
    gl_Position = globals.m_proj * globals.m_view * vec4(pos, 1.0);
}
