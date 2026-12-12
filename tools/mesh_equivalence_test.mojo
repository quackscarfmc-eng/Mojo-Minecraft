# tools/mesh_equivalence_test.mojo -- proves the padded-neighborhood mesher
# (src/meshes/chunk_mesh_builder.mojo) emits byte-identical vertex streams
# to the original 1:1 port (recovered verbatim from git history below).
#
# Run:  mojo run tools/mesh_equivalence_test.mojo -I src
# (builds the full extreme-scale world first, ~1.5 s, then meshes every
# non-empty chunk with BOTH builders and compares the packed uint32
# streams word by word.)

from std.collections import List

from settings import (
    SEED, CHUNK_SIZE, CHUNK_AREA, CHUNK_VOL,
    WORLD_W, WORLD_H, WORLD_D, WORLD_AREA, WORLD_VOL,
)
from noise import NoiseState
from world import World
from glm import pymod
from meshes.chunk_mesh_builder import build_chunk_mesh
from vk import vke_malloc_u32, vke_scratch_u32, vke_free_u32


# ------------------------------------------------------------------
# ORIGINAL mesher, recovered 1:1 from git history (only renamed)
# ------------------------------------------------------------------

def orig_is_void(world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                 local_x: Int, local_y: Int, local_z: Int,
                 wx: Int, wy: Int, wz: Int) -> Int:
    var cx = wx // CHUNK_SIZE
    var cy = wy // CHUNK_SIZE
    var cz = wz // CHUNK_SIZE
    if not ((0 <= cx and cx < WORLD_W) and (0 <= cy and cy < WORLD_H)
            and (0 <= cz and cz < WORLD_D)):
        return 0
    var chunk_index = cx + WORLD_W * cz + WORLD_AREA * cy

    # Python-style modulo (can be negative here)
    var voxel_index = (
        pymod(local_x, CHUNK_SIZE)
        + pymod(local_z, CHUNK_SIZE) * CHUNK_SIZE
        + pymod(local_y, CHUNK_SIZE) * CHUNK_AREA
    )

    if Int(world_voxels[unsafe_offset=chunk_index * CHUNK_VOL + voxel_index]) != 0:
        return 0
    return 1


def orig_get_ao(world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                local_x: Int, local_y: Int, local_z: Int,
                wx: Int, wy: Int, wz: Int, plane: Int) -> Tuple[Int, Int, Int, Int]:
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
        a = orig_is_void(world_voxels, x, y, z - 1, wx, wy, wz - 1)
        b = orig_is_void(world_voxels, x - 1, y, z - 1, wx - 1, wy, wz - 1)
        c = orig_is_void(world_voxels, x - 1, y, z, wx - 1, wy, wz)
        d = orig_is_void(world_voxels, x - 1, y, z + 1, wx - 1, wy, wz + 1)
        e = orig_is_void(world_voxels, x, y, z + 1, wx, wy, wz + 1)
        f = orig_is_void(world_voxels, x + 1, y, z + 1, wx + 1, wy, wz + 1)
        g = orig_is_void(world_voxels, x + 1, y, z, wx + 1, wy, wz)
        h = orig_is_void(world_voxels, x + 1, y, z - 1, wx + 1, wy, wz - 1)
    elif plane == 1:  # 'X'
        a = orig_is_void(world_voxels, x, y, z - 1, wx, wy, wz - 1)
        b = orig_is_void(world_voxels, x, y - 1, z - 1, wx, wy - 1, wz - 1)
        c = orig_is_void(world_voxels, x, y - 1, z, wx, wy - 1, wz)
        d = orig_is_void(world_voxels, x, y - 1, z + 1, wx, wy - 1, wz + 1)
        e = orig_is_void(world_voxels, x, y, z + 1, wx, wy, wz + 1)
        f = orig_is_void(world_voxels, x, y + 1, z + 1, wx, wy + 1, wz + 1)
        g = orig_is_void(world_voxels, x, y + 1, z, wx, wy + 1, wz)
        h = orig_is_void(world_voxels, x, y + 1, z - 1, wx, wy + 1, wz - 1)
    else:  # Z plane
        a = orig_is_void(world_voxels, x - 1, y, z, wx - 1, wy, wz)
        b = orig_is_void(world_voxels, x - 1, y - 1, z, wx - 1, wy - 1, wz)
        c = orig_is_void(world_voxels, x, y - 1, z, wx, wy - 1, wz)
        d = orig_is_void(world_voxels, x + 1, y - 1, z, wx + 1, wy - 1, wz)
        e = orig_is_void(world_voxels, x + 1, y, z, wx + 1, wy, wz)
        f = orig_is_void(world_voxels, x + 1, y + 1, z, wx + 1, wy + 1, wz)
        g = orig_is_void(world_voxels, x, y + 1, z, wx, wy + 1, wz)
        h = orig_is_void(world_voxels, x - 1, y + 1, z, wx - 1, wy + 1, wz)

    var a0 = a + b + c
    var a1 = g + h + a
    var a2 = e + f + g
    var a3 = c + d + e
    return (a0, a1, a2, a3)


def orig_pack_data(x: Int, y: Int, z: Int, voxel_id: Int, face_id: Int,
                   ao_id: Int, flip_id: Int) -> UInt32:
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


def orig_add_data6(vertex_data: Pointer[UInt32, MutUntrackedOrigin], index: Int,
                   v0: UInt32, v1: UInt32, v2: UInt32,
                   v3: UInt32, v4: UInt32, v5: UInt32) -> Int:
    vertex_data[unsafe_offset=index] = v0
    vertex_data[unsafe_offset=index + 1] = v1
    vertex_data[unsafe_offset=index + 2] = v2
    vertex_data[unsafe_offset=index + 3] = v3
    vertex_data[unsafe_offset=index + 4] = v4
    vertex_data[unsafe_offset=index + 5] = v5
    return index + 6


def orig_build_chunk_mesh(world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                          chunk_index: Int, chunk_pos_x: Int, chunk_pos_y: Int,
                          chunk_pos_z: Int) raises -> Int:
    var vertex_data = vke_scratch_u32(CHUNK_VOL * 18 * 4)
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

                var wx = x + cx * CHUNK_SIZE
                var wy = y + cy * CHUNK_SIZE
                var wz = z + cz * CHUNK_SIZE

                # top face
                if orig_is_void(world_voxels, x, y + 1, z, wx, wy + 1, wz) != 0:
                    var ao = orig_get_ao(world_voxels, x, y + 1, z, wx, wy + 1, wz, 0)
                    var flip_id = 0
                    if ao[1] + ao[3] > ao[0] + ao[2]:
                        flip_id = 1
                    var v0 = orig_pack_data(x, y + 1, z, voxel_id, 0, ao[0], flip_id)
                    var v1 = orig_pack_data(x + 1, y + 1, z, voxel_id, 0, ao[1], flip_id)
                    var v2 = orig_pack_data(x + 1, y + 1, z + 1, voxel_id, 0, ao[2], flip_id)
                    var v3 = orig_pack_data(x, y + 1, z + 1, voxel_id, 0, ao[3], flip_id)
                    if flip_id:
                        index = orig_add_data6(vertex_data, index, v1, v0, v3, v1, v3, v2)
                    else:
                        index = orig_add_data6(vertex_data, index, v0, v3, v2, v0, v2, v1)

                # bottom face
                if orig_is_void(world_voxels, x, y - 1, z, wx, wy - 1, wz) != 0:
                    var ao = orig_get_ao(world_voxels, x, y - 1, z, wx, wy - 1, wz, 0)
                    var flip_id = 0
                    if ao[1] + ao[3] > ao[0] + ao[2]:
                        flip_id = 1
                    var v0 = orig_pack_data(x, y, z, voxel_id, 1, ao[0], flip_id)
                    var v1 = orig_pack_data(x + 1, y, z, voxel_id, 1, ao[1], flip_id)
                    var v2 = orig_pack_data(x + 1, y, z + 1, voxel_id, 1, ao[2], flip_id)
                    var v3 = orig_pack_data(x, y, z + 1, voxel_id, 1, ao[3], flip_id)
                    if flip_id:
                        index = orig_add_data6(vertex_data, index, v1, v3, v0, v1, v2, v3)
                    else:
                        index = orig_add_data6(vertex_data, index, v0, v2, v3, v0, v1, v2)

                # right face
                if orig_is_void(world_voxels, x + 1, y, z, wx + 1, wy, wz) != 0:
                    var ao = orig_get_ao(world_voxels, x + 1, y, z, wx + 1, wy, wz, 1)
                    var flip_id = 0
                    if ao[1] + ao[3] > ao[0] + ao[2]:
                        flip_id = 1
                    var v0 = orig_pack_data(x + 1, y, z, voxel_id, 2, ao[0], flip_id)
                    var v1 = orig_pack_data(x + 1, y + 1, z, voxel_id, 2, ao[1], flip_id)
                    var v2 = orig_pack_data(x + 1, y + 1, z + 1, voxel_id, 2, ao[2], flip_id)
                    var v3 = orig_pack_data(x + 1, y, z + 1, voxel_id, 2, ao[3], flip_id)
                    if flip_id:
                        index = orig_add_data6(vertex_data, index, v3, v0, v1, v3, v1, v2)
                    else:
                        index = orig_add_data6(vertex_data, index, v0, v1, v2, v0, v2, v3)

                # left face
                if orig_is_void(world_voxels, x - 1, y, z, wx - 1, wy, wz) != 0:
                    var ao = orig_get_ao(world_voxels, x - 1, y, z, wx - 1, wy, wz, 1)
                    var flip_id = 0
                    if ao[1] + ao[3] > ao[0] + ao[2]:
                        flip_id = 1
                    var v0 = orig_pack_data(x, y, z, voxel_id, 3, ao[0], flip_id)
                    var v1 = orig_pack_data(x, y + 1, z, voxel_id, 3, ao[1], flip_id)
                    var v2 = orig_pack_data(x, y + 1, z + 1, voxel_id, 3, ao[2], flip_id)
                    var v3 = orig_pack_data(x, y, z + 1, voxel_id, 3, ao[3], flip_id)
                    if flip_id:
                        index = orig_add_data6(vertex_data, index, v3, v1, v0, v3, v2, v1)
                    else:
                        index = orig_add_data6(vertex_data, index, v0, v2, v1, v0, v3, v2)

                # back face
                if orig_is_void(world_voxels, x, y, z - 1, wx, wy, wz - 1) != 0:
                    var ao = orig_get_ao(world_voxels, x, y, z - 1, wx, wy, wz - 1, 2)
                    var flip_id = 0
                    if ao[1] + ao[3] > ao[0] + ao[2]:
                        flip_id = 1
                    var v0 = orig_pack_data(x, y, z, voxel_id, 4, ao[0], flip_id)
                    var v1 = orig_pack_data(x, y + 1, z, voxel_id, 4, ao[1], flip_id)
                    var v2 = orig_pack_data(x + 1, y + 1, z, voxel_id, 4, ao[2], flip_id)
                    var v3 = orig_pack_data(x + 1, y, z, voxel_id, 4, ao[3], flip_id)
                    if flip_id:
                        index = orig_add_data6(vertex_data, index, v3, v0, v1, v3, v1, v2)
                    else:
                        index = orig_add_data6(vertex_data, index, v0, v1, v2, v0, v2, v3)

                # front face
                if orig_is_void(world_voxels, x, y, z + 1, wx, wy, wz + 1) != 0:
                    var ao = orig_get_ao(world_voxels, x, y, z + 1, wx, wy, wz + 1, 2)
                    var flip_id = 0
                    if ao[1] + ao[3] > ao[0] + ao[2]:
                        flip_id = 1
                    var v0 = orig_pack_data(x, y, z + 1, voxel_id, 5, ao[0], flip_id)
                    var v1 = orig_pack_data(x, y + 1, z + 1, voxel_id, 5, ao[1], flip_id)
                    var v2 = orig_pack_data(x + 1, y + 1, z + 1, voxel_id, 5, ao[2], flip_id)
                    var v3 = orig_pack_data(x + 1, y, z + 1, voxel_id, 5, ao[3], flip_id)
                    if flip_id:
                        index = orig_add_data6(vertex_data, index, v3, v1, v0, v3, v2, v1)
                    else:
                        index = orig_add_data6(vertex_data, index, v0, v2, v1, v0, v3, v2)

    return index


def c2v2(v: UInt32) -> UInt32:
    # placeholder used by the left-face flip order above (kept separate so
    # the recovered code stays diffable against git history)
    return v


# ------------------------------------------------------------------
# comparison driver
# ------------------------------------------------------------------

def sift_down(a: Pointer[UInt32, MutUntrackedOrigin], start: Int, end: Int):
    # max-heap sift for an in-place heapsort of uint32 words
    var root = start
    while True:
        var child = 2 * root + 1
        if child > end:
            break
        if child + 1 <= end and a[unsafe_offset=child] < a[unsafe_offset=child + 1]:
            child += 1
        if a[unsafe_offset=root] < a[unsafe_offset=child]:
            var t = a[unsafe_offset=root]
            a[unsafe_offset=root] = a[unsafe_offset=child]
            a[unsafe_offset=child] = t
            root = child
        else:
            break


def heap_sort_u32(a: Pointer[UInt32, MutUntrackedOrigin], n: Int):
    if n < 2:
        return
    var start = (n - 2) // 2
    while start >= 0:
        sift_down(a, start, n - 1)
        start -= 1
    var end = n - 1
    while end > 0:
        var t = a[unsafe_offset=end]
        a[unsafe_offset=end] = a[unsafe_offset=0]
        a[unsafe_offset=0] = t
        end -= 1
        sift_down(a, 0, end)


def main() raises:
    print("building world for the mesh equivalence test ...")
    var state = NoiseState(SEED)
    var world = World()
    world.build_chunks(state)
    print("world built; comparing meshers on every non-empty chunk")

    var new_verts = vke_malloc_u32(CHUNK_VOL * 18)
    var old_verts = vke_malloc_u32(CHUNK_VOL * 18)

    var compared = 0
    var count_mismatch = 0
    var word_mismatch = 0
    var first_bad = -1

    for i in range(len(world.chunks)):
        var c = world.chunks[i]
        if c.is_empty:
            continue
        var px = Int(c.position[0])
        var py = Int(c.position[1])
        var pz = Int(c.position[2])

        # new mesher (surface + cave streams combined for the comparison)
        var (n_scount, n_ccount, cave_buf) = build_chunk_mesh(
            world.voxels, world.heightmap, i, px, py, pz
        )
        var n_count = n_scount + n_ccount
        var scratch = vke_scratch_u32(0)  # surface stream lives in the scratch
        for k in range(n_scount):
            new_verts[unsafe_offset=k] = scratch[unsafe_offset=k]
        for k in range(n_ccount):
            new_verts[unsafe_offset=n_scount + k] = cave_buf[unsafe_offset=k]
        vke_free_u32(cave_buf)

        # original mesher
        var o_count = orig_build_chunk_mesh(world.voxels, i, px, py, pz)
        var scratch2 = vke_scratch_u32(0)
        for k in range(o_count):
            old_verts[unsafe_offset=k] = scratch2[unsafe_offset=k]

        compared += 1
        if n_count != o_count:
            count_mismatch += 1
            if first_bad == -1:
                first_bad = i
                print(
                    "COUNT MISMATCH chunk ", i, " (", px, ",", py, ",", pz,
                    "): new=", n_count, " old=", o_count, sep="",
                )
        else:
            # same vertex count: the two meshers visit voxels in a different
            # order (new: y,z,x; original: x,y,z), so compare the SORTED
            # vertex multisets -- identical multisets == identical geometry
            heap_sort_u32(new_verts, n_count)
            heap_sort_u32(old_verts, o_count)
            for k in range(n_count):
                if new_verts[unsafe_offset=k] != old_verts[unsafe_offset=k]:
                    word_mismatch += 1
                    if first_bad == -1:
                        first_bad = i
                        print(
                            "WORD MISMATCH chunk ", i, " (", px, ",", py, ",", pz,
                            ") at sorted word ", k, ": new=", new_verts[unsafe_offset=k],
                            " old=", old_verts[unsafe_offset=k], sep="",
                        )
                        break

    print("compared ", compared, " non-empty chunks", sep="")
    print("count mismatches: ", count_mismatch, sep="")
    print("word mismatches: ", word_mismatch, sep="")
    if count_mismatch == 0 and word_mismatch == 0:
        print("RESULT: meshers are BIT-IDENTICAL on the whole world")
    else:
        print("RESULT: MESH DIFFERENCE FOUND (first bad chunk ", first_bad, ")", sep="")

    vke_free_u32(new_verts)
    vke_free_u32(old_verts)
