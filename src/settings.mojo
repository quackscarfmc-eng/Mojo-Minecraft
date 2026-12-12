# settings.mojo -- world/engine constants.
#
# EXTREME-SCALE UPDATE (world generation stretched to the engine's limits):
# The original translation kept the Python game's 960 x 96 x 960 world
# (800 chunks of 48^3). This build multiplies the playable volume ~10x:
#
#   chunks        800      -> 27,648   (48 x 12 x 48 grid)
#   chunk size    48^3     -> 32^3     (power-of-two: // and % become
#                                       shifts/masks in the meshing hot path)
#   world size    960x96x960 -> 1536 x 384 x 1536  (906M voxels, 2.36M columns)
#   max terrain   ~96      -> ~372     (ridged mountain ranges with snow
#                                       giants, deep valleys, grand caves)
#
# CHUNK_SIZE must stay <= 63: the packed chunk vertex format stores local
# x/y/z in 6 bits each (shaders/chunk.vert), and face vertices pack x+1
# (== CHUNK_SIZE at the border). 32 keeps that comfortable and makes every
# chunk index computation a bit-shift.
#
# Derived trig constants are precomputed so no comptime math calls are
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
comptime CHUNK_SIZE = 32
comptime H_CHUNK_SIZE = CHUNK_SIZE // 2
comptime CHUNK_AREA = CHUNK_SIZE * CHUNK_SIZE
comptime CHUNK_VOL = CHUNK_AREA * CHUNK_SIZE
comptime CHUNK_SHIFT = 5                       # log2(CHUNK_SIZE)
comptime CHUNK_MASK = CHUNK_SIZE - 1           # CHUNK_SIZE - 1 (bit mask)
comptime CHUNK_SPHERE_RADIUS: Float64 = 27.712812921102035  # 16 * sqrt(3)

# world
# 48 x 12 x 48 chunks = 27,648 chunks = 1536 x 384 x 1536 voxels.
# Voxel storage: WORLD_VOL * CHUNK_VOL bytes ~= 864 MiB.
comptime WORLD_W = 48
comptime WORLD_H = 12
comptime WORLD_D = WORLD_W
comptime WORLD_AREA = WORLD_W * WORLD_D
comptime WORLD_VOL = WORLD_AREA * WORLD_H

# world center
comptime CENTER_XZ = WORLD_W * H_CHUNK_SIZE
comptime CENTER_Y = WORLD_H * H_CHUNK_SIZE

# world extents in blocks (player physics bounds)
comptime WORLD_BX = WORLD_W * CHUNK_SIZE
comptime WORLD_BY = WORLD_H * CHUNK_SIZE
comptime WORLD_BZ = WORLD_D * CHUNK_SIZE

# camera
comptime ASPECT_RATIO: Float64 = 1.7777777777777777  # 1600 / 900
comptime FOV_DEG = 50
comptime V_FOV: Float64 = 0.8726646259971648  # glm.radians(50)
comptime H_FOV: Float64 = 1.3843406825850273  # 2*atan(tan(v/2)*aspect)
comptime NEAR: Float64 = 0.1
comptime FAR: Float64 = 2400.0  # world diagonal (1536*sqrt(2) ~= 2172) + margin
comptime PITCH_MAX: Float64 = 1.5533430342749532  # glm.radians(89)

# chunk render distance (blocks, center-to-center), matched to the chunk
# fog: chunk.frag (retuned for the extreme scale) fades terrain as
# 1 - exp2(-3e-6 * d^2) -- ~96% at 1400 and ~99.99% at the world diagonal
# (2172), so the whole island fits inside the fog envelope: the distance
# cull never pops visibly and the frustum test does the real work. The
# above-ground frame stays cheap because cave meshes are skipped entirely
# (see RENDER_DIST_CAVE). Lower VKE_RENDER_DIST on slow GPUs.
comptime RENDER_DIST_DEFAULT: Float64 = 2000.0

# render distance for cave-only chunks (blocks). Caves are sealed under an
# 8-block crust, so they are only drawn while the camera is itself below
# the crust -- and then only nearby: cave walls occlude everything past a
# few dozen blocks, so a short radius is visually lossless while bounding
# the worst-case underground frame.
comptime RENDER_DIST_CAVE: Float64 = 256.0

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

# terrain levels -- retuned for the 384-block-tall world (surface banding:
# the top voxel of each column is classified by its dithered height ry):
#   sand < 9 <= grass < 56 <= dirt < 72 <= stone < 180 <= snow
comptime SNOW_LVL = 180
comptime STONE_LVL = 72
comptime DIRT_LVL = 56
comptime GRASS_LVL = 9
comptime SAND_LVL = 8

# tree settings (trees grow on grass below DIRT_LVL only)
comptime TREE_PROBABILITY: Float64 = 0.02
comptime TREE_WIDTH = 4
comptime TREE_HEIGHT = 8
comptime TREE_H_WIDTH = TREE_WIDTH // 2
comptime TREE_H_HEIGHT = TREE_HEIGHT // 2

# water
comptime WATER_LINE: Float64 = 5.6
comptime WATER_AREA = 7680  # 5 * CHUNK_SIZE * WORLD_W (ocean to the horizon)

# cloud
comptime CLOUD_SCALE = 25
comptime CLOUD_HEIGHT = 448  # above the tallest terrain (384) + headroom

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
