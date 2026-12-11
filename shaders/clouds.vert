#version 450
/* Vulkan port of shaders/clouds.vert. center/cloud_scale/u_time moved into
 * the Globals UBO (bg_color_center.w / params.z / params.w).
 * Original input "3u2" (3 x uint16) is provided as 3 x uint32 by the
 * Vulkan backend (see VKE_VFMT_U32_3). */

layout(location = 0) in uvec3 in_position;

layout(set = 0, binding = 0, std140) uniform Globals {
    mat4 m_proj;
    mat4 m_view;
    vec4 bg_color_center;   /* rgb + world center in w */
    vec4 params;            /* water_line, water_area, cloud_scale, u_time */
} globals;

void main() {
    vec3 pos = vec3(in_position);
    float center = globals.bg_color_center.w;
    pos.xz -= center;
    pos.xz *= globals.params.z;
    pos.xz += center;

    float time = 300 * sin(0.01 * globals.params.w);
    pos.xz += time;
    gl_Position = globals.m_proj * globals.m_view * vec4(pos, 1.0);
//    gl_Position = m_view_proj * vec4(pos, 1.0);
}
