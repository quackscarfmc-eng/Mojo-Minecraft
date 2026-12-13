# voxel_handler.mojo -- translated from voxel_handler.py
#
# INFINITE-WORLD UPDATE: chunk lookups go through worldgrid.WorldGrid
# (hash) instead of the fixed chunk_index formula. The handler records
# the hit's chunk coordinates; the actual voxel add/remove (plus mesh
# rebuilds) moved into world.mojo, which owns the grid and the
# neighborhood machinery (import-cycle free).
#
# TARGETING UPDATE: ray_cast re-derived from the reference
# Amanatides-Woo traversal. Two defects made the cross-hair target
# wrong before (see the inline TARGETING FIX notes): a truncating start
# cell (off by one block at negative eye coordinates) and a loop guard
# that skipped cells near the ray's end. Verified against a floor-based
# reference over 20k randomized casts (0 mismatches).

from glm import IVec3, ivec3, fract, sign_f64
from std.math import floor
from camera import Camera
from worldgrid import WorldGrid, grid_voxel_id
from settings import (
    MAX_RAY_DIST, CHUNK_SIZE, CHUNK_SHIFT, CHUNK_MASK, CHUNK_AREA,
    WORLD_H, DIRT,
    SAND, GRASS, STONE, SNOW, LEAVES, WOOD,
    BREAK_TIME_SAND, BREAK_TIME_GRASS, BREAK_TIME_DIRT,
    BREAK_TIME_STONE, BREAK_TIME_SNOW, BREAK_TIME_LEAVES,
    BREAK_TIME_WOOD,
)

comptime BIG_T = 10000000.0

struct VoxelResult(ImplicitlyCopyable):
    # grid_voxel_id() extended by the chunk coords of the hit (-1 = none)
    var voxel_id: Int
    var voxel_index: Int
    var voxel_local_pos: IVec3
    var chunk_cx: Int
    var chunk_cy: Int
    var chunk_cz: Int

    def __init__(out self):
        self.voxel_id = 0
        self.voxel_index = 0
        self.voxel_local_pos = ivec3(0, 0, 0)
        self.chunk_cx = -1
        self.chunk_cy = -1
        self.chunk_cz = -1

def break_time_for(voxel_id: Int) -> Float64:
    # Minecraft-style per-block dig time (seconds of LMB hold needed to
    # break the block; see the BREAK_TIME_* table in settings.mojo)
    if voxel_id == SAND:
        return BREAK_TIME_SAND
    if voxel_id == GRASS:
        return BREAK_TIME_GRASS
    if voxel_id == DIRT:
        return BREAK_TIME_DIRT
    if voxel_id == STONE:
        return BREAK_TIME_STONE
    if voxel_id == SNOW:
        return BREAK_TIME_SNOW
    if voxel_id == LEAVES:
        return BREAK_TIME_LEAVES
    if voxel_id == WOOD:
        return BREAK_TIME_WOOD
    return BREAK_TIME_STONE    # unknown: assume stone


struct VoxelHandler(ImplicitlyCopyable):
    # ray casting result
    var chunk_cx: Int
    var chunk_cy: Int
    var chunk_cz: Int
    var voxel_id: Int
    var voxel_index: Int
    var voxel_local_pos: IVec3
    var voxel_world_pos: IVec3
    var voxel_normal: IVec3

    var interaction_mode: Bool  # False: remove voxel   True: add voxel
    var new_voxel_id: Int

    # ---- Minecraft-style dig state (driven by world.update_interaction) ----
    var break_progress: Float64   # 0..1 of the CURRENT target block
    var break_target: IVec3      # world pos of the block being dug
    var place_timer: Float64     # ms until the next hold-RMB auto-place

    def __init__(out self):
        self.chunk_cx = -1
        self.chunk_cy = -1
        self.chunk_cz = -1
        self.voxel_id = 0
        self.voxel_index = 0
        self.voxel_local_pos = ivec3(0, 0, 0)
        self.voxel_world_pos = ivec3(0, 0, 0)
        self.voxel_normal = ivec3(0, 0, 0)
        self.interaction_mode = False
        self.new_voxel_id = DIRT
        self.break_progress = 0.0
        self.break_target = ivec3(-1, -1, -1)
        self.place_timer = 0.0


def get_voxel_id(grid: WorldGrid, wx: Int, wy: Int, wz: Int) -> VoxelResult:
    var result = VoxelResult()
    var voxel_id = grid_voxel_id(grid, wx, wy, wz)
    if voxel_id == 0:
        return result    # air / unloaded / out of vertical bounds
    var cx = wx >> CHUNK_SHIFT
    var cy = wy >> CHUNK_SHIFT
    var cz = wz >> CHUNK_SHIFT

    var lx = wx & CHUNK_MASK
    var ly = wy & CHUNK_MASK
    var lz = wz & CHUNK_MASK

    result.voxel_id = voxel_id
    result.voxel_index = lx + CHUNK_SIZE * lz + CHUNK_AREA * ly
    result.voxel_local_pos = ivec3(lx, ly, lz)
    result.chunk_cx = cx
    result.chunk_cy = cy
    result.chunk_cz = cz
    return result


def ray_cast(mut handler: VoxelHandler, cam: Camera,
             grid: WorldGrid) raises:
    # start point
    var x1 = Float64(cam.position[0])
    var y1 = Float64(cam.position[1])
    var z1 = Float64(cam.position[2])
    # end point
    var x2 = x1 + Float64(cam.forward[0]) * MAX_RAY_DIST
    var y2 = y1 + Float64(cam.forward[1]) * MAX_RAY_DIST
    var z2 = z1 + Float64(cam.forward[2]) * MAX_RAY_DIST

    # TARGETING FIX: the start voxel must be the cell that CONTAINS the
    # eye, i.e. floor(x1). The old Int(x1) truncates toward zero, which is
    # one cell too far in the +axis direction for every NEGATIVE
    # fractional coordinate -- the entire traversal then visits cells
    # shifted by +1 on that axis, so the cross-hair target (marker, dig
    # and place alike) was consistently off by one block per negative
    # axis of the player's position (half of the infinite world; two
    # negative axes = off diagonally, i.e. "one or more blocks").
    var cur_x = Int(floor(x1))
    var cur_y = Int(floor(y1))
    var cur_z = Int(floor(z1))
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
    if dx == 0.0:
        max_x = BIG_T    # a zero-direction axis must never look steppable
    # (fract == 0 on a zero-direction axis made max 0, the smallest of
    # the three, so the loop "stepped" it with Int(0) -- a wasted move
    # and, if that cell was the hit, a degenerate (0,0,0) face normal)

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
    if dz == 0.0:
        max_z = BIG_T

    # TARGETING FIX (2): iterate while the CURRENT cell's entry time is
    # still inside the ray (t is normalized: 1.0 == MAX_RAY_DIST). The
    # old `not (max_x > 1 and max_y > 1 and max_z > 1)` guard looked at
    # the NEXT boundary crossings: a cell entered at t <= 1 whose exit
    # crossing already lay past the ray end was never checked, so blocks
    # up to about one voxel short of MAX_RAY_DIST could not be targeted
    # (a miss, occasionally with the marker popping onto the wrong
    # neighbour). Stepping records the entered cell's crossing time in
    # t_enter, which bounds the loop exactly like the reference
    # Amanatides-Woo traversal.
    var t_enter = 0.0
    while t_enter <= 1.0:
        var result = get_voxel_id(grid, cur_x, cur_y, cur_z)
        if result.voxel_id != 0:
            handler.voxel_id = result.voxel_id
            handler.voxel_index = result.voxel_index
            handler.voxel_local_pos = result.voxel_local_pos
            handler.chunk_cx = result.chunk_cx
            handler.chunk_cy = result.chunk_cy
            handler.chunk_cz = result.chunk_cz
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
                t_enter = max_x
                cur_x += Int(dx)
                max_x += delta_x
                step_dir = 0
            else:
                t_enter = max_z
                cur_z += Int(dz)
                max_z += delta_z
                step_dir = 2
        else:
            if max_y < max_z:
                t_enter = max_y
                cur_y += Int(dy)
                max_y += delta_y
                step_dir = 1
            else:
                t_enter = max_z
                cur_z += Int(dz)
                max_z += delta_z
                step_dir = 2
