#version 450
/* Vulkan port of shaders/clouds.frag. bg_color moved into the Globals UBO. */

layout(location = 0) out vec4 fragColor;

const vec3 cloud_color = vec3(1);

layout(set = 0, binding = 0, std140) uniform Globals {
    mat4 m_proj;
    mat4 m_view;
    vec4 bg_color_center;   /* rgb (w unused) */
    vec4 params;
    vec4 fog;
} globals;

void main() {
    float fog_dist = gl_FragCoord.z / gl_FragCoord.w;
    vec3 col = mix(cloud_color, globals.bg_color_center.rgb,
                   1.0 - exp(-0.000001 * fog_dist * fog_dist));

    fragColor = vec4(col, 0.8);
}
