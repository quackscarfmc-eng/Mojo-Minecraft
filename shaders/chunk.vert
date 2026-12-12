#version 450
/* Vulkan port of shaders/chunk.vert (was #version 330 core).
 * Translation notes:
 *   - gl_VertexID            -> gl_VertexIndex
 *   - uniforms m_proj/m_view -> shared Globals UBO (set=0 binding=0)
 *   - uniform  m_model       -> push constant (set in Push block)
 *   - the projection matrix is built Vulkan-native (Y-down, depth 0..1),
 *     so no extra y/z fixups are applied to gl_Position. */

layout(location = 0) in uint packed_data;

layout(set = 0, binding = 0, std140) uniform Globals {
    mat4 m_proj;
    mat4 m_view;
    vec4 bg_color_center;   /* rgb (w unused) */
    vec4 params;            /* water_line, water_area, cloud_scale, u_time */
    vec4 fog;
} globals;

layout(push_constant) uniform Push {
    mat4 m_model;
    vec4 misc;              /* x: mode_id, y: per-draw fade alpha */
} push;

layout(location = 0) flat out int voxel_id;
layout(location = 1) flat out int face_id;
layout(location = 2) out vec2 uv;
layout(location = 3) out float shading;
layout(location = 4) out vec3 frag_world_pos;
layout(location = 5) out vec3 v_view_pos;
layout(location = 6) out float v_alpha;

int x, y, z;
int ao_id;
int flip_id;

const float ao_values[4] = float[4](0.1, 0.25, 0.5, 1.0);

const float face_shading[6] = float[6](
    1.0, 0.5,  // top bottom
    0.5, 0.8,  // right left
    0.5, 0.8   // front back
);

const vec2 uv_coords[4] = vec2[4](
    vec2(0, 0), vec2(0, 1),
    vec2(1, 0), vec2(1, 1)
);

const int uv_indices[24] = int[24](
    1, 0, 2, 1, 2, 3,  // tex coords indices for vertices of an even face
    3, 0, 2, 3, 1, 0,  // odd face
    3, 1, 0, 3, 0, 2,  // even flipped face
    1, 2, 3, 1, 0, 2   // odd flipped face
);

vec3 hash31(float p) {
    vec3 p3 = fract(vec3(p * 21.2) * vec3(0.1031, 0.1030, 0.0973));
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.xxy + p3.yzz) * p3.zyx) + 0.05;
}

void unpack(uint packed_data) {
    // a, b, c, d, e, f, g = x, y, z, voxel_id, face_id, ao_id, flip_id
    uint b_bit = 6u, c_bit = 6u, d_bit = 8u, e_bit = 3u, f_bit = 2u, g_bit = 1u;
    uint b_mask = 63u, c_mask = 63u, d_mask = 255u, e_mask = 7u, f_mask = 3u, g_mask = 1u;
    //
    uint fg_bit = f_bit + g_bit;
    uint efg_bit = e_bit + fg_bit;
    uint defg_bit = d_bit + efg_bit;
    uint cdefg_bit = c_bit + defg_bit;
    uint bcdefg_bit = b_bit + cdefg_bit;
    // unpacking vertex data
    x = int(packed_data >> bcdefg_bit);
    y = int((packed_data >> cdefg_bit) & b_mask);
    z = int((packed_data >> defg_bit) & c_mask);
    //
    voxel_id = int((packed_data >> efg_bit) & d_mask);
    face_id = int((packed_data >> fg_bit) & e_mask);
    ao_id = int((packed_data >> g_bit) & f_mask);
    flip_id = int(packed_data & g_mask);
}

void main() {
    unpack(packed_data);

    vec3 in_position = vec3(x, y, z);
    int uv_index = gl_VertexIndex % 6 + ((face_id & 1) + flip_id * 2) * 6;

    uv = uv_coords[uv_indices[uv_index]];

    shading = face_shading[face_id] * ao_values[ao_id];

    frag_world_pos = (push.m_model * vec4(in_position, 1.0)).xyz;

    /* view-space position is passed to the fragment stage so the fog can
     * use the true RADIAL distance: gl_FragCoord.z/w (view depth) would
     * under-fog off-axis pixels near the frame edges, letting newly
     * meshed chunks pop through the ramp there. */
    vec4 view_pos = globals.m_view * vec4(frag_world_pos, 1.0);
    v_view_pos = view_pos.xyz;

    /* per-draw fade alpha ("half rendering"): chunks past the render-
     * distance cutoff are drawn translucent (alpha slides 1 -> 0
     * across the fade band past the cutoff) so terrain materialises and
     * dissolves gradually behind the fog instead of popping in and out
     * of existence at the mesh/draw boundary. Opaque chunks push 1.0. */
    v_alpha = push.misc.y;
    gl_Position = globals.m_proj * view_pos;
}
