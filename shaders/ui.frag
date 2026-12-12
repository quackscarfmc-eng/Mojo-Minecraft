#version 450
/* shaders/ui.frag -- settings-menu UI fragment stage.
 *
 * Rects carry the sentinel uv (-1,-1): output the vertex color directly
 * (solid / semi-transparent fills, alpha blended over the game frame).
 * Glyph quads sample the monospace font atlas (binding 4); the atlas is
 * white-on-transparent, so the fragment color is tint(color, glyph.a). */

layout(location = 0) out vec4 fragColor;

layout(set = 0, binding = 4) uniform sampler2D u_font;

layout(location = 0) in vec2 v_uv;
layout(location = 1) in vec4 v_color;

void main() {
    if (v_uv.x < 0.0) {
        /* solid rect sentinel: pure vertex color */
        fragColor = v_color;
        return;
    }
    vec4 t = texture(u_font, v_uv);
    fragColor = vec4(v_color.rgb, v_color.a * t.a);
}
