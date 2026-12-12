# settings.mojo -- world/engine constants.
#
# INFINITE-WORLD UPDATE: the world is no longer a fixed 48 x 12 x 48 chunk
# grid built at startup. It is an endless, seed-driven procedural terrain
# streamed around the player:
#
#   * chunk columns (32 x 384 x 32 voxels) are generated on demand in a
#     LOAD_RADIUS_CHUNKS ring around the player and freed when they fall
#     out of range (see worldgrid.mojo / world.mojo);
#   * terrain shape is a function of world coordinates only -- no island
#     falloff, so walking forever keeps generating new continents, oceans,
#     mountain ranges and caves;
#   * the render distance is a runtime setting (ESC menu, 2..32 chunks)
#     and also drives the streaming radius.
#
# Vertical layout is unchanged: WORLD_H (12) chunks of 32^3 stack into a
# 384-block-tall column. Columns store voxel bytes only up to their local
# terrain max (see worldgrid.ChunkColumn.stored_chunks); air above is
# implicit, which cuts streaming memory roughly in half.
#
# CHUNK_SIZE must stay <= 63: the packed chunk vertex format stores local
# x/y/z in 6 bits each (shaders/chunk.vert), and face vertices pack x+1
# (== CHUNK_SIZE at the border). 32 keeps that comfortable and makes every
# chunk index computation a bit-shift.

# OpenGL settings (kept for parity; the Vulkan backend reports its own
# context info -- the window/depth/msaa setup is handled by shim/vk_shim.c)
comptime MAJOR_VER = 3
comptime MINOR_VER = 3
comptime DEPTH_SIZE = 24
comptime NUM_SAMPLES = 1  # antialiasing

# resolution: FALLBACK only -- used when the monitor query fails. At
# startup the shim sizes the window from the monitor (85% of the usable
# desktop height, locked to this 16:9 shape; see shim/sdl_shim.c), so
# the game's proportions are identical on every monitor and only the
# SIZE follows the display. VKE_WIN_W / VKE_WIN_H override explicitly.
comptime WIN_RES_W = 1600
comptime WIN_RES_H = 900

# world generation: default seed; override at launch with VKE_SEED=<int>
# so every run can explore a different random world.
comptime SEED_DEFAULT = 16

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

# world height (vertical chunks per column; columns are infinite in x/z)
comptime WORLD_H = 12
comptime WORLD_BY = WORLD_H * CHUNK_SIZE       # 384

# camera
comptime ASPECT_RATIO: Float64 = 1.7777777777777777  # 1600 / 900
comptime FOV_DEG = 50
comptime V_FOV: Float64 = 0.8726646259971648  # glm.radians(50)
comptime H_FOV: Float64 = 1.3843406825850273  # 2*atan(tan(v/2)*aspect)
comptime NEAR: Float64 = 0.1
comptime FAR: Float64 = 2400.0
comptime PITCH_MAX: Float64 = 1.5533430342749532  # glm.radians(89)

# ---- streaming / render distance (runtime setting, ESC menu) ----
# Render distance is measured in CHUNKS (32 blocks each), like Minecraft.
# The streaming generator loads columns out to render_dist + LOAD_MARGIN
# so chunk meshes always have their full 8-neighborhood of voxel data,
# and frees columns beyond that plus one extra hysteresis ring.
comptime RENDER_DIST_CHUNKS_DEFAULT = 12
comptime RENDER_DIST_CHUNKS_MIN = 2
comptime RENDER_DIST_CHUNKS_MAX = 32
comptime LOAD_MARGIN_CHUNKS = 2
comptime UNLOAD_MARGIN_CHUNKS = 1              # extra hysteresis ring

# ---- "half rendering": fade margin past the render-distance cutoff -----
# The draw edge used to sit exactly at the mesh edge, so terrain blinked
# in and out at the render-distance cutoff (very visible at high render
# distances). Instead, meshes exist and are DRAWN a few rings PAST the
# cutoff, translucent: a chunk's per-draw alpha slides 1 -> 0 across
# FADE_BLOCKS past the cutoff (blended against the sky), while the fog
# reaches full opacity at the far end of that band. Moving terrain now
# materialises/dissolves gradually, and the extra rings act as mesh
# hysteresis: normal walking can no longer make the fog wall dip.
comptime MESH_MARGIN_CHUNKS = 3
comptime FADE_BLOCKS: Float64 = Float64(MESH_MARGIN_CHUNKS * CHUNK_SIZE)  # 96
comptime DRAW_SLACK_BLOCKS: Float64 = 48.0     # cull radius beyond the band
# synchronous startup preload cap: the spawn area is meshed up to this
# many rings (render distance + 1 for the fade anchor, CAPPED so a high
# render distance does not freeze startup for tens of seconds building
# thousands of meshes; the background streaming budgets fill the rest
# while the fog opens smoothly behind the growing frontier)
comptime PRELOAD_MESH_RINGS = 12
# per-frame time budgets (milliseconds) for background streaming
comptime GEN_BUDGET_MS: Float64 = 4.0
comptime MESH_BUDGET_MS: Float64 = 4.0
comptime UNLOAD_PER_FRAME = 6                  # max columns freed per frame

# render distance for cave-only chunks (blocks). Caves are sealed under an
# 8-block crust, so they are only drawn while the camera is itself below
# the crust -- and then only nearby: cave walls occlude everything past a
# few dozen blocks, so a short radius is visually lossless while bounding
# the worst-case underground frame.
comptime RENDER_DIST_CAVE: Float64 = 256.0

# player
comptime PLAYER_SPEED = 0.005
comptime PLAYER_ROT_SPEED = 0.003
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

# terrain levels -- unchanged (surface banding: the top voxel of each
# column is classified by its dithered height ry):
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
comptime WATER_AREA = 7680  # water quad span in blocks (follows the camera)

# cloud
comptime CLOUD_SCALE = 25               # blocks per cloud cell
comptime CLOUD_HEIGHT = 448             # above the tallest terrain (384)
comptime CLOUD_GRID = 1536              # noise cells per side of the layer
comptime CLOUD_REBUILD_DIST = 8000      # rebuild layer when the player
                                        # strays this far from its center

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
