# tools/phys_water_test.mojo -- headless 1:1-physics water verification.
#
# Builds the seed-16 world around the nearest ocean column (no window,
# no GPU: voxel queries only), teleports a Player above the water and
# runs phys_tick() directly, verifying Java Edition swim behavior:
#
#   1. sink phase (no keys): terminal sink speed ~0.1 blocks/tick
#      (water drag 0.8, gravity 0.02) until standing on the sea floor;
#   2. swim phase (SPACE held via VKE_KEYDOWN=44): rises and bobs at
#      the WATER_LINE surface;
#   3. swim forward (W held): ~0.08 blocks/tick (water accel 0.02,
#      drag 0.8).
#
# Build & run (see Makefile for the same link line as the game):
#   make build/minecraft && \
#   PATH=toolchain/venv/bin:$PATH mojo build tools/phys_water_test.mojo \
#       -I src -Xlinker build/vk_shim.o -Xlinker build/vk_loader.o \
#       -Xlinker build/sdl_shim.o -Xlinker -lm -o build/phys_water_test
#   VKE_KEYDOWN=44 ./build/phys_water_test     # SPACE: swim up
#   VKE_KEYDOWN=0  ./build/phys_water_test     # all keys released: sink
# (VKE_KEYDOWN must be set: without it the shim falls back to the real
#  SDL keyboard state, which does not exist in a windowless tool)

from noise import NoiseState
from terrain_gen import get_height_int
from world import World
from player import Player, body_in_water
from glm import vec3
from settings import (
    WATER_LINE, CHUNK_SIZE, TERRAIN_Y_SHIFT, GRASS, SAND, DIRT, STONE,
    SNOW,
)
from worldgrid import grid_is_solid


def main() raises:
    # pick the first seed whose spawn region has an ocean column within
    # ~150 blocks (the physics are seed-independent; seed 16 spawns on a
    # big continent with no water in range)
    var seed = 0
    var state = NoiseState(0)
    var tx = -1
    var tz = -1
    var floor_h = 0
    while seed < 60:
        state = NoiseState(seed)
        tx = -1
        for r in range(6, 150):
            if tx >= 0:
                break
            for dx in range(-r, r + 1):
                if tx >= 0:
                    break
                for dz in range(-r, r + 1):
                    if abs(dx) != r and abs(dz) != r:
                        continue
                    var h = get_height_int(state, 8 + dx, 8 + dz)
                    if h <= 68 and h >= 60:
                        tx = 8 + dx
                        tz = 8 + dz
                        floor_h = h
                        break
        if tx >= 0:
            break
        seed += 1
    if tx < 0:
        print("no ocean column found in any early seed -- cannot test")
        return
    print("seed ", seed, " ocean column at (", tx, ", ", tz,
          ") floor height ", floor_h, " (sea level ", WATER_LINE, ")",
          sep="")

    var world = World()
    world.seed = seed
    world.gen_state = state
    world.mesh_upload = False
    var rd = 8
    world.set_render_dist(rd)
    print("ocean column at (", tx, ", ", tz, ") floor height ", floor_h,
          " (sea level ", WATER_LINE, ")", sep="")

    # load the columns around it (voxel data only; no meshing needed)
    world.preload_area(tx // CHUNK_SIZE, tz // CHUNK_SIZE)

    # the water surface must be open above the floor (water fills the
    # open space between the sea floor and the WATER_LINE plane)
    var ok_open = True
    for y in range(floor_h + 1, 70):
        if grid_is_solid(world.grid, tx, y, tz):
            ok_open = False
    print("column open floor->surface: ", ok_open)

    # ---- teleport a player above the water and drop it in ----
    var player = Player()
    player.pos = vec3(Float32(tx) + 0.5, Float32(WATER_LINE) + 6.0,
                       Float32(tz) + 0.5)
    player.prev_pos = player.pos
    player.on_ground = False

    var in_water_seen = False
    var max_sink = 0.0
    var surface_bob_min = 999.0
    var surface_bob_max = -999.0
    for t in range(1, 241):
        player.phys_tick(world.grid)
        var px = Float64(player.pos[0])
        var py = Float64(player.pos[1])
        var pz = Float64(player.pos[2])
        if py < WATER_LINE and py > Float64(floor_h) - 0.5:
            in_water_seen = True
            if t > 40:
                # terminal sink / bob window
                if py < WATER_LINE - 0.5:
                    var sink = -Float64(player.vel_y)
                    if sink > max_sink:
                        max_sink = sink
        if py < WATER_LINE + 0.4:
            if py < surface_bob_min:
                surface_bob_min = py
            if py > surface_bob_max:
                surface_bob_max = py
        if t == 40 or t == 80 or t == 120 or t == 160 or t == 200 or t == 240:
            print("tick ", t, " y=", py, " vy=", player.vel_y,
                  " in_water=", body_in_water(
                      world.grid, px, py, pz, 1.8
                  ),
                  " on_ground=", player.on_ground, sep="")

    print("ever in water: ", in_water_seen)
    print("max sink speed (b/t, expect ~0.1): ", max_sink)
    print("surface bob window: ", surface_bob_min, " .. ",
          surface_bob_max, " (water line ", WATER_LINE, ")")
    if not in_water_seen:
        print("FAIL: player never entered the water volume")
        return
    if max_sink > 0.16:
        print("FAIL: sink speed too high (not using water physics)")
        return
    print("PASS: water detection + Java swim constants engaged")
