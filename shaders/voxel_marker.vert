#version 450
/* voxel_marker.vert -- Minecraft-style block selection outline.
 *
 * SELECTION-BOX REWORK: the outline is no longer a textured triangle
 * cube (frame.png with an additive red tint). It is now a 1-px BLACK
 * WIREFRAME cube drawn as LINE_LIST geometry (12 edges, 24 vertices --
 * see meshes/cube_mesh.mojo LineCubeMesh and the VKE_PIPE_LINES
 * pipeline flag). Geometry lines keep a constant screen width and cover
 * their pixels directly, so -- unlike texture-sampled borders that
 * thin out and drop out at grazing angles -- every visible edge of the
 * targeted block gets a crisp, unbroken outline.
 *
 * The cube is inflated ~0.2% (0.002 blocks, like Minecraft's
 * selection-box grow(0.002)) around the targeted block so the lines
 * never z-fight with the block's own faces; edges buried against solid
 * neighbor blocks are still depth-occluded, exactly like Minecraft.
 * mode_id/misc.x is no longer used for coloring (the outline is always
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
    vec3 p = (in_position - 0.5) * 1.004 + 0.5;   /* grow 0.002 blocks */
    gl_Position = globals.m_proj * globals.m_view * push.m_model *
                  vec4(p, 1.0);
}
