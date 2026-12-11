# meshes/chunk_mesh_builder.mojo -- translated from
# meshes/chunk_mesh_builder.py (the numba-jitted meshing core).
#
# The vertex format is identical: one packed uint32 per vertex
# (x:6 y:6 z:6 voxel_id:8 face_id:3 ao_id:2 flip_id:1).
#
# is_void/get_ao/get_chunk_index are 1:1 ports; the local modulo uses
# Python semantics (always non-negative) to match the original indexing.

from settings import (
    CHUNK_SIZE, CHUNK_AREA, CHUNK_VOL, WORLD_W, WORLD_H, WORLD_D, WORLD_AREA,
)
from glm import pymod
from vk import vke_scratch_u32

# byte size of the worst-case chunk vertex buffer (like the original's
# np.empty(CHUNK_VOL * 18, dtype='uint32'))
comptime MAX_CHUNK_VERTEX_BYTES = CHUNK_VOL * 18 * 4


def get_ao(world_voxels: Pointer[UInt8, MutUntrackedOrigin],
          local_x: Int, local_y: Int, local_z: Int,
          wx: Int, wy: Int, wz: Int, plane: Int) -> Tuple[Int, Int, Int, Int]:
    # plane: 0 = 'Y', 1 = 'X', 2 = 'Z'
    var a: Int
    var b: Int
    var c: Int
    var d: Int
    var e: Int
    var f: Int
    var g: Int
    var h: Int
    var x = local_x
    var y = local_y
    var z = local_z

    if plane == 0:  # 'Y'
        a = is_void(world_voxels, x, y, z - 1, wx, wy, wz - 1)
        b = is_void(world_voxels, x - 1, y, z - 1, wx - 1, wy, wz - 1)
        c = is_void(world_voxels, x - 1, y, z, wx - 1, wy, wz)
        d = is_void(world_voxels, x - 1, y, z + 1, wx - 1, wy, wz + 1)
        e = is_void(world_voxels, x, y, z + 1, wx, wy, wz + 1)
        f = is_void(world_voxels, x + 1, y, z + 1, wx + 1, wy, wz + 1)
        g = is_void(world_voxels, x + 1, y, z, wx + 1, wy, wz)
        h = is_void(world_voxels, x + 1, y, z - 1, wx + 1, wy, wz - 1)
    elif plane == 1:  # 'X'
        a = is_void(world_voxels, x, y, z - 1, wx, wy, wz - 1)
        b = is_void(world_voxels, x, y - 1, z - 1, wx, wy - 1, wz - 1)
        c = is_void(world_voxels, x, y - 1, z, wx, wy - 1, wz)
        d = is_void(world_voxels, x, y - 1, z + 1, wx, wy - 1, wz + 1)
        e = is_void(world_voxels, x, y, z + 1, wx, wy, wz + 1)
        f = is_void(world_voxels, x, y + 1, z + 1, wx, wy + 1, wz + 1)
        g = is_void(world_voxels, x, y + 1, z, wx, wy + 1, wz)
        h = is_void(world_voxels, x, y + 1, z - 1, wx, wy + 1, wz - 1)
    else:  # Z plane
        a = is_void(world_voxels, x - 1, y, z, wx - 1, wy, wz)
        b = is_void(world_voxels, x - 1, y - 1, z, wx - 1, wy - 1, wz)
        c = is_void(world_voxels, x, y - 1, z, wx, wy - 1, wz)
        d = is_void(world_voxels, x + 1, y - 1, z, wx + 1, wy - 1, wz)
        e = is_void(world_voxels, x + 1, y, z, wx + 1, wy, wz)
        f = is_void(world_voxels, x + 1, y + 1, z, wx + 1, wy + 1, wz)
        g = is_void(world_voxels, x, y + 1, z, wx, wy + 1, wz)
        h = is_void(world_voxels, x - 1, y + 1, z, wx - 1, wy + 1, wz)

    var a0 = a + b + c
    var a1 = g + h + a
    var a2 = e + f + g
    var a3 = c + d + e
    return (a0, a1, a2, a3)


def pack_data(x: Int, y: Int, z: Int, voxel_id: Int, face_id: Int,
             ao_id: Int, flip_id: Int) -> UInt32:
    # x: 6bit  y: 6bit  z: 6bit  voxel_id: 8bit  face_id: 3bit  ao_id: 2bit
    # flip_id: 1bit
    var a = UInt32(x)
    var b = UInt32(y)
    var c = UInt32(z)
    var d = UInt32(voxel_id)
    var e = UInt32(face_id)
    var f = UInt32(ao_id)
    var g = UInt32(flip_id)

    var b_bit = UInt32(6)
    var c_bit = UInt32(6)
    var d_bit = UInt32(8)
    var e_bit = UInt32(3)
    var f_bit = UInt32(2)
    var g_bit = UInt32(1)
    var fg_bit = f_bit + g_bit
    var efg_bit = e_bit + fg_bit
    var defg_bit = d_bit + efg_bit
    var cdefg_bit = c_bit + defg_bit
    var bcdefg_bit = b_bit + cdefg_bit

    return (
        (a << bcdefg_bit)
        | (b << cdefg_bit)
        | (c << defg_bit)
        | (d << efg_bit)
        | (e << fg_bit)
        | (f << g_bit)
        | g
    )


def get_chunk_index(world_voxel_pos_x: Int, world_voxel_pos_y: Int,
                   world_voxel_pos_z: Int) -> Int:
    var cx = world_voxel_pos_x // CHUNK_SIZE
    var cy = world_voxel_pos_y // CHUNK_SIZE
    var cz = world_voxel_pos_z // CHUNK_SIZE
    if not ((0 <= cx and cx < WORLD_W) and (0 <= cy and cy < WORLD_H)
            and (0 <= cz and cz < WORLD_D)):
        return -1

    return cx + WORLD_W * cz + WORLD_AREA * cy


def is_void(world_voxels: Pointer[UInt8, MutUntrackedOrigin],
           local_x: Int, local_y: Int, local_z: Int,
           wx: Int, wy: Int, wz: Int) -> Int:
    var chunk_index = get_chunk_index(wx, wy, wz)
    if chunk_index == -1:
        return 0

    # Python-style modulo (can be negative here)
    var voxel_index = (
        pymod(local_x, CHUNK_SIZE)
        + pymod(local_z, CHUNK_SIZE) * CHUNK_SIZE
        + pymod(local_y, CHUNK_SIZE) * CHUNK_AREA
    )

    if Int(world_voxels[unsafe_offset=chunk_index * CHUNK_VOL + voxel_index]) != 0:
        return 0
    return 1


def add_data6(vertex_data: Pointer[UInt32, MutUntrackedOrigin], index: Int,
             v0: UInt32, v1: UInt32, v2: UInt32,
             v3: UInt32, v4: UInt32, v5: UInt32) -> Int:
    vertex_data[unsafe_offset=index] = v0
    vertex_data[unsafe_offset=index + 1] = v1
    vertex_data[unsafe_offset=index + 2] = v2
    vertex_data[unsafe_offset=index + 3] = v3
    vertex_data[unsafe_offset=index + 4] = v4
    vertex_data[unsafe_offset=index + 5] = v5
    return index + 6


def build_chunk_mesh(world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                    chunk_index: Int, chunk_pos_x: Int, chunk_pos_y: Int,
                    chunk_pos_z: Int) raises -> Int:
    var vertex_data = vke_scratch_u32(MAX_CHUNK_VERTEX_BYTES)
    var base = chunk_index * CHUNK_VOL
    var index = 0

    var cx = chunk_pos_x
    var cy = chunk_pos_y
    var cz = chunk_pos_z

    for x in range(CHUNK_SIZE):
        for y in range(CHUNK_SIZE):
            for z in range(CHUNK_SIZE):
                var voxel_id = Int(
                    world_voxels[unsafe_offset=base + x + CHUNK_SIZE * z + CHUNK_AREA * y]
                )

                if voxel_id == 0:
                    continue

                # voxel world position
                var wx = x + cx * CHUNK_SIZE
                var wy = y + cy * CHUNK_SIZE
                var wz = z + cz * CHUNK_SIZE

                # top face
                if is_void(world_voxels, x, y + 1, z, wx, wy + 1, wz) != 0:
                    var ao = get_ao(world_voxels, x, y + 1, z, wx, wy + 1, wz, 0)
                    var flip_id = 0
                    if ao[1] + ao[3] > ao[0] + ao[2]:
                        flip_id = 1

                    var v0 = pack_data(x, y + 1, z, voxel_id, 0, ao[0], flip_id)
                    var v1 = pack_data(x + 1, y + 1, z, voxel_id, 0, ao[1], flip_id)
                    var v2 = pack_data(x + 1, y + 1, z + 1, voxel_id, 0, ao[2], flip_id)
                    var v3 = pack_data(x, y + 1, z + 1, voxel_id, 0, ao[3], flip_id)

                    if flip_id:
                        index = add_data6(vertex_data, index, v1, v0, v3, v1, v3, v2)
                    else:
                        index = add_data6(vertex_data, index, v0, v3, v2, v0, v2, v1)

                # bottom face
                if is_void(world_voxels, x, y - 1, z, wx, wy - 1, wz) != 0:
                    var ao = get_ao(world_voxels, x, y - 1, z, wx, wy - 1, wz, 0)
                    var flip_id = 0
                    if ao[1] + ao[3] > ao[0] + ao[2]:
                        flip_id = 1

                    var v0 = pack_data(x, y, z, voxel_id, 1, ao[0], flip_id)
                    var v1 = pack_data(x + 1, y, z, voxel_id, 1, ao[1], flip_id)
                    var v2 = pack_data(x + 1, y, z + 1, voxel_id, 1, ao[2], flip_id)
                    var v3 = pack_data(x, y, z + 1, voxel_id, 1, ao[3], flip_id)

                    if flip_id:
                        index = add_data6(vertex_data, index, v1, v3, v0, v1, v2, v3)
                    else:
                        index = add_data6(vertex_data, index, v0, v2, v3, v0, v1, v2)

                # right face
                if is_void(world_voxels, x + 1, y, z, wx + 1, wy, wz) != 0:
                    var ao = get_ao(world_voxels, x + 1, y, z, wx + 1, wy, wz, 1)
                    var flip_id = 0
                    if ao[1] + ao[3] > ao[0] + ao[2]:
                        flip_id = 1

                    var v0 = pack_data(x + 1, y, z, voxel_id, 2, ao[0], flip_id)
                    var v1 = pack_data(x + 1, y + 1, z, voxel_id, 2, ao[1], flip_id)
                    var v2 = pack_data(x + 1, y + 1, z + 1, voxel_id, 2, ao[2], flip_id)
                    var v3 = pack_data(x + 1, y, z + 1, voxel_id, 2, ao[3], flip_id)

                    if flip_id:
                        index = add_data6(vertex_data, index, v3, v0, v1, v3, v1, v2)
                    else:
                        index = add_data6(vertex_data, index, v0, v1, v2, v0, v2, v3)

                # left face
                if is_void(world_voxels, x - 1, y, z, wx - 1, wy, wz) != 0:
                    var ao = get_ao(world_voxels, x - 1, y, z, wx - 1, wy, wz, 1)
                    var flip_id = 0
                    if ao[1] + ao[3] > ao[0] + ao[2]:
                        flip_id = 1

                    var v0 = pack_data(x, y, z, voxel_id, 3, ao[0], flip_id)
                    var v1 = pack_data(x, y + 1, z, voxel_id, 3, ao[1], flip_id)
                    var v2 = pack_data(x, y + 1, z + 1, voxel_id, 3, ao[2], flip_id)
                    var v3 = pack_data(x, y, z + 1, voxel_id, 3, ao[3], flip_id)

                    if flip_id:
                        index = add_data6(vertex_data, index, v3, v1, v0, v3, v2, v1)
                    else:
                        index = add_data6(vertex_data, index, v0, v2, v1, v0, v3, v2)

                # back face
                if is_void(world_voxels, x, y, z - 1, wx, wy, wz - 1) != 0:
                    var ao = get_ao(world_voxels, x, y, z - 1, wx, wy, wz - 1, 2)
                    var flip_id = 0
                    if ao[1] + ao[3] > ao[0] + ao[2]:
                        flip_id = 1

                    var v0 = pack_data(x, y, z, voxel_id, 4, ao[0], flip_id)
                    var v1 = pack_data(x, y + 1, z, voxel_id, 4, ao[1], flip_id)
                    var v2 = pack_data(x + 1, y + 1, z, voxel_id, 4, ao[2], flip_id)
                    var v3 = pack_data(x + 1, y, z, voxel_id, 4, ao[3], flip_id)

                    if flip_id:
                        index = add_data6(vertex_data, index, v3, v0, v1, v3, v1, v2)
                    else:
                        index = add_data6(vertex_data, index, v0, v1, v2, v0, v2, v3)

                # front face
                if is_void(world_voxels, x, y, z + 1, wx, wy, wz + 1) != 0:
                    var ao = get_ao(world_voxels, x, y, z + 1, wx, wy, wz + 1, 2)
                    var flip_id = 0
                    if ao[1] + ao[3] > ao[0] + ao[2]:
                        flip_id = 1

                    var v0 = pack_data(x, y, z + 1, voxel_id, 5, ao[0], flip_id)
                    var v1 = pack_data(x, y + 1, z + 1, voxel_id, 5, ao[1], flip_id)
                    var v2 = pack_data(x + 1, y + 1, z + 1, voxel_id, 5, ao[2], flip_id)
                    var v3 = pack_data(x + 1, y, z + 1, voxel_id, 5, ao[3], flip_id)

                    if flip_id:
                        index = add_data6(vertex_data, index, v3, v1, v0, v3, v2, v1)
                    else:
                        index = add_data6(vertex_data, index, v0, v2, v1, v0, v3, v2)

    return index
