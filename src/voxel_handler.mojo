# voxel_handler.mojo -- translated from voxel_handler.py
#
# The DDA ray cast is a 1:1 port: Float64 math, glm.ivec3 positions
# kept as three Int scalars, glm.sign/fract from glm.mojo.
# `self.chunk` (object reference) becomes self.chunk_index into the
# world's chunk list (chunks[chunk_index]).

from glm import IVec3, ivec3, fract, sign_f64
from camera import Camera
from world_objects.chunk import Chunk
from meshes.chunk_mesh_builder import get_chunk_index
from settings import (
    MAX_RAY_DIST, CHUNK_SIZE, CHUNK_AREA, CHUNK_VOL,
    WORLD_W, WORLD_H, WORLD_D, WORLD_AREA, DIRT,
)
from std.collections import List
from vk import vke_env_flag

comptime BIG_T = 10000000.0

struct VoxelResult(ImplicitlyCopyable):
    # get_voxel_id() returned a tuple; -1 chunk_index means out of world
    var voxel_id: Int
    var voxel_index: Int
    var voxel_local_pos: IVec3
    var chunk_index: Int

    def __init__(out self):
        self.voxel_id = 0
        self.voxel_index = 0
        self.voxel_local_pos = ivec3(0, 0, 0)
        self.chunk_index = -1

struct VoxelHandler(ImplicitlyCopyable):
    # ray casting result
    var chunk_index: Int
    var voxel_id: Int
    var voxel_index: Int
    var voxel_local_pos: IVec3
    var voxel_world_pos: IVec3
    var voxel_normal: IVec3

    var interaction_mode: Bool  # False: remove voxel   True: add voxel
    var new_voxel_id: Int

    def __init__(out self):
        self.chunk_index = -1
        self.voxel_id = 0
        self.voxel_index = 0
        self.voxel_local_pos = ivec3(0, 0, 0)
        self.voxel_world_pos = ivec3(0, 0, 0)
        self.voxel_normal = ivec3(0, 0, 0)
        self.interaction_mode = False
        self.new_voxel_id = DIRT

def get_voxel_id(world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                wx: Int, wy: Int, wz: Int) -> VoxelResult:
    var result = VoxelResult()
    var cx = wx // CHUNK_SIZE
    var cy = wy // CHUNK_SIZE
    var cz = wz // CHUNK_SIZE

    if (0 <= cx and cx < WORLD_W) and (0 <= cy and cy < WORLD_H) and (
        0 <= cz and cz < WORLD_D
    ):
        var chunk_index = cx + WORLD_W * cz + WORLD_AREA * cy

        var lx = wx - cx * CHUNK_SIZE
        var ly = wy - cy * CHUNK_SIZE
        var lz = wz - cz * CHUNK_SIZE

        var voxel_index = lx + CHUNK_SIZE * lz + CHUNK_AREA * ly
        var voxel_id = Int(world_voxels[
            unsafe_offset=chunk_index * CHUNK_VOL + voxel_index
        ])

        result.voxel_id = voxel_id
        result.voxel_index = voxel_index
        result.voxel_local_pos = ivec3(lx, ly, lz)
        result.chunk_index = chunk_index
    return result


def add_voxel(mut handler: VoxelHandler,
              mut chunks: List[Chunk],
              world_voxels: Pointer[UInt8, MutUntrackedOrigin],
              heightmap: Pointer[Int32, MutUntrackedOrigin]) raises:
    if handler.voxel_id != 0:
        # check voxel id along normal
        var result = get_voxel_id(
            world_voxels,
            Int(handler.voxel_world_pos[0]) + Int(handler.voxel_normal[0]),
            Int(handler.voxel_world_pos[1]) + Int(handler.voxel_normal[1]),
            Int(handler.voxel_world_pos[2]) + Int(handler.voxel_normal[2]),
        )

        # is the new place empty?
        if result.voxel_id == 0 and result.chunk_index >= 0:
            var dbg = False
            try:
                dbg = vke_env_flag("VKE_DEBUG_VOXEL")
            except:
                dbg = False
            if dbg:
                print(
                    "[voxel] add: target=(", handler.voxel_world_pos[0], ",",
                    handler.voxel_world_pos[1], ",", handler.voxel_world_pos[2],
                    ") normal=(", handler.voxel_normal[0], ",",
                    handler.voxel_normal[1], ",", handler.voxel_normal[2],
                    ") place_at_chunk=", result.chunk_index,
                    " voxel_idx=", result.voxel_index,
                    " id=", handler.new_voxel_id,
                    " old_count=", chunks[result.chunk_index].mesh.surface.count,
                )
            world_voxels[
                unsafe_offset=result.chunk_index * CHUNK_VOL + result.voxel_index
            ] = UInt8(handler.new_voxel_id)
            chunks[result.chunk_index].build_mesh(world_voxels, heightmap, True)
            if dbg:
                print(
                    "[voxel] add after rebuild: new_count=",
                    chunks[result.chunk_index].mesh.surface.count,
                    " handle=", chunks[result.chunk_index].mesh.surface.handle,
                )

            # was it an empty chunk
            if chunks[result.chunk_index].is_empty:
                chunks[result.chunk_index].is_empty = False


def rebuild_adj_chunk(mut chunks: List[Chunk],
                      world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                      heightmap: Pointer[Int32, MutUntrackedOrigin],
                      adj_x: Int, adj_y: Int, adj_z: Int) raises:
    var index = get_chunk_index(adj_x, adj_y, adj_z)
    if index != -1:
        chunks[index].build_mesh(world_voxels, heightmap, True)


def rebuild_adjacent_chunks(mut handler: VoxelHandler,
                            mut chunks: List[Chunk],
                            world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                            heightmap: Pointer[Int32, MutUntrackedOrigin]) raises:
    var lx = Int(handler.voxel_local_pos[0])
    var ly = Int(handler.voxel_local_pos[1])
    var lz = Int(handler.voxel_local_pos[2])
    var wx = Int(handler.voxel_world_pos[0])
    var wy = Int(handler.voxel_world_pos[1])
    var wz = Int(handler.voxel_world_pos[2])

    if lx == 0:
        rebuild_adj_chunk(chunks, world_voxels, heightmap, wx - 1, wy, wz)
    elif lx == CHUNK_SIZE - 1:
        rebuild_adj_chunk(chunks, world_voxels, heightmap, wx + 1, wy, wz)

    if ly == 0:
        rebuild_adj_chunk(chunks, world_voxels, heightmap, wx, wy - 1, wz)
    elif ly == CHUNK_SIZE - 1:
        rebuild_adj_chunk(chunks, world_voxels, heightmap, wx, wy + 1, wz)

    if lz == 0:
        rebuild_adj_chunk(chunks, world_voxels, heightmap, wx, wy, wz - 1)
    elif lz == CHUNK_SIZE - 1:
        rebuild_adj_chunk(chunks, world_voxels, heightmap, wx, wy, wz + 1)


def remove_voxel(mut handler: VoxelHandler,
                 mut chunks: List[Chunk],
                 world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                 heightmap: Pointer[Int32, MutUntrackedOrigin]) raises:
    if handler.voxel_id != 0:
        var dbg = False
        try:
            dbg = vke_env_flag("VKE_DEBUG_VOXEL")
        except:
            dbg = False
        if dbg:
            print(
                "[voxel] remove: chunk_idx=", handler.chunk_index,
                " voxel_idx=", handler.voxel_index,
                " world_pos=(", handler.voxel_world_pos[0], ",",
                handler.voxel_world_pos[1], ",", handler.voxel_world_pos[2], ")",
                " id=", handler.voxel_id,
                " old_count=", chunks[handler.chunk_index].mesh.surface.count,
            )
        world_voxels[
            unsafe_offset=handler.chunk_index * CHUNK_VOL + handler.voxel_index
        ] = UInt8(0)

        chunks[handler.chunk_index].build_mesh(world_voxels, heightmap, True)
        if dbg:
            print(
                "[voxel] after rebuild: new_count=",
                chunks[handler.chunk_index].mesh.surface.count,
                " handle=", chunks[handler.chunk_index].mesh.surface.handle,
            )
        rebuild_adjacent_chunks(handler, chunks, world_voxels, heightmap)


def set_voxel(mut handler: VoxelHandler,
              mut chunks: List[Chunk],
              world_voxels: Pointer[UInt8, MutUntrackedOrigin],
              heightmap: Pointer[Int32, MutUntrackedOrigin]) raises:
    if handler.interaction_mode:
        add_voxel(handler, chunks, world_voxels, heightmap)
    else:
        remove_voxel(handler, chunks, world_voxels, heightmap)


def switch_mode(mut handler: VoxelHandler):
    handler.interaction_mode = not handler.interaction_mode


def ray_cast(mut handler: VoxelHandler, cam: Camera,
             world_voxels: Pointer[UInt8, MutUntrackedOrigin]) raises:
    # start point
    var x1 = Float64(cam.position[0])
    var y1 = Float64(cam.position[1])
    var z1 = Float64(cam.position[2])
    # end point
    var x2 = x1 + Float64(cam.forward[0]) * MAX_RAY_DIST
    var y2 = y1 + Float64(cam.forward[1]) * MAX_RAY_DIST
    var z2 = z1 + Float64(cam.forward[2]) * MAX_RAY_DIST

    var cur_x = Int(x1)  # glm.ivec3 truncation
    var cur_y = Int(y1)
    var cur_z = Int(z1)
    handler.voxel_id = 0
    handler.voxel_normal = ivec3(0, 0, 0)
    var step_dir = -1

    var dx = sign_f64(x2 - x1)
    var delta_x = BIG_T
    if dx != 0.0:
        delta_x = min(dx / (x2 - x1), BIG_T)
    var max_x = delta_x * fract(x1)  # dx > 0 case below
    if dx > 0.0:
        max_x = delta_x * (1.0 - fract(x1))

    var dy = sign_f64(y2 - y1)
    var delta_y = BIG_T
    if dy != 0.0:
        delta_y = min(dy / (y2 - y1), BIG_T)
    var max_y = delta_y * fract(y1)
    if dy > 0.0:
        max_y = delta_y * (1.0 - fract(y1))

    var dz = sign_f64(z2 - z1)
    var delta_z = BIG_T
    if dz != 0.0:
        delta_z = min(dz / (z2 - z1), BIG_T)
    var max_z = delta_z * fract(z1)
    if dz > 0.0:
        max_z = delta_z * (1.0 - fract(z1))

    while not ((max_x > 1.0) and (max_y > 1.0) and (max_z > 1.0)):
        var result = get_voxel_id(world_voxels, cur_x, cur_y, cur_z)
        if result.voxel_id != 0:
            handler.voxel_id = result.voxel_id
            handler.voxel_index = result.voxel_index
            handler.voxel_local_pos = result.voxel_local_pos
            handler.chunk_index = result.chunk_index
            handler.voxel_world_pos = ivec3(cur_x, cur_y, cur_z)

            if step_dir == 0:
                handler.voxel_normal = ivec3(Int(-dx), 0, 0)
            elif step_dir == 1:
                handler.voxel_normal = ivec3(0, Int(-dy), 0)
            else:
                handler.voxel_normal = ivec3(0, 0, Int(-dz))
            return

        if max_x < max_y:
            if max_x < max_z:
                cur_x += Int(dx)
                max_x += delta_x
                step_dir = 0
            else:
                cur_z += Int(dz)
                max_z += delta_z
                step_dir = 2
        else:
            if max_y < max_z:
                cur_y += Int(dy)
                max_y += delta_y
                step_dir = 1
            else:
                cur_z += Int(dz)
                max_z += delta_z
                step_dir = 2
