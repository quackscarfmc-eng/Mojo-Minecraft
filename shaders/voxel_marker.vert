#version 450
/* voxel_marker.vert -- Minecraft-style block selection outline.
 *
 * SELECTION-BOX REWORK (v7): the outline is a BOLD frame of 12 thin
 * square-section BARS (SelectionFrameMesh, 432 vertices of plain
 * triangles), one bar centered on each cube edge. The bar geometry
 * STRADDLES the block surface by construction (half the cross-section
 * inside the block, half outside), so it is drawn ON the block's own
 * texture -- there is no shader-side inflation and no z-fighting:
 * bar faces sit 0.023..0.027 blocks off the block faces and against
 * the edges, never coplanar with them. The v6 wireframe grew the cube
 * by 0.4% (1.004) which left the outline visibly floating a few
 * pixels above the texture; that scale factor is gone.
 *
 * Edges buried against solid neighbor blocks stay depth-occluded
 * (the neighbor's face covers the bar's outer half), exactly like
 * Minecraft. mode_id/misc.x stays unused (the outline is always
 * black); the dig-crack overlay is a separate pipeline (crack.vert).
 */

layout(location = 0) in vec2 in_tex_coord_0;   /* unused (format parity) */
layout(location = 1) in vec3 in_position;

layout(set = 0, binding = 0, std140) uniform Globals {
    mat4 m_proj;
    mat4 m_view;
    vec4 bg_color_center;
    vec4 params;
    vec4 fog;
} globals;

layout(push_constant) uniform Push {
    mat4 m_model;
    vec4 misc;              /* unused by the outline draw */
} push;

void main() {
    gl_Position = globals.m_proj * globals.m_view * push.m_model *
                  vec4(in_position, 1.0);
}
