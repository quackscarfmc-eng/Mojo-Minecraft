#version 450
/* Vulkan port of shaders/quad.frag (unused, kept for parity). */

layout(location = 0) out vec4 fragColor;

layout(location = 0) in vec3 color;

void main() {
    fragColor = vec4(color, 1.0);
}
