# terrain_gen.mojo -- translated from terrain_gen.py
#
# Differences vs the Python original (documented in README):
#   * numba's @njit wrappers are unnecessary (Mojo is compiled)
#   * `from random import random` becomes a deterministic xorshift64*
#     RNG in NoiseState (the original used numba's RNG, which is itself
#     non-reproducible run-to-run)
#   * voxels arrays are passed as (world_voxels pointer, chunk_index)
#     pairs instead of numpy views

from std.math import sqrt, pow

from noise import NoiseState, noise2, noise3, rand01
from settings import (
    CENTER_XZ, CENTER_Y, CHUNK_SIZE, CHUNK_AREA,
    SNOW, GRASS, DIRT, STONE, SAND, LEAVES, WOOD,
    SNOW_LVL, STONE_LVL, DIRT_LVL, GRASS_LVL,
    TREE_PROBABILITY, TREE_HEIGHT, TREE_H_HEIGHT, TREE_H_WIDTH,
)

def get_height(state: NoiseState, x: Int, z: Int) -> Float64:
    # island mask
    var dx = Float64(x - CENTER_XZ)
    var dz = Float64(z - CENTER_XZ)
    var island = 1.0 / (pow(0.0025 * sqrt(dx * dx + dz * dz), 20.0) + 0.0001)
    island = min(island, 1.0)

    # amplitude
    var a1 = Float64(CENTER_Y)
    var a2 = a1 * 0.5
    var a4 = a1 * 0.25
    var a8 = a1 * 0.125

    # frequency
    var f1 = 0.005
    var f2 = f1 * 2
    var f4 = f1 * 4
    var f8 = f1 * 8

    if noise2(state, 0.1 * Float64(x), 0.1 * Float64(z)) < 0.0:
        a1 /= 1.07

    var height = 0.0
    height += noise2(state, Float64(x) * f1, Float64(z) * f1) * a1 + a1
    height += noise2(state, Float64(x) * f2, Float64(z) * f2) * a2 - a2
    height += noise2(state, Float64(x) * f4, Float64(z) * f4) * a4 + a4
    height += noise2(state, Float64(x) * f8, Float64(z) * f8) * a8 - a8

    height = max(height, noise2(state, Float64(x) * f8, Float64(z) * f8) + 2.0)
    height *= island

    return height


def get_height_int(state: NoiseState, x: Int, z: Int) -> Int:
    # Python's int() truncates toward zero
    return Int(get_height(state, x, z))


def get_index(x: Int, y: Int, z: Int) -> Int:
    return x + CHUNK_SIZE * z + CHUNK_AREA * y


def set_voxel_id(mut state: NoiseState,
                world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                chunk_index: Int,
                x: Int, y: Int, z: Int,
                wx: Int, wy: Int, wz: Int,
                world_height: Int):
    var voxel_id: Int
    var base = chunk_index * CHUNK_AREA * CHUNK_SIZE

    if wy < world_height - 1:
        # create caves
        var n3 = noise3(state, Float64(wx) * 0.09, Float64(wy) * 0.09,
                        Float64(wz) * 0.09)
        var n2 = noise2(state, Float64(wx) * 0.1, Float64(wz) * 0.1)
        if n3 > 0.0 and (
            (n2 * 3.0 + 3.0 < Float64(wy))
            and (Float64(wy) < Float64(world_height - 10))
        ):
            voxel_id = 0
        else:
            voxel_id = STONE
    else:
        var rng = Int(7.0 * rand01(state))
        var ry = wy - rng
        if SNOW_LVL <= ry and ry < world_height:
            voxel_id = SNOW
        elif STONE_LVL <= ry and ry < SNOW_LVL:
            voxel_id = STONE
        elif DIRT_LVL <= ry and ry < STONE_LVL:
            voxel_id = DIRT
        elif GRASS_LVL <= ry and ry < DIRT_LVL:
            voxel_id = GRASS
        else:
            voxel_id = SAND

    # setting ID
    world_voxels[unsafe_offset=base + get_index(x, y, z)] = UInt8(voxel_id)

    # place tree
    if wy < DIRT_LVL:
        place_tree(state, world_voxels, chunk_index, x, y, z, voxel_id)


def place_tree(mut state: NoiseState,
              world_voxels: Pointer[UInt8, MutUntrackedOrigin],
              chunk_index: Int,
              x: Int, y: Int, z: Int,
              voxel_id: Int):
    var base = chunk_index * CHUNK_AREA * CHUNK_SIZE

    var rnd = rand01(state)
    if voxel_id != GRASS or rnd > TREE_PROBABILITY:
        return
    if y + TREE_HEIGHT >= CHUNK_SIZE:
        return
    if x - TREE_H_WIDTH < 0 or x + TREE_H_WIDTH >= CHUNK_SIZE:
        return
    if z - TREE_H_WIDTH < 0 or z + TREE_H_WIDTH >= CHUNK_SIZE:
        return

    # dirt under the tree
    world_voxels[unsafe_offset=base + get_index(x, y, z)] = UInt8(DIRT)

    # leaves
    var m = 0
    var n = 0
    for iy in range(TREE_H_HEIGHT, TREE_HEIGHT - 1):
        var k = iy % 2
        var rng = Int(rand01(state) * 2.0)
        for ix in range(-TREE_H_WIDTH + m, TREE_H_WIDTH - m * rng):
            for iz in range(-TREE_H_WIDTH + m * rng, TREE_H_WIDTH - m):
                # Python: if (ix + iz) % 4  (always-positive modulo)
                var mm = (ix + iz) % 4
                if mm < 0:
                    mm += 4
                if mm != 0:
                    world_voxels[
                        unsafe_offset=base
                        + get_index(x + ix + k, y + iy, z + iz + k)
                    ] = UInt8(LEAVES)
        if n > 0:
            m += 1
        elif n > 1:
            m += 3
        else:
            m += 0
        n += 1

    # tree trunk
    for iy in range(1, TREE_HEIGHT - 2):
        world_voxels[unsafe_offset=base + get_index(x, y + iy, z)] = UInt8(WOOD)

    # top
    world_voxels[
        unsafe_offset=base + get_index(x, y + TREE_HEIGHT - 2, z)
    ] = UInt8(LEAVES)
