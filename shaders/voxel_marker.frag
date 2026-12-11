#version 450
/* Vulkan port of shaders/voxel_marker.frag. frame.png at binding 2. */

layout(location = 0) out vec4 fragColor;

layout(set = 0, binding = 2) uniform sampler2D u_texture_0;

layout(location = 0) in vec3 marker_color;
layout(location = 1) in vec2 uv;

void main() {
    fragColor = texture(u_texture_0, uv);
    fragColor.rgb += marker_color;
}
