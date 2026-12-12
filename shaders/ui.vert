#version 450
/* shaders/ui.vert -- settings-menu UI vertex stage.
 *
 * Vertices are PIXEL coordinates baked by src/ui.mojo (pos2) plus a uv
 * pair and a per-vertex RGBA color. push.misc carries (1/width, 1/height)
 * so the shader can map pixels -> Vulkan NDC (y flipped: pixel y grows
 * downward on screen). No matrices, no globals UBO involvement. */

layout(location = 0) in vec2 in_pos;
layout(location = 1) in vec2 in_uv;
layout(location = 2) in vec4 in_color;

layout(push_constant) uniform Push {
    mat4 m_model;   /* unused by the UI */
    vec4 misc;      /* x: 1/framebuffer width, y: 1/framebuffer height */
} push;

layout(location = 0) out vec2 v_uv;
layout(location = 1) out vec4 v_color;

void main() {
    /* Vulkan maps NDC y = +1 to the LAST framebuffer row (bottom) and
     * y = -1 to row 0 (top); pixel y grows downward on screen, so the
     * mapping is linear without a flip. */
    float ndc_x = in_pos.x * push.misc.x * 2.0 - 1.0;
    float ndc_y = in_pos.y * push.misc.y * 2.0 - 1.0;
    gl_Position = vec4(ndc_x, ndc_y, 0.0, 1.0);
    v_uv = in_uv;
    v_color = in_color;
}
