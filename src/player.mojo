# player.mojo -- translated from player.py
#
# The original Python game moved the camera freely: the player flew
# through the world and passed through blocks (no physics at all). This
# port adds Minecraft-style player collision on top of the same camera:
#   * gravity + jump, swept AABB-vs-voxel resolution per axis
#     (PLAYER_HW x PLAYER_HEIGHT box around the feet position)
#   * walking speed is time-based (WALK_SPEED blocks/second), unlike the
#     original's frame-based fly speed
#   * press F to toggle the original free-fly camera (WASD + Q/E)
# The camera rides EYE_HEIGHT above the feet, so looking/aiming (the
# voxel ray cast starts at cam.position) behaves like Minecraft.
#
# INFINITE-WORLD UPDATE: collision queries resolve voxels through the
# streamed WorldGrid (unloaded columns read as air; the streaming radius
# is far beyond reach of any movement speed). The spawn search uses the
# noise height function first (terrain_gen.find_spawn), then refines the
# exact standing spot on the generated terrain. Below y = 0 the physics
# see an invisible bedrock floor, so a dug-through column cannot drop
# the player into an endless void.
#
# Mojo has no class inheritance, so `class Player(Camera)` becomes
# composition: Player owns a Camera and forwards movement calls.

from std.math import cos, sin, sqrt, floor

from camera import Camera
from glm import Vec3, vec3
from settings import (
    PLAYER_SPEED, MOUSE_SENSITIVITY,
    WALK_SPEED, GRAVITY, JUMP_SPEED, MAX_FALL_SPEED,
    PLAYER_HW, PLAYER_HEIGHT, EYE_HEIGHT,
    CHUNK_SIZE, WORLD_H, CHUNK_SHIFT, WORLD_BY, SPAWN_DRY_SURFACE,
    SDL_SCANCODE_W, SDL_SCANCODE_S, SDL_SCANCODE_A, SDL_SCANCODE_D,
    SDL_SCANCODE_Q, SDL_SCANCODE_E, SDL_SCANCODE_F, SDL_SCANCODE_SPACE,
)
from worldgrid import WorldGrid, grid_is_solid, grid_voxel_id
from settings import GRASS, SAND, DIRT, STONE, SNOW
from vk import vke_key_down, vke_mouse_rel, vke_trace_enabled

# shrink the AABB by this much so exact integer boundaries (standing
# exactly on a block top / flush against a wall) do not count as overlap.
# NOTE: the player position is stored in a Float32 vec3 (glm parity), and
# Float32 rounds ~6e-5 at world coordinates (up to 960) -- a 1e-7 skin
# is ERASED by that rounding, letting clamped positions slip a few
# hundred-thousandths INTO a wall and break the collision-free invariant
# (from inside a block the wall clamps then teleport the player through
# walls). 1e-4 survives the Float32 rounding with margin to spare.
comptime PHYS_SKIN: Float64 = 1e-4

# physics timestep cap: the first frame after the world build reports a
# multi-second delta (clock.tick() covers the build time); without the
# cap the first fall would tunnel straight through the terrain
comptime MAX_PHYS_DT: Float64 = 0.05


def box_collides(grid: WorldGrid,
                 px: Float64, py: Float64, pz: Float64) -> Bool:
    # does the player AABB (centered on px/pz, feet at py) overlap a solid
    # voxel? The box spans [px-HW, px+HW] x [py, py+H] x [pz-HW, pz+HW].
    var x0 = Int(floor(px - PLAYER_HW + PHYS_SKIN))
    var x1 = Int(floor(px + PLAYER_HW - PHYS_SKIN))
    var y0 = Int(floor(py + PHYS_SKIN))
    var y1 = Int(floor(py + PLAYER_HEIGHT - PHYS_SKIN))
    var z0 = Int(floor(pz - PLAYER_HW + PHYS_SKIN))
    var z1 = Int(floor(pz + PLAYER_HW - PHYS_SKIN))
    for yy in range(y0, y1 + 1):
        for xx in range(x0, x1 + 1):
            for zz in range(z0, z1 + 1):
                if grid_is_solid(grid, xx, yy, zz):
                    return True
    return False


def column_surface(grid: WorldGrid, tx: Int, tz: Int) -> Int:
    # top of the highest solid block in a column, or -1 when all air
    var y = WORLD_BY - 1
    while y >= 0:
        if grid_is_solid(grid, tx, y, tz):
            return y + 1
        y -= 1
    return -1


def _axis_collides(grid: WorldGrid, axis: Int, px: Float64, py: Float64,
                   pz: Float64, trial: Float64) -> Bool:
    # box_collides with `trial` substituted for the moving axis coordinate
    # (axis 0 = x, 2 = z)
    var bx = px
    var bz = pz
    if axis == 0:
        bx = trial
    else:
        bz = trial
    return box_collides(grid, bx, py, bz)


def sweep_axis(grid: WorldGrid, axis: Int, px: Float64, py: Float64,
               pz: Float64, d: Float64) raises -> Float64:
    # sweep the player AABB along ONE horizontal axis (axis 0 = x,
    # axis 2 = z) by d and return the new coordinate for that axis:
    #   * take the move when the target spot is collision-free;
    #   * otherwise clamp flush against the face of the first entered
    #     cell -- but only accept the clamp if the clamped spot is
    #     ITSELF collision-free. Without that guard the clamps could
    #     drop the box into a solid cell when the blocking cell was
    #     diagonal to the movement (corner pits) -- the player then sat
    #     inside blocks, and the next clamps teleported it straight
    #     through walls.
    #   * epsilon threshold: yaw trig can leave ~1e-16 noise in the
    #     wish vector, which must not trigger collision repositioning.
    var cur = px if axis == 0 else pz
    if abs(d) <= 1e-9:
        return cur
    var nx = cur + d
    if not _axis_collides(grid, axis, px, py, pz, nx):
        return nx
    var flush = cur
    if d > 0.0:
        # clamp against the entered cell's left face
        var c = floor(nx + PLAYER_HW)
        var f = Float64(c) - PLAYER_HW - PHYS_SKIN
        if f > cur:
            flush = f
    else:
        var c = floor(nx - PLAYER_HW)
        var f = Float64(c) + 1.0 + PLAYER_HW + PHYS_SKIN
        if f < cur:
            flush = f
    if flush != cur and not _axis_collides(grid, axis, px, py, pz, flush):
        return flush
    return cur


struct Player(ImplicitlyCopyable):
    var cam: Camera
    # -- collision physics (added in this port) --
    var pos: Vec3         # feet center position (camera sits above it)
    var vel_y: Float64
    var on_ground: Bool
    var fly_mode: Bool    # True = original free-fly camera
    var f_was_down: Bool  # edge detection for the F toggle

    def __init__(out self):
        # position is set by the spawn search before the world builds
        var pos = vec3(8.5, Float32(CHUNK_SIZE), 8.5)
        self.cam = Camera(pos, -90.0, 0.0)
        self.pos = pos
        self.vel_y = 0.0
        self.on_ground = False
        self.fly_mode = False
        self.f_was_down = False

    def set_spawn(mut self, sx: Float64, sz: Float64):
        # main.mojo runs terrain_gen.find_spawn() before the world builds
        # and hands the dry-land column here
        self.pos = vec3(Float32(sx), Float32(CHUNK_SIZE), Float32(sz))
        self.cam.position = vec3(
            Float32(sx), Float32(CHUNK_SIZE) + Float32(EYE_HEIGHT),
            Float32(sz),
        )

    def init_physics(mut self, grid: WorldGrid) raises:
        # resolve the spawn: find a dry-land surface column near the
        # spawn point whose headroom keeps the player AABB collision-free,
        # and center the body mid-cell (x+0.5, z+0.5) so the 0.6-wide box
        # starts inside a single column instead of straddling a block
        # boundary. The infinite world can spawn near oceans, rivers and
        # mountain walls, so the ring search goes out to 40 blocks and
        # rejects columns at or below the water line.
        var x = Int(self.pos[0])
        var z = Int(self.pos[2])
        var spawn_x = Float64(x) + 0.5
        var spawn_z = Float64(z) + 0.5
        var spawn_y = Float64(CHUNK_SIZE)

        var found = False
        # ring search (r = 0..40 blocks) around the requested spawn column
        for r in range(0, 41):
            for dx in range(-r, r + 1):
                for dz in range(-r, r + 1):
                    if abs(dx) != r and abs(dz) != r:
                        continue    # ring cells only
                    var tx = x + dx
                    var tz = z + dz
                    # surface = top of the highest solid block in the column;
                    # reject tree canopies (leaves/wood) so the player does
                    # not spawn on top of a tree
                    var surface = column_surface(grid, tx, tz)
                    if surface < 0:
                        continue    # void column
                    var top_id = grid_voxel_id(grid, tx, surface - 1, tz)
                    if top_id != GRASS and top_id != SAND and top_id != DIRT \
                        and top_id != STONE and top_id != SNOW:
                        continue
                    # dry land only: at/below the water line the spawn would
                    # start submerged (ocean floor / river bed). The floor
                    # follows the terrain band (sea level moved up with the
                    # world-depth update, see settings.SPAWN_DRY_SURFACE)
                    if surface <= SPAWN_DRY_SURFACE:
                        continue
                    # two blocks of headroom (the AABB is 1.8 tall)
                    if surface + 2 > WORLD_BY - 1:
                        continue
                    if grid_is_solid(grid, tx, surface, tz):
                        continue
                    if grid_is_solid(grid, tx, surface + 1, tz):
                        continue
                    # AABB centered mid-cell must be entirely clear
                    if not box_collides(grid, Float64(tx) + 0.5,
                                        Float64(surface), Float64(tz) + 0.5):
                        spawn_x = Float64(tx) + 0.5
                        spawn_y = Float64(surface)
                        spawn_z = Float64(tz) + 0.5
                        found = True
                        break
                if found:
                    break
            if found:
                break

        if not found:
            # fallback: top of the center column's surface (the physics
            # clamps will eject the body from any overlap on frame one)
            var surface = column_surface(grid, x, z)
            if surface >= 0:
                spawn_y = Float64(surface)

        self.pos = vec3(
            Float32(spawn_x), Float32(spawn_y), Float32(spawn_z)
        )
        self.cam.position = vec3(
            Float32(spawn_x), Float32(spawn_y) + Float32(EYE_HEIGHT),
            Float32(spawn_z),
        )

    def update(mut self,
               grid: WorldGrid,
               delta_time: Float64) raises:
        self.mouse_control()
        self.fly_toggle()
        if self.fly_mode:
            self.fly_control(delta_time)
        else:
            self.walk_control(grid, delta_time)
        self.cam.update()

    def mouse_control(mut self) raises:
        # pg.mouse.get_rel() -> one poll per frame through the shim
        var (mouse_dx, mouse_dy) = vke_mouse_rel()
        if mouse_dx != 0:
            self.cam.rotate_yaw(Float64(mouse_dx) * MOUSE_SENSITIVITY)
        if mouse_dy != 0:
            self.cam.rotate_pitch(Float64(mouse_dy) * MOUSE_SENSITIVITY)

    def fly_toggle(mut self) raises:
        # F switches between walk (gravity + collision) and the
        # original free-fly camera; needs edge detection
        var f_down = vke_key_down(SDL_SCANCODE_F)
        if f_down and not self.f_was_down:
            self.fly_mode = not self.fly_mode
            if self.fly_mode:
                self.vel_y = 0.0
            else:
                # keep continuity: resume walking from the camera position
                self.pos = vec3(
                    self.cam.position[0],
                    self.cam.position[1] - Float32(EYE_HEIGHT),
                    self.cam.position[2],
                )
        self.f_was_down = f_down

    def fly_control(mut self, delta_time: Float64) raises:
        # original keyboard_control(): W/S/D/A + Q/E up/down, full 3D
        # movement along the view vector (frame-based speed, unchanged)
        var vel = PLAYER_SPEED * delta_time
        if vke_key_down(SDL_SCANCODE_W):
            self.cam.move_forward(vel)
        if vke_key_down(SDL_SCANCODE_S):
            self.cam.move_back(vel)
        if vke_key_down(SDL_SCANCODE_D):
            self.cam.move_right(vel)
        if vke_key_down(SDL_SCANCODE_A):
            self.cam.move_left(vel)
        if vke_key_down(SDL_SCANCODE_Q):
            self.cam.move_up(vel)
        if vke_key_down(SDL_SCANCODE_E):
            self.cam.move_down(vel)
        self.pos = vec3(
            self.cam.position[0],
            self.cam.position[1] - Float32(EYE_HEIGHT),
            self.cam.position[2],
        )

    def walk_control(mut self,
                     grid: WorldGrid,
                     delta_time: Float64) raises:
        var dt = delta_time * 0.001  # ms -> seconds
        if dt > MAX_PHYS_DT:        # first-frame spike (world build time)
            dt = MAX_PHYS_DT

        # wish direction on the XZ plane from the camera yaw
        var fx = cos(self.cam.yaw)
        var fz = sin(self.cam.yaw)
        var rx = -fz   # right = (-sin(yaw), 0, cos(yaw)) on the XZ plane
        var rz = fx
        var wx = 0.0
        var wz = 0.0
        if vke_key_down(SDL_SCANCODE_W):
            wx += fx
            wz += fz
        if vke_key_down(SDL_SCANCODE_S):
            wx -= fx
            wz -= fz
        if vke_key_down(SDL_SCANCODE_D):
            wx += rx
            wz += rz
        if vke_key_down(SDL_SCANCODE_A):
            wx -= rx
            wz -= rz
        var l = sqrt(wx * wx + wz * wz)
        var dx = 0.0
        var dz = 0.0
        if l > 1e-9:
            dx = (wx / l) * WALK_SPEED * dt
            dz = (wz / l) * WALK_SPEED * dt

        # jump (holding space auto-jumps on landing, like Minecraft)
        if self.on_ground and vke_key_down(SDL_SCANCODE_SPACE):
            self.vel_y = JUMP_SPEED
            self.on_ground = False

        # gravity with a terminal velocity cap (also guarantees < 1 block
        # of fall per frame, so the per-axis sweep cannot tunnel)
        self.vel_y -= GRAVITY * dt
        if self.vel_y < -MAX_FALL_SPEED:
            self.vel_y = -MAX_FALL_SPEED

        # ---- per-axis AABB resolution: X, then Z, then Y ----
        # INVARIANT: the box must be collision-free after every axis step
        # (see sweep_axis for the flush-clamp guard; X and Z share it,
        # Y has its own sub-stepped landing logic below).
        var px = Float64(self.pos[0])
        var py = Float64(self.pos[1])
        var pz = Float64(self.pos[2])

        # safety net: if the box somehow started overlapping terrain (a
        # voxel was placed into the player, or a bad spawn), eject upward
        # to the first free spot instead of letting the axis clamps
        # operate from inside a block (which teleports through walls)
        if box_collides(grid, px, py, pz):
            for k in range(1, 5):
                if not box_collides(grid, px, py + Float64(k), pz):
                    py += Float64(k)
                    self.vel_y = 0.0
                    self.on_ground = True
                    break

        px = sweep_axis(grid, 0, px, py, pz, dx)
        pz = sweep_axis(grid, 2, px, py, pz, dz)

        # ---- Y axis (gravity) ----
        var ny = py + self.vel_y * dt
        if self.vel_y <= 0.0:
            # fall in sub-steps of < 1 block so a fast drop cannot
            # tunnel through solid voxels (terminal velocity 50 b/s)
            var steps = Int(abs(ny - py)) + 1
            var step = (ny - py) / Float64(steps)
            var cy = py
            var landed = False
            for _ in range(steps):
                var ty = cy + step
                if box_collides(grid, px, ty, pz):
                    # land on top of the block below (only if that spot
                    # is actually free -- low ceilings must not swallow
                    # the head into an overhang)
                    var land = floor(ty + PHYS_SKIN) + 1.0
                    if not box_collides(grid, px, land, pz):
                        py = land
                        self.vel_y = 0.0
                        self.on_ground = True
                    else:
                        # blocked with no free landing spot: hold the
                        # last free sub-step position
                        py = cy
                        self.vel_y = 0.0
                        self.on_ground = True
                    landed = True
                    break
                cy = ty
            if not landed:
                py = cy
                self.on_ground = False
        else:
            if box_collides(grid, px, ny, pz):
                self.vel_y = 0.0  # bonk: head hit the ceiling
            else:
                py = ny
            self.on_ground = False

        self.pos = vec3(Float32(px), Float32(py), Float32(pz))
        # the eye (and the ray cast origin) follows the body
        self.cam.position = vec3(
            Float32(px), Float32(py + EYE_HEIGHT), Float32(pz)
        )
        # headless debug (VKE_TRACE>=1): the resolved position must never
        # sit inside the terrain -- an overlap here means a collision bug
        if vke_trace_enabled() > 0 and box_collides(
            grid, Float64(px), Float64(py), Float64(pz)
        ):
            # list the overlapping solid cells for the trace
            var x0 = Int(floor(px - PLAYER_HW + PHYS_SKIN))
            var x1 = Int(floor(px + PLAYER_HW - PHYS_SKIN))
            var y0 = Int(floor(py + PHYS_SKIN))
            var y1 = Int(floor(py + PLAYER_HEIGHT - PHYS_SKIN))
            var z0 = Int(floor(pz - PLAYER_HW + PHYS_SKIN))
            var z1 = Int(floor(pz + PLAYER_HW - PHYS_SKIN))
            var cells = String("")
            for yy in range(y0, y1 + 1):
                for xx in range(x0, x1 + 1):
                    for zz in range(z0, z1 + 1):
                        if grid_is_solid(grid, xx, yy, zz):
                            cells += String(
                                "(") + String(xx) + String(",") + String(yy) + String(",") + String(zz) + String(")")
            print(
                "PHYS WARN: AABB at (", px, ", ", py, ", ", pz, ") vel_y=",
                self.vel_y, " on_ground=", self.on_ground,
                " solid cells: ", cells,
            )
