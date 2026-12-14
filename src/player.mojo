# player.mojo -- translated from player.py
#
# MINECRAFT 1:1 PHYSICS UPDATE (v7): movement is now a faithful port of
# Java Edition's player physics instead of the v6 "momentum" model that
# read as over the top:
#
#   * physics run in FIXED 50 ms TICKS (20 TPS) exactly like Minecraft,
#     in per-tick units with the vanilla constants (settings MC_*); the
#     renderer INTERPOLATES the camera between the last two tick
#     positions, so motion is butter-smooth at any frame rate while the
#     simulation itself is frame-rate independent;
#   * verified against the published Java Edition numbers by
#     simulation (tools/mc_phys_sim.py): walk 4.317 blocks/s,
#     sprint 5.612, sneak 1.295, jump apex 1.2522 blocks over 12 ticks;
#   * tick order mirrors LivingEntity.travel: accelerate (moveFlying)
#     -> move (Entity.move's 0.98 horizontal scale) -> gravity
#     (0.08/tick) + vertical drag (0.98) -> horizontal drag
#     (slipperiness 0.6 * 0.91 = 0.546 on ground, 0.91 in air);
#   * SPRINTING: hold Left Ctrl or double-tap W (350 ms window);
#     +30% acceleration, a 0.2 forward boost on sprint-jumps, a 10%
#     wider FOV (eased 0.5/tick like the fovModifier lerp), cancelled
#     by releasing W, sneaking, hitting a wall or entering water;
#   * SNEAKING: hold Left/Right Shift -- input scales to 30%, the AABB
#     shrinks to 1.5 blocks, the eye lowers to 1.27 (animated 0.5/tick)
#     and Minecraft's maybeBackOffFromEdge keeps you from walking off
#     block edges while on the ground; standing up is refused under a
#     low ceiling;
#   * SWIMMING: Java Edition water physics (accel 0.02, drag 0.8,
#     gravity 0.02, +0.04/tick while holding SPACE, and the 0.3
#     auto-hop when pushing against a shore), so oceans and pools are
#     crossable and climbable like the real game;
#   * jumpTicks = 10, counted down EVERY tick: a HELD SPACE key
#     re-jumps the instant you land -- continuous 12-tick hops, like
#     Minecraft's hold-space rhythm.
#
# Player is composition over Camera (Mojo has no inheritance). The
# original F-key free-fly camera is kept for parity (frame-based).
#
# INFINITE-WORLD UPDATE: collision queries resolve voxels through the
# streamed WorldGrid (unloaded columns read as air; the streaming radius
# is far beyond reach of any movement speed). Below y = 0 the physics
# see an invisible bedrock floor, so a dug-through column cannot drop
# the player into an endless void.

from std.math import cos, sin, sqrt, floor

from camera import Camera
from glm import Vec3, vec3
from settings import (
    PLAYER_SPEED, MOUSE_SENSITIVITY,
    PLAYER_HW, PLAYER_HEIGHT, SNEAK_HEIGHT, EYE_HEIGHT, EYE_HEIGHT_SNEAK,
    MC_TICK_DT, MC_WALK_SPEED, MC_SPRINT_MULT, MC_SNEAK_INPUT,
    MC_AIR_ACCEL, MC_AIR_ACCEL_SPRINT, MC_GRAVITY, MC_V_DRAG,
    MC_GROUND_SLIP, MC_FRICTION, MC_MOVE_SCALE, MC_JUMP_VEL,
    MC_SPRINT_JUMP_BOOST, MC_JUMP_COOLDOWN_TICKS, MC_SPRINT_TAP_TICKS,
    MC_SPRINT_FOV_MULT, MC_WATER_ACCEL, MC_WATER_DRAG, MC_WATER_GRAVITY,
    MC_SWIM_UP, MC_WATER_JUMP_OUT, MC_EDGE_STEP, WATER_LINE,
    CHUNK_SIZE, WORLD_BY, SPAWN_DRY_SURFACE,
    SDL_SCANCODE_W, SDL_SCANCODE_S, SDL_SCANCODE_A, SDL_SCANCODE_D,
    SDL_SCANCODE_Q, SDL_SCANCODE_E, SDL_SCANCODE_F, SDL_SCANCODE_SPACE,
    SDL_SCANCODE_LCTRL, SDL_SCANCODE_RCTRL,
    SDL_SCANCODE_LSHIFT, SDL_SCANCODE_RSHIFT,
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


def box_collides(grid: WorldGrid,
                 px: Float64, py: Float64, pz: Float64,
                 height: Float64) -> Bool:
    # does the player AABB (centered on px/pz, feet at py, `height` tall)
    # overlap a solid voxel? The box spans [px-HW, px+HW] x
    # [py, py+height] x [pz-HW, pz+HW]. `height` is the standing 1.8 or
    # the sneaking 1.5 box (Java Edition crouch hitbox).
    var x0 = Int(floor(px - PLAYER_HW + PHYS_SKIN))
    var x1 = Int(floor(px + PLAYER_HW - PHYS_SKIN))
    var y0 = Int(floor(py + PHYS_SKIN))
    var y1 = Int(floor(py + height - PHYS_SKIN))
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


def water_column_floor(grid: WorldGrid, tx: Int, tz: Int) -> Int:
    # top of the highest solid cell at or below the sea-surface cell
    # (Int(floor(WATER_LINE)) = 69). The water in this game is the plane
    # at WATER_LINE: it visually fills the open space between this floor
    # and the plane, so a column whose surface block sits at 70+ is dry
    # land, and a cave sealed under the ocean floor stays dry because
    # its column's water floor is the seabed above it.
    var y = Int(floor(WATER_LINE))
    while y >= 0:
        if grid_is_solid(grid, tx, y, tz):
            return y + 1
        y -= 1
    return 0    # fully open column: water reaches down to the bottom


def body_in_water(grid: WorldGrid,
                  px: Float64, py: Float64, pz: Float64,
                  height: Float64) -> Bool:
    # does any part of the AABB dip into the open water volume below the
    # WATER_LINE plane? Per column the water occupies [floor, WATER_LINE);
    # the body touches it when the feet are below the plane and the head
    # is above that column's water floor (the collision-free invariant
    # makes false positives -- a body below a raised seabed -- impossible:
    # a body whose head is above floor 70 must be standing on it, i.e.
    # its feet are at 70+, already rejected by the plane test).
    if py >= WATER_LINE:
        return False
    var x0 = Int(floor(px - PLAYER_HW + PHYS_SKIN))
    var x1 = Int(floor(px + PLAYER_HW - PHYS_SKIN))
    var z0 = Int(floor(pz - PLAYER_HW + PHYS_SKIN))
    var z1 = Int(floor(pz + PLAYER_HW - PHYS_SKIN))
    for xx in range(x0, x1 + 1):
        for zz in range(z0, z1 + 1):
            var fl = water_column_floor(grid, xx, zz)
            if py + height > Float64(fl):
                return True
    return False


def _axis_collides(grid: WorldGrid, axis: Int, px: Float64, py: Float64,
                   pz: Float64, trial: Float64, height: Float64) -> Bool:
    # box_collides with `trial` substituted for the moving axis coordinate
    # (axis 0 = x, 2 = z)
    var bx = px
    var bz = pz
    if axis == 0:
        bx = trial
    else:
        bz = trial
    return box_collides(grid, bx, py, bz, height)


def sweep_axis(grid: WorldGrid, axis: Int, px: Float64, py: Float64,
               pz: Float64, d: Float64,
               height: Float64) raises -> Float64:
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
    if not _axis_collides(grid, axis, px, py, pz, nx, height):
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
    if flush != cur and not _axis_collides(
        grid, axis, px, py, pz, flush, height
    ):
        return flush
    return cur


struct Player(ImplicitlyCopyable):
    var cam: Camera
    # ---- tick-space state (1:1 Minecraft physics, 20 TPS) ----
    var pos: Vec3          # feet center, END of the last physics tick
    var prev_pos: Vec3     # feet center, START of the last physics tick
                           # (the renderer lerps between the two)
    var vel_x: Float64     # blocks per TICK (vanilla units)
    var vel_y: Float64
    var vel_z: Float64
    var on_ground: Bool
    var fly_mode: Bool     # True = original free-fly camera
    var f_was_down: Bool   # edge detection for the F toggle
    # ---- movement states ----
    var sneaking: Bool          # Shift held (input x0.3, 1.5 box, edge
                                # protection, lower eye)
    var sprinting: Bool        # Ctrl / double-tap W (x1.3, FOV boost)
    var sprint_tap: Bool       # sticky double-tap-W sprint request
    var w_prev: Bool           # W held last tick (rising-edge detect)
    var w_last_rise: Int       # tick index of the last W press
    var tick_count: Int         # physics ticks so far
    var jump_cooldown: Int      # jumpTicks (hold-space rhythm)
    var tick_acc: Float64       # accumulated frame time towards a tick
    # ---- eye height animation (sneak crouch), tick-space ----
    var eye_cur: Float64
    var eye_prev: Float64
    # ---- sprint FOV effect (eased per tick like fovModifier) ----
    var fov_mult: Float64

    def __init__(out self):
        # position is set by the spawn search before the world builds
        var pos = vec3(8.5, Float32(CHUNK_SIZE), 8.5)
        self.cam = Camera(pos, -90.0, 0.0)
        self.pos = pos
        self.prev_pos = pos
        self.vel_y = 0.0
        self.vel_x = 0.0
        self.vel_z = 0.0
        self.on_ground = False
        self.fly_mode = False
        self.f_was_down = False
        self.sneaking = False
        self.sprinting = False
        self.sprint_tap = False
        self.w_prev = False
        self.w_last_rise = -1000
        self.tick_count = 0
        self.jump_cooldown = 0
        self.tick_acc = 0.0
        self.eye_cur = EYE_HEIGHT
        self.eye_prev = EYE_HEIGHT
        self.fov_mult = 1.0

    def set_spawn(mut self, sx: Float64, sz: Float64):
        # main.mojo runs terrain_gen.find_spawn() before the world builds
        # and hands the dry-land column here
        self.pos = vec3(Float32(sx), Float32(CHUNK_SIZE), Float32(sz))
        self.prev_pos = self.pos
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
                                        Float64(surface), Float64(tz) + 0.5,
                                        PLAYER_HEIGHT):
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
        self.prev_pos = self.pos
        self.eye_cur = EYE_HEIGHT
        self.eye_prev = EYE_HEIGHT
        self.cam.position = vec3(
            Float32(spawn_x), Float32(spawn_y) + Float32(EYE_HEIGHT),
            Float32(spawn_z),
        )

    def update(mut self,
               grid: WorldGrid,
               delta_time: Float64) raises:
        # delta_time: MILLISECONDS since the last frame (clock.tick()).
        # Mouse look stays per-frame (immediate); the body advances in
        # fixed 50 ms ticks and the camera position is interpolated
        # between the last two tick states.
        self.mouse_control()
        self.fly_toggle()
        if self.fly_mode:
            self.fly_control(delta_time)
            # ease the sprint FOV back to base while flying
            self.fov_mult += (1.0 - self.fov_mult) * min(
                1.0, delta_time * 0.001 * 10.0
            )
            self.cam.set_fov_mult(self.fov_mult)
        else:
            var dt = delta_time * 0.001
            if dt < 0.0:
                dt = 0.0
            if dt > 0.25:
                dt = 0.25        # first-frame world-build / tab-out spike
            self.tick_acc += dt
            # a paused-menu catch-up burst is capped at 5 ticks
            if self.tick_acc > 5.0 * MC_TICK_DT:
                self.tick_acc = 5.0 * MC_TICK_DT
            while self.tick_acc >= MC_TICK_DT:
                self.phys_tick(grid)
                self.tick_acc -= MC_TICK_DT
            # ---- interpolated camera (render space) ----
            var a = self.tick_acc / MC_TICK_DT
            var rx = Float64(self.prev_pos[0]) + (
                Float64(self.pos[0]) - Float64(self.prev_pos[0])
            ) * a
            var ry = Float64(self.prev_pos[1]) + (
                Float64(self.pos[1]) - Float64(self.prev_pos[1])
            ) * a
            var rz = Float64(self.prev_pos[2]) + (
                Float64(self.pos[2]) - Float64(self.prev_pos[2])
            ) * a
            var eye = self.eye_prev + (self.eye_cur - self.eye_prev) * a
            self.cam.position = vec3(
                Float32(rx), Float32(ry + eye), Float32(rz)
            )
            self.cam.set_fov_mult(self.fov_mult)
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
                self.vel_x = 0.0
                self.vel_z = 0.0
            else:
                # keep continuity: resume walking from the camera position
                self.pos = vec3(
                    self.cam.position[0],
                    self.cam.position[1] - Float32(EYE_HEIGHT),
                    self.cam.position[2],
                )
                self.prev_pos = self.pos
                self.vel_x = 0.0
                self.vel_z = 0.0
                self.vel_y = 0.0
                self.tick_acc = 0.0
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

    # ------------------------------------------------------------------
    # ONE Minecraft physics tick (50 ms). All velocities are in blocks
    # per tick; see the file header for the tick order.
    # ------------------------------------------------------------------
    def phys_tick(mut self, grid: WorldGrid) raises:
        self.tick_count += 1
        var px = Float64(self.pos[0])
        var py = Float64(self.pos[1])
        var pz = Float64(self.pos[2])

        # ---- input: forward/strafe from WASD ----
        var f = 0.0
        var s = 0.0
        if vke_key_down(SDL_SCANCODE_W):
            f += 1.0
        if vke_key_down(SDL_SCANCODE_S):
            f -= 1.0
        if vke_key_down(SDL_SCANCODE_D):
            s += 1.0
        if vke_key_down(SDL_SCANCODE_A):
            s -= 1.0

        # ---- sneaking state (Shift): x0.3 input, 1.5 AABB, 1.27 eye ----
        var sneak_key = vke_key_down(SDL_SCANCODE_LSHIFT) or \
            vke_key_down(SDL_SCANCODE_RSHIFT)
        if sneak_key:
            self.sneaking = True
        elif self.sneaking:
            # stand up only when the taller box stays collision-free
            # (crouch-walking under a 2-block gap keeps you crouched)
            if not box_collides(grid, px, py, pz, PLAYER_HEIGHT):
                self.sneaking = False
        var height = SNEAK_HEIGHT if self.sneaking else PLAYER_HEIGHT
        # sneaking scales the INPUT (MovementInputFromOptions rule), so
        # it also slows air control -- and blocks sprinting entirely
        if self.sneaking:
            f *= MC_SNEAK_INPUT
            s *= MC_SNEAK_INPUT

        # ---- sprinting state (Left Ctrl / Right Ctrl / double-tap W) ----
        var w_now = vke_key_down(SDL_SCANCODE_W)
        if w_now and not self.w_prev:
            if self.tick_count - self.w_last_rise <= MC_SPRINT_TAP_TICKS:
                self.sprint_tap = True     # second tap within the window
            self.w_last_rise = self.tick_count
        if not w_now:
            self.sprint_tap = False
        self.w_prev = w_now
        var sprint_key = vke_key_down(SDL_SCANCODE_LCTRL) or \
            vke_key_down(SDL_SCANCODE_RCTRL)
        if self.sprinting:
            # sprint CANCELS on: forward released / sneaking (below)
            if f <= 0.0 or self.sneaking:
                self.sprinting = False
        if (self.sprint_tap or sprint_key) and f > 0.0 \
            and not self.sneaking:
            self.sprinting = True

        # ---- in water? (Java Edition swim physics while submerged) ----
        var in_water = body_in_water(grid, px, py, pz, height)
        if in_water:
            self.sprinting = False    # vanilla stops sprinting in water

        # ---- acceleration (moveFlying / moveRelative) ----
        var accel = MC_WATER_ACCEL
        if not in_water:
            if self.on_ground:
                accel = MC_WALK_SPEED * (
                    MC_SPRINT_MULT if self.sprinting else 1.0
                )
            else:
                accel = MC_AIR_ACCEL_SPRINT if self.sprinting \
                    else MC_AIR_ACCEL
        # wish direction on the XZ plane from the camera yaw; diagonal
        # input is normalized (never magnified), exactly like the
        # moveFlying length guard (len < 1 stays unscaled for analog)
        var fx = cos(self.cam.yaw)
        var fz = sin(self.cam.yaw)
        var rx = -fz   # right = (-sin(yaw), 0, cos(yaw)) on the XZ plane
        var rz = fx
        var wx = f * fx + s * rx
        var wz = f * fz + s * rz
        var wl = sqrt(wx * wx + wz * wz)
        if wl > 1.0:
            wx /= wl
            wz /= wl
        elif wl <= 1e-9:
            wx = 0.0
            wz = 0.0
        self.vel_x += accel * wx
        self.vel_z += accel * wz

        # ---- jump / swim up (SPACE) ----
        var jump_held = vke_key_down(SDL_SCANCODE_SPACE)
        if in_water:
            if jump_held:
                self.vel_y += MC_SWIM_UP
        elif jump_held and self.on_ground and self.jump_cooldown == 0:
            self.vel_y = MC_JUMP_VEL
            self.on_ground = False
            self.jump_cooldown = MC_JUMP_COOLDOWN_TICKS
            if self.sprinting:
                # sprint-jump: 0.2 forward boost (EntityPlayerSP.jump)
                self.vel_x += MC_SPRINT_JUMP_BOOST * fx
                self.vel_z += MC_SPRINT_JUMP_BOOST * fz

        # ---- displacement for this tick (Entity.move scales the
        # horizontal motion by 0.98; vertical moves at full speed) ----
        var dx = MC_MOVE_SCALE * self.vel_x
        var dz = MC_MOVE_SCALE * self.vel_z
        var dy = self.vel_y

        # ---- sneak edge protection (maybeBackOffFromEdge): while
        # sneaking on the ground, back the move off in 0.05 steps until
        # the box offset by it still finds support within 0.6 below --
        # you can no longer walk off block edges while crouching ----
        if self.sneaking and self.on_ground and not in_water:
            while dx != 0.0 and not box_collides(
                grid, px + dx, py - 0.6, pz, height
            ):
                if abs(dx) <= MC_EDGE_STEP:
                    dx = 0.0
                elif dx > 0.0:
                    dx -= MC_EDGE_STEP
                else:
                    dx += MC_EDGE_STEP
            while dz != 0.0 and not box_collides(
                grid, px, py - 0.6, pz + dz, height
            ):
                if abs(dz) <= MC_EDGE_STEP:
                    dz = 0.0
                elif dz > 0.0:
                    dz -= MC_EDGE_STEP
                else:
                    dz += MC_EDGE_STEP

        # safety net: if the box somehow started overlapping terrain (a
        # voxel was placed into the player, or a bad spawn), eject upward
        # to the first free spot instead of letting the axis clamps
        # operate from inside a block (which teleports through walls)
        if box_collides(grid, px, py, pz, height):
            for k in range(1, 5):
                if not box_collides(grid, px, py + Float64(k), pz, height):
                    py += Float64(k)
                    self.vel_y = 0.0
                    self.on_ground = True
                    break

        # ---- horizontal moves: per-axis AABB sweeps, X then Z ----
        var nx = sweep_axis(grid, 0, px, py, pz, dx, height)
        var hit_wall_x = abs(nx - (px + dx)) > 1e-9
        px = nx
        var nz = sweep_axis(grid, 2, px, py, pz, dz, height)
        var hit_wall_z = abs(nz - (pz + dz)) > 1e-9
        pz = nz
        var collided_h = hit_wall_x or hit_wall_z
        if collided_h:
            self.sprinting = False    # vanilla cancels sprint on a wall hit

        # ---- Y axis (gravity / landing / head bonk) ----
        var ny = py + dy
        if self.vel_y <= 0.0:
            # fall in sub-steps of < 1 block so a fast drop cannot
            # tunnel through solid voxels (terminal velocity 3.92 b/tick)
            var steps = Int(abs(ny - py)) + 1
            var step = (ny - py) / Float64(steps)
            var cy = py
            var landed = False
            for _ in range(steps):
                var ty = cy + step
                if box_collides(grid, px, ty, pz, height):
                    # land on top of the block below (only if that spot
                    # is actually free -- low ceilings must not swallow
                    # the head into an overhang)
                    var land = floor(ty + PHYS_SKIN) + 1.0
                    if not box_collides(grid, px, land, pz, height):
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
            if box_collides(grid, px, ny, pz, height):
                self.vel_y = 0.0  # bonk: head hit the ceiling
            else:
                py = ny
            self.on_ground = False

        # ---- climbing out of water: pushing against a shore while
        # swimming hops you up (the 0.3 auto-hop) ----
        if in_water and collided_h:
            if self.vel_y < MC_WATER_JUMP_OUT:
                self.vel_y = MC_WATER_JUMP_OUT

        # ---- gravity + drag (after the move, vanilla tick order) ----
        if in_water:
            self.vel_x *= MC_WATER_DRAG
            self.vel_z *= MC_WATER_DRAG
            self.vel_y = self.vel_y * MC_WATER_DRAG - MC_WATER_GRAVITY
        else:
            self.vel_y = (self.vel_y - MC_GRAVITY) * MC_V_DRAG
            var drag = MC_GROUND_SLIP * MC_FRICTION if self.on_ground \
                else MC_FRICTION
            self.vel_x *= drag
            self.vel_z *= drag

        # jump cooldown (jumpTicks / noJumpTicks) counts down EVERY
        # tick, exactly like vanilla LivingEntity: the 10-tick cooldown
        # is shorter than the 12-tick airtime, so it has always expired
        # by the time you land -- with SPACE still held the next jump
        # fires the same tick you touch the ground, giving the
        # continuous hold-space hop rhythm (one hop every 12 ticks).
        # (v7 wrongly froze the countdown while airborne, which added a
        # 10-tick ground pause between hops -- holding SPACE read as
        # "jump once, then wait".)
        if self.jump_cooldown > 0:
            self.jump_cooldown -= 1

        # ---- eye height animation: 0.5/tick toward the crouch height ----
        var eye_target = EYE_HEIGHT_SNEAK if self.sneaking else EYE_HEIGHT
        self.eye_prev = self.eye_cur
        self.eye_cur += (eye_target - self.eye_cur) * 0.5

        # ---- sprint FOV effect: eased 0.5/tick (fovModifier lerp) ----
        var fov_target = MC_SPRINT_FOV_MULT if self.sprinting else 1.0
        self.fov_mult += (fov_target - self.fov_mult) * 0.5

        # ---- commit the tick ----
        self.prev_pos = self.pos
        self.pos = vec3(Float32(px), Float32(py), Float32(pz))

        # headless debug (VKE_TRACE>=1): the resolved position must never
        # sit inside the terrain -- an overlap here means a collision bug
        if vke_trace_enabled() > 0 and box_collides(
            grid, px, py, pz, height
        ):
            # list the overlapping solid cells for the trace
            var x0 = Int(floor(px - PLAYER_HW + PHYS_SKIN))
            var x1 = Int(floor(px + PLAYER_HW - PHYS_SKIN))
            var y0 = Int(floor(py + PHYS_SKIN))
            var y1 = Int(floor(py + height - PHYS_SKIN))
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
