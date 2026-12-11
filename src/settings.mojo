# settings.mojo -- translated from settings.py (all values identical).
#
# Python module-level constants -> Mojo `comptime` (compile-time) values.
# Derived trig constants were precomputed so no comptime math calls are
# needed (values below are the exact Float64 results of the Python
# expressions in the original file).

# OpenGL settings (kept for parity; the Vulkan backend reports its own
# context info -- the window/depth/msaa setup is handled by shim/vk_shim.c)
comptime MAJOR_VER = 3
comptime MINOR_VER = 3
comptime DEPTH_SIZE = 24
comptime NUM_SAMPLES = 1  # antialiasing

# resolution
comptime WIN_RES_W = 1600
comptime WIN_RES_H = 900

# world generation
comptime SEED = 16

# ray casting
comptime MAX_RAY_DIST = 6

# chunk
comptime CHUNK_SIZE = 48
comptime H_CHUNK_SIZE = CHUNK_SIZE // 2
comptime CHUNK_AREA = CHUNK_SIZE * CHUNK_SIZE
comptime CHUNK_VOL = CHUNK_AREA * CHUNK_SIZE
comptime CHUNK_SPHERE_RADIUS: Float64 = 41.569219381653056  # 24 * sqrt(3)

# world
comptime WORLD_W = 20
comptime WORLD_H = 2
comptime WORLD_D = WORLD_W
comptime WORLD_AREA = WORLD_W * WORLD_D
comptime WORLD_VOL = WORLD_AREA * WORLD_H

# world center
comptime CENTER_XZ = WORLD_W * H_CHUNK_SIZE
comptime CENTER_Y = WORLD_H * H_CHUNK_SIZE

# camera
comptime ASPECT_RATIO: Float64 = 1.7777777777777777  # 1600 / 900
comptime FOV_DEG = 50
comptime V_FOV: Float64 = 0.8726646259971648  # glm.radians(50)
comptime H_FOV: Float64 = 1.3843406825850273  # 2*atan(tan(v/2)*aspect)
comptime NEAR: Float64 = 0.1
comptime FAR: Float64 = 2000.0
comptime PITCH_MAX: Float64 = 1.5533430342749532  # glm.radians(89)

# player
comptime PLAYER_SPEED = 0.005
comptime PLAYER_ROT_SPEED = 0.003
# PLAYER_POS = vec3(CENTER_XZ, CHUNK_SIZE, CENTER_XZ)
comptime MOUSE_SENSITIVITY = 0.002

# player collision physics (added in this port -- see README):
# the original Python game moved the camera through the world freely
comptime PLAYER_HW: Float64 = 0.3        # AABB half width (0.6 wide box)
comptime PLAYER_HEIGHT: Float64 = 1.8   # AABB height
comptime EYE_HEIGHT: Float64 = 1.62     # camera above the feet
comptime WALK_SPEED: Float64 = 5.0      # blocks / second
comptime GRAVITY: Float64 = 32.0        # blocks / second^2
comptime JUMP_SPEED: Float64 = 9.0      # ~1.27 block jump apex
comptime MAX_FALL_SPEED: Float64 = 50.0 # terminal velocity cap

# colors
comptime BG_COLOR_R: Float64 = 0.58
comptime BG_COLOR_G: Float64 = 0.83
comptime BG_COLOR_B: Float64 = 0.99

# textures (voxel ids)
comptime SAND = 1
comptime GRASS = 2
comptime DIRT = 3
comptime STONE = 4
comptime SNOW = 5
comptime LEAVES = 6
comptime WOOD = 7

# terrain levels
comptime SNOW_LVL = 54
comptime STONE_LVL = 49
comptime DIRT_LVL = 40
comptime GRASS_LVL = 8
comptime SAND_LVL = 7

# tree settings
comptime TREE_PROBABILITY: Float64 = 0.02
comptime TREE_WIDTH = 4
comptime TREE_HEIGHT = 8
comptime TREE_H_WIDTH = TREE_WIDTH // 2
comptime TREE_H_HEIGHT = TREE_HEIGHT // 2

# water
comptime WATER_LINE: Float64 = 5.6
comptime WATER_AREA = 4800  # 5 * CHUNK_SIZE * WORLD_W

# cloud
comptime CLOUD_SCALE = 25
comptime CLOUD_HEIGHT = 192  # WORLD_H * CHUNK_SIZE * 2

# SDL scancodes used for input (verified against SDL_scancode.h)
comptime SDL_SCANCODE_A = 4
comptime SDL_SCANCODE_D = 7
comptime SDL_SCANCODE_E = 8
comptime SDL_SCANCODE_F = 9
comptime SDL_SCANCODE_Q = 20
comptime SDL_SCANCODE_S = 22
comptime SDL_SCANCODE_W = 26
comptime SDL_SCANCODE_SPACE = 44
comptime SDL_SCANCODE_ESCAPE = 41
