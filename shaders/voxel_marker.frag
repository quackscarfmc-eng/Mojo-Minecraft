#version 450
/* voxel_marker.frag -- solid thin black outline (see voxel_marker.vert).
 * No texture, no tint: the line rasterizer delivers the 1-px black
 * selection box, dark enough to read against bright terrain and thin
 * enough to feel Minecraft-native. */

layout(location = 0) out vec4 fragColor;

void main() {
    fragColor = vec4(0.0, 0.0, 0.0, 1.0);
}
