# Minecraft (Mojo + Vulkan)

A 1:1 translation of [StanislavPetrovV/Minecraft](https://github.com/StanislavPetrovV/Minecraft)
("Voxel Engine (like Minecraft) in Python and OpenGL") into the
[Mojo](https://mojolang.org) language, with the OpenGL rendering backend
(moderngl) replaced by a Vulkan backend — **now an infinite, streamed,
procedurally generated world** (see the next section).

Controls: **WASD + mouse + SPACE (jump)** in the default walk mode,
which now runs **Minecraft's actual Java Edition player physics 1:1**:
fixed 20 TPS ticks with the vanilla constants — walk 4.317 blocks/s,
sprint 5.612, sneak 1.295, jump apex 1.2522 blocks over 12 ticks — with
the camera interpolated between ticks for smooth rendering at any
frame rate. **Hold Left Ctrl (or double-tap W) to SPRINT**: +30%
speed, a forward boost on sprint-jumps and a 10% wider FOV; cancelled
by releasing W, sneaking, hitting a wall or entering water. **Hold
Left/Right Shift to SNEAK**: 30% input, a 1.5-block hitbox with a
crouched camera (1.27 eye height), and edge protection so you cannot
walk off block edges while crouching. Bodies of water are now
**swimmable** (Java water physics: sink slowly, hold SPACE to swim up,
push against a shore to hop out). **F** toggles the original free-fly
camera (**WASDQE** + mouse). Block interaction works like Minecraft:
**hold the LEFT mouse button to dig** the targeted block (each block
type has its own break time and grows a crack overlay), **press/hold
the RIGHT mouse button to place** the selected block against the face
you are looking at (holding auto-places at Minecraft's 4 blocks/s),
and **keys 1-7 pick the block in hand** (the hotbar at the bottom of
the screen shows the selection). **F11 toggles fullscreen** (borderless
desktop) at any time, like Minecraft. **ESC opens the settings menu**
(render-distance slider **2..64 chunks**, GUI-scale slider, a Window
row with WINDOWED / MAXIMIZED / FULLSCREEN buttons, RESUME and EXIT
GAME) and pauses the player; quitting happens through the menu's EXIT
GAME button or the window close button — ESC no longer quits the game.

```
Python + moderngl + pygame + numba + PyGLM + opensimplex
                        |
                  (this port)
                        v
Mojo + Vulkan + SDL2  (all game logic in Mojo; a thin C shim performs the
                       raw Vulkan/SDL calls via dlopen, driven from Mojo
                       through Mojo 1.0's std.ffi external_call FFI)
```

## Eleventh pass: water at 90%, continuous hold-space jumping, slimmer selection outline

User request: *"Change the water height to be 90% of a block. Also
allow for repeated jumping while holding down the jump key. Change the
block outline to be less blocky and bold."*

* **Water at 90% (`src/settings.mojo`).** `WATER_LINE` moves from
  69.95 to **69.90** — the ocean surface now sits at 90% of the top
  water block's height (block 69 spans y 69.0..70.0), between the
  original 60% and v6-v7's 95%. The single constant drives the render
  plane (the `Globals.params.x` uniform), the swim physics (`body_in_water`
  / `water_column_floor`) and the terrain generator, so the whole
  pipeline moved together. Verified: the headless water harness
  (`tools/phys_water_test.mojo`) passes at sea level 69.9 (sink, swim
  up, surface bobbing), and a pixel A/B of the same coastal view
  before/after shows exactly one change — the near-shore waterline
  pulled back down the beach (whole pixel strips that were water at
  69.95 are exposed sand at 69.90), while sky, fog and terrain are
  byte-identical.
* **Continuous hold-space jumping (`src/player.mojo`).** The jump
  cooldown (jumpTicks/noJumpTicks = 10) now counts down **every tick**,
  exactly like vanilla `LivingEntity`, instead of only while grounded.
  The 10-tick cooldown is shorter than the 12-tick airtime, so with
  SPACE held it has always expired by landing and the next jump fires
  the instant you touch the ground — the classic continuous hop rhythm
  (v7 froze the countdown mid-air, which wedged a 10-tick ground pause
  between hops; holding SPACE read as "jump once, then wait").
  Verified in-game on the shipped binary (VKEY injection + per-frame
  trace): **97 hops in 59.9 s = one hop every 0.599 s = 11.97 ticks**
  (target 12.0), jump apex exactly **1.2522 blocks**, longest grounded
  stretch a single sample (no stall) — matching `tools/mc_phys_sim.py`
  tick for tick.
* **Slimmer selection outline (`src/settings.mojo`).** The v7 on-texture
  frame (12 triangle bars straddling the block edges) read as chunky
  and over-bold: the bar cross-section drops from **0.05 to 0.02
  blocks (40%)**. The frame still reads as a black border drawn ON the
  block's own texture (nothing floats above the surface, buried edges
  stay depth-occluded), but at close range it is a crisp ~4-5 px border
  instead of v7's ~12 px slab, and the corner pads where three bars
  meet no longer read as blocky. Verified by a same-camera pixel A/B:
  the new outline is a strict subset of v7's — 3,788 black pixels
  slimmed off, **zero** new black pixels (perfectly concentric shrink,
  48.6% of v7's black-pixel count), and a VLM screenshot review
  confirms the outline is present, ~4 px thick, on the texture, with
  no other change in the scene.

Regression: VKE_STREAM_TEST (all 25 checks) passes unchanged; the
water harness passes; the jump trace matches the published constants
(walk/sprint/sneak speeds and the sprint mechanics themselves are
untouched).

## Tenth pass: 1:1 Minecraft physics, sprint & sneak, bold on-texture selection outline, crisp pixel-art textures

User request: *"The block selection boundary is still not very
noticeable. Make the outline a bit bolder. Also change it so that it is
overlayed on top of the texture instead of floating a few pixels
above. Also change the texture filter to 'nearest' as it were to
eliminate blurred textures and maintain a crisp pixel art style. The
player physics is slightly over the top. Make a 1:1 implementation of
Minecraft's player physics. Also implement sprinting and crouching."*

* **1:1 player physics (`src/player.mojo`, `src/settings.mojo`).** The
  v6 momentum model (48 blocks/s² ground acceleration, 5 blocks/s top
  speed — tuned by feel) is replaced by a faithful port of Java
  Edition's movement: physics run in **fixed 50 ms ticks (20 TPS)**
  exactly like the real game, in per-tick units, and the renderer
  **interpolates the camera between the last two tick positions** so
  motion stays smooth at any frame rate while the simulation is
  frame-rate independent. The tick order mirrors
  `LivingEntity.travel`: accelerate (moveFlying, with the diagonal
  normalization) → move (Entity.move's 0.98 horizontal scale) →
  gravity (0.08/tick) + vertical drag (0.98) → horizontal drag
  (slipperiness 0.6 × 0.91 = 0.546 on ground, 0.91 in air). Verified
  against the published values by simulation
  (`tools/mc_phys_sim.py`): **walk 4.317 blocks/s, sprint 5.612,
  sneak 1.295, jump apex 1.2522 blocks over 12 ticks** — all exact
  matches to the Minecraft Wiki. jumpTicks = 10 reproduces the
  hold-space hopping rhythm.
* **Sprinting.** Hold **Left Ctrl** or **double-tap W** (350 ms
  window, both like vanilla): +30% acceleration, a 0.2 forward boost
  on sprint-jumps, and the **sprint FOV effect** — the view widens
  10% (eased 0.5/tick like the fovModifier lerp; the cull frustum
  follows the projection so nothing pops at the edges). Sprinting
  cancels on releasing W, sneaking, hitting a wall or entering
  water, exactly like Java Edition.
* **Sneaking.** Hold **Left/Right Shift**: input scales to 30%, the
  hitbox shrinks to 1.5 blocks, the camera lowers to 1.27 eyes
  (animated 0.5/tick), standing up is refused under a low ceiling,
  and **maybeBackOffFromEdge** is ported: while crouched on the
  ground the movement is backed off in 0.05 steps until support is
  found within 0.6 below, so you cannot walk off block edges.
* **Swimming.** The water plane is now a volume the player can
  actually swim in, with the Java constants (accel 0.02, drag 0.8,
  gravity 0.02, +0.04/tick while holding SPACE, and the 0.3 auto-hop
  when pushing against a shore). A sealed cave under the ocean floor
  correctly stays dry (the column's water floor is the seabed above
  it), matching what is rendered.
* **Bold, on-texture selection outline
  (`src/meshes/cube_mesh.mojo`, `shaders/voxel_marker.vert`,
  `src/world_objects/voxel_marker.mojo`).** The 1-px/2-px wireframe
  is replaced by a **frame of 12 thin triangle bars**, one centered
  on each cube edge: each bar straddles the block surface, so the
  outline covers the outermost strip of the block's **own texture**
  — it reads as a bold border drawn on the face instead of a hairline
  floating a few pixels above it. Edges buried against solid
  neighbors stay depth-occluded (the Minecraft rule). The three bar
  families carry slightly different cross-sections so no two bars
  ever share an exposed face plane (coplanar faces would z-fight),
  and — unlike the v6 wide line — triangle bars render identically
  on every GPU (lineWidth > 1 needs the optional Vulkan `wideLines`
  feature, which not every device provides). The dig crack overlay
  was likewise pulled flush onto the block faces (0.2% instead of 2%
  inflation).
* **Crisp pixel-art textures (`tools/pixelate_atlas.py`).** The
  texture sampler was already NEAREST/NEAREST with maxLod=0 (no
  sampling blur was possible) — the blur was in the shipped ART:
  smooth 128×128 photographic tiles. Each tile is now box-filtered
  down to **16×16 texels** (Minecraft's native resolution), quantized
  to a small median-cut palette and magnified back with NEAREST:
  every block face now renders as hard-edged pixel art at any
  distance (per-tile unique colors dropped from ~900–3000 to ~12;
  gradient coverage from 61% of pixel pairs to texel edges only).

## Ninth pass: movement momentum, 64-chunk render distance, streaming perf rework

User request: *"make the block outline a bit more obvious; add player
physics so movement isn't instantaneous; analyse the codebase
thoroughly and implement performance improvements to keep 100+ FPS at
the highest render distance, and attempt 64 chunks while keeping 60+
FPS; set the water height to ~95% of the top block."* Measured on the
headless harness + Xvfb/lavapipe A/B runs (before -> after, same seed,
same view, fully streamed):

| metric (rd=12, steady state)          | before | after |
|---------------------------------------|--------|-------|
| streaming scan cost per frame (`world` phase) | 1.70 ms | **0.002 ms** |
| draw calls per frame                  | 381    | **219** |
| software-rasterized frame (lavapipe)  | 3.0 fps | **5.6 fps** |
| column voxel memory                   | 576 KiB (fixed) | **~160 KiB (terrain-sized)** |

What changed (see `REFACTORING.md` for the full analysis):

* **Incremental streaming frontiers.** The three streaming scans
  (generate / mesh / cave-remesh) re-walked EVERY Chebyshev ring around
  the camera every frame — at 64 chunks that is ~19,000 columns x 3
  scans = ~55,000 hash probes per frame just to discover there is
  nothing to do. Each scan now caches the largest fully-done radius
  (`gen_done_r` / `mesh_done_r` / `cave_done_r`) and only walks the
  first possibly-incomplete ring outward; camera chunk crossings shrink
  the caches by the move distance (an invariant: a column at new ring r
  was at old ring <= r + move), and a render-distance change resets
  them. The unload scan only re-runs when the camera actually crossed
  a chunk boundary or the render distance changed.
* **Cave-mesh gating.** Cave faces are only ever drawn while the
  camera is underground and within 256 blocks, so meshing them for the
  far field spent ~80% of all vertex memory on invisible geometry (at
  64 chunks: ~6.4 GB of vertex buffers). Columns beyond a 12-chunk
  radius of the camera are meshed surface-only; a background cave
  frontier remeshes them (within the streaming budget) when the camera
  approaches — long before it can be underground within the 8-chunk
  cave draw radius.
* **Fog-wall draw cull.** The fog is fully opaque at the render
  distance cutoff, but the "half-render" fade band behind it was still
  drawn (translucent, invisible). Chunk draws whose nearest bounding
  box point lies past the fog end are skipped outright — ~43% fewer
  draw calls at rd=12 and correspondingly less raster work.
* **Render-loop bitmasks.** Each column now carries `surf_mask` /
  `cave_mask` bitmaps of the vertical chunks that actually have mesh
  data; the per-frame render loop iterates only the set bits (de Bruijn
  lowest-set-bit) instead of probing all 18 records of all ~19k columns
  (~347k rec_render calls/frame -> the ones that can draw).
* **Terrain-sized column memory.** A column used to allocate the full
  576 KiB (18 vertical chunks) and zero it; a typical column's terrain
  only spans ~4-6 chunks. The voxel buffer is now allocated to the
  column's measured terrain maximum (~160 KiB average; `grow_column`
  still extends it when the player builds above the headroom). At 64
  chunks this is the difference between 11 GB and ~3 GB of streaming
  memory — and generation is ~13% faster (less zeroing).
* **Frame-time-aware streaming budgets.** The gen/mesh per-frame
  budgets were a fixed 4+4 ms — 80% of a 100 FPS frame on their own
  while streaming. They now scale with the measured last-frame time
  (30% share, clamped to [1.2, 4.5] ms, split 40/60 gen/mesh), so
  streaming backs off when frames are slow and uses idle time when
  they are fast.
* **64-chunk render distance.** The slider now goes to 64 chunks
  (2048 blocks; Minecraft itself caps at 32). Full 64-chunk streaming
  needs ~4.6 GB RAM (vs ~3.8 GB for the OLD code at just 32 chunks —
  twice the view distance in comparable memory) and fills in ~75 s of
  background streaming behind the fog. `VKE_FPS_LOG=1` prints the
  measured FPS to stderr; the window title always shows it.
* **Selection outline: 2 px.** The block outline is now drawn with
  `lineWidth = 2` (the Vulkan `wideLines` feature, enabled when the
  device reports it — nearly universal on desktop GPUs; unsupported
  devices keep a crisp 1 px line). Still thin, still pure black, still
  depth-occluded against solid neighbours — just visible.
* **Water at 95%.** The water surface sits at `WATER_LINE =
  69.95` — 95% of the top water block's height (block 69 spans y
  69.0-70.0) instead of the previous 60% — so the ocean fills the top
  block almost fully, like Minecraft.

## Random worlds, taller mountains, real depth + Minecraft block mechanics

This update changes four things about how worlds and block interaction
behave:

* **A different random world on every launch.** With no `VKE_SEED` set,
  the game now draws a fresh seed from `/dev/urandom` (falling back to a
time/clock/pid mix run through splitmix64 — `vke_seed_random` in
  `shim/sdl_shim.c`) instead of reusing the fixed default seed 16, so
  every game instance explores a new world. The seed is printed at
  startup; `VKE_SEED=<int>` reproduces any world you liked.
* **Taller mountains (no flat-topped mesas).** The world grew from 384
  to **576 blocks tall** (18 vertical chunks). The old generator clamped
  terrain at y=372, so sharp alpine ridgelines ran into the ceiling and
  came out as flat mesa tops. The clamp is now y=560 while the natural
  ridge amplitudes top out around y~540 — peaks keep their natural shape
  all the way up.
* **Real depth below the surface.** The whole terrain band is lifted by
  64 blocks (`TERRAIN_Y_SHIFT`): sea level is now ~70 (ocean floor ~67)
  and every column carries 60+ blocks of deep, cave-riddled stone under
  the surface down to the **unbreakable bedrock floor at y=0** (like
  Minecraft — hold LMB on it all day, it never cracks or pops).
* **Minecraft-style digging and placing** (`world.update_interaction`):
  * **LMB hold-to-dig** with per-block break times — sand/dirt 0.75 s,
    grass 0.9 s, snow 0.25 s, leaves 0.35 s, wood 3.0 s, stone 2.25 s
    (Minecraft's bare-hand times for the soft blocks; stone uses the
    "basic pickaxe" time since this game has no tools). A **crack
    overlay** (new `shaders/crack.vert/frag` + pipeline) grows on the
    block through 10 destroy stages, like Minecraft's destroy_stage
    textures. Moving the aim to another block or releasing the button
    resets the progress, exactly like Minecraft; after a block pops,
    holding continues into the next one.
  * **RMB place** against the targeted face, with hold-to-auto-place at
    Minecraft's 4 blocks/second; a placement that would intersect the
    player's own body is refused (Minecraft will not entomb you).
  * **Hotbar**: keys 1-7 select the block to place (sand, grass, dirt,
    stone, snow, leaves, wood); an always-on HUD at the bottom of the
    screen shows the 7 slots, the selection and a dig progress bar.
  * The selection outline always sits on the block under the crosshair
    (red frame, `voxel_marker`), with the crack overlay layered on top
    while digging.

## Infinite world update (streamed terrain + settings menu)

The previous iteration generated a finite 1536 x 384 x 1536 island at
startup. This build replaces it with an **endless procedurally generated
world that streams around the player**, plus an **ESC settings menu**:

* **No world edge.** The radial island falloff is replaced by a
  low-frequency continent/ocean mask (~1.6 km wavelength): walking any
  direction crosses endless coastlines, continents, mountain ranges
  (ridgelines up to ~y=480+, natural peaks — never clamped flat; snow
  caps above y=244), rivers and cave systems. Terrain
  height is a pure function of (seed, x, z), so the world is identical
  no matter when a chunk is generated.
* **Per-column determinism.** The old generator consumed one global RNG
  stream in build order — wrong for on-demand generation. Every chunk
  column now derives its own RNG seed from (SEED, cx, cz) via splitmix64,
  so biome dither and tree placement are reproducible; verified by the
  headless stream test (a column is unloaded, regenerated and compared
  byte-for-byte).
* **Streamed voxel storage** (`src/worldgrid.mojo`). The flat 905M-voxel
  world array is gone. Chunk columns (32 x 576 x 32) live in a pool
  addressed by an open-addressing (cx, cz) hash table; each column
  stores voxel bytes only up to its local terrain maximum (air above is
  implicit, and player builds above the stored range grow the
  allocation). Column buffers are explicitly zeroed (malloc reuse would
  otherwise surface stale bytes as phantom blocks).
* **Streaming world loop** (`src/world.mojo`). Every frame, columns are
  generated nearest-ring-first out to `mesh radius + 2` chunks (mesh
  radius = render distance + 3, see the half-render band below) under
  a ~4 ms budget, chunk meshes are built out to the mesh radius once
  their full 8-neighborhood exists (another ~4 ms budget), and columns
  beyond a hysteresis ring are freed (meshes + voxel buffers). Walking
  never outruns the loader; memory stays bounded (the headless walk
  test crosses 1,560 blocks in 260 frames and keeps ~760 live columns).
  The synchronous spawn preload is capped (`PRELOAD_MESH_RINGS = 12`)
  so launching at a high render distance starts playing in ~1 s
  instead of freezing while thousands of meshes build; the background
  budgets then grow the frontier out while the fog opens smoothly.
* **Runtime render distance + frontier-following fog.** The render
  distance is a live setting (2..32 chunks, default 12,
  `VKE_RENDER_DIST=<chunks>` overrides; the ESC slider persists it):
  raising it starts loading the new rings, lowering it trims them.
  The fog envelope follows the world's MESHED frontier instead of a
  fixed distance: every frame the world reports the largest radius
  whose columns are all meshed (`World._built_radius`), capped at the
  end of the half-render band, and the fog reaches 100% opacity 2
  blocks before it (radial view-space distance via `length(view_pos)`
  in chunk.frag/water.frag). Chunk meshes can therefore only ever
  appear BEHIND the fully-opaque band — pop-in/pop-out is hidden at
  any render distance, including the transient while streaming catches
  up after raising the distance to 24..32 chunks or while moving
  fast. The fog end contracts instantly when the frontier dips (a new
  chunk must never be visible early) and expands at a capped 640
  blocks/s so the horizon opens up smoothly; the ramp covers ~25% of
  the end distance (capped at 256 blocks), Minecraft-style.
* **Half-render fade band (anti-popping).** The draw edge used to sit
  exactly at the mesh edge, so terrain blinked in and out at the
  render-distance cutoff — very visible at high render distances.
  Chunks are now meshed and DRAWN 3 rings PAST the cutoff,
  translucent: each chunk's per-draw alpha (push constant
  `misc.y` -> chunk.frag; the terrain pipeline is alpha-blended)
  slides 1 -> 0 across the 96 blocks past the cutoff, measured to the
  chunk's bounding box so the fade glides continuously as the player
  walks. Terrain past the cutoff is rendered "half" (a translucent
  silhouette against the sky) instead of absent, so it materialises
  and dissolves gradually — and the extra rings act as mesh
  hysteresis: ordinary walking can no longer make the frontier dip
  below the render distance, so the fog wall stops pulsing at the
  horizon on every chunk crossing.
* **ESC settings menu** (`src/ui.mojo`, `shaders/ui.vert/frag`). ESC
  pauses the player (movement + mouse look; the pointer is freed), dims
  the world and shows a panel with the render-distance slider (drag it,
  or click -/+), a GUI-scale slider, RESUME and EXIT GAME. It is a
  dedicated Vulkan pipeline: rect + text quads (pos2 + uv2 + rgba4
  vertices) baked into one dynamic vertex buffer, a monospace font atlas
  (assets/font_atlas.png, generated by `scripts/make_font_atlas.py` at
  descriptor binding 4), pixel-space NDC math via push constants, alpha
  blending and no depth interaction. Menu interactions: click + drag on
  the slider track sets the value, -/+ step the render distance by one
  chunk, the GUI Scale row rescales the whole menu live while dragged
  (the drag is anchored to the track geometry frozen at mousedown — the
  live panel resize moves the track under the cursor, so re-mapping
  through the current geometry would make the value fight the drag),
  RESUME resumes, EXIT GAME quits. **Both slider settings persist** to
  `options.txt` next to the game data (`render_distance`,
  `gui_scale`; `vke_config_read_int`/`vke_config_write_int` in
  `shim/vk_shim.c`) and are re-applied on the next launch, like
  Minecraft's options.txt.
* **Monitor-relative GUI scale, 16:9 game proportions.** The window
  is sized from the MONITOR at startup (85% of the usable desktop
  height, taskbar/panels excluded, but LOCKED to the game's original
  16:9 shape — `vke_pick_window_size` in `shim/sdl_shim.c`; the
  `[vke] window: WxH` line in the startup log confirms it), so the
  game's proportions are identical on every monitor and only the
  SIZE follows the display. (Sizing each axis independently from
  the desktop produced taskbar-shaped windows whose aspect followed
  the local panel layout and the view looked stretched.) When the
  compositor does not report a swapchain `currentExtent` (Wayland:
  it is often 0xFFFFFFFF), the shim falls back to the window's own
  Vulkan drawable size (`SDL_Vulkan_GetDrawableSize`), NOT to
  `maxImageExtent` — the full-monitor image the compositor would
  stretch into the smaller window. The menu layout is scaled by
  `min(fb_w/1450, fb_h/820) * <GUI-scale multiplier>` (clamped so
  the panel always fits the framebuffer), so the menu keeps the same
  proportion of the screen on any monitor, HiDPI desktop included.
  The swapchain extent is re-polled every frame (`UIState.refresh_size`),
  so a recreated swapchain (window moved to a different-DPI monitor,
  resized) re-lays the menu out immediately rather than drawing it
  scaled-down and pinned to the top-left. The camera projection and the
  cull frustum are likewise rebuilt from the real framebuffer aspect
  every frame (`Camera.set_aspect`) — a stale aspect both stretches
  the world and pops chunks at the screen edges. Mouse positions
  arrive in SDL *window* coordinates and are mapped onto the
  framebuffer-space layout with the window/framebuffer ratio
  (`vke_window_size` in `shim/sdl_shim.c`), so clicks land on the
  buttons even when the two sizes differ. The GUI Scale slider
  (0.5x..3.0x, quantized to 0.05) is a multiplier on top of the
  monitor auto-scale and persists like the render distance;
  `VKE_UI_SCALE=<percent>` sets the startup default (100 = auto)
  when nothing has been saved yet.
  Troubleshooting: if the menu size does not react to the monitor, check
  the `[vke] window:` startup line — a value equal to `VKE_WIN_W/H`
  means explicit overrides are set in the environment and disable the
  monitor-relative sizing.
* **World that follows the player.** The water plane re-centers on the
  camera every frame (UVs derived from world coordinates, snapped to
  whole blocks — no texture swim), and the cloud layer rebuilds from
  world-space noise around the player when they stray >8 km (the pattern
  itself is world-fixed). Spawning searches outward from the origin for
  dry land via the noise height function, then refines the exact standing
  spot on the generated terrain (tree canopies rejected).
* **Verification.** `VKE_BENCH=1` builds a finite region of the infinite
  world headlessly (generation/meshing timings, height/ocean/snow stats,
  draw-load bounds; `VKE_BENCH_R=<chunks>` sets the region radius).
  `VKE_STREAM_TEST=1` runs a full headless integration test of the
  streaming pipeline: spawn loading, voxel lookups vs `get_height`,
  regeneration determinism, a 260-frame streaming walk with unload
  accounting, and ray-cast voxel edits + Minecraft dig/place rules — prints PASS/FAIL per check.
  The visual checks (menu layout, terrain, water/clouds, ESC open/close,
  slider + RESUME + EXIT interactions) were captured under Xvfb +
  lavapipe using the `VKE_SNAP` + `VKE_AUTO_*` hooks below.

## Extreme-scale world update (previous iteration, generator design notes)

The original translation kept the Python game's 960 x 96 x 960 world
(800 chunks of 48^3, island terrain capped at ~96 blocks). That build
stretched the playable volume **~10x** and redesigned the generator around
it (the 1:1 port is preserved in git history; the fixed grid itself has
since been replaced by the streamed infinite world above — this section
documents the generator/mesher design that carried over):

|                        | before            | now                              |
|------------------------|-------------------|----------------------------------|
| chunk size             | 48^3              | 32^3 (power-of-two: // and % become shifts/masks) |
| chunk grid             | 20 x 2 x 20       | 48 x 12 x 48                     |
| world size             | 960 x 96 x 960    | **1536 x 384 x 1536** (906M voxels) |
| voxel storage          | 88 MB             | ~864 MiB flat byte array         |
| max terrain height     | ~96               | **372** (ridged alpine ranges, snow above y=180) |
| chunk meshes           | 800               | 5,743 non-empty (~95M vertices, ~363 MiB) |
| world build time       | —                 | ~1.1 s terrain + ~0.6 s meshing (single core) |

Terrain shape (`src/terrain_gen.mojo`): domain-warped continental noise,
a mountain-mass mask, two sharpened ridged octaves (up to 260 + 95 blocks
of ridgeline), a river/valley carve network and a radial island falloff
into an ocean floor — tuned against a Python prototype (seed 16: ~27%
ocean, mean height ~45, ~9% of the island above y=120, ~4% snow-capped).
Caves are one squashed OpenSimplex field sampled on a step-4 lattice and
trilinearly interpolated (~1/100 of the noise3 calls of a per-voxel
field), sealed under an 8-block crust so they never breach the surface.
Trees span vertical chunk boundaries correctly.

Keeping it smooth and playable at that scale:

* **Column-major generation** — each 32x32 chunk column (384 tall) is
  generated in one pass sharing the height field and the cave lattice.
* **Padded-neighborhood mesher** (`src/meshes/chunk_mesh_builder.mojo`) —
  each chunk's 34^3 neighborhood is copied once and all neighbor/AO taps
  become flat array reads (no divisions, no cross-chunk math). It was
  verified **bit-identical** to the 1:1-ported mesher over the whole
  world (sorted vertex multisets of every non-empty chunk; the two
  meshers visit voxels in a different order, which is irrelevant to
  rendering). The equivalence tool from that verification targeted the
  pre-streaming fixed world and was removed with it; the live regression
  harness is `VKE_STREAM_TEST=1` (see REFACTORING.md).
* **Surface/cave mesh split** — every chunk emits TWO vertex streams:
  the *surface* stream (faces whose air cell is at/above the carve
  ceiling — terrain skin, cliffs, canopies) and the *cave* stream
  (sealed cavern interiors). Cave streams are drawn only while the
  camera is itself below the carve ceiling (one `get_height` call per
  frame decides), and then only within a short radius — cave walls
  occlude everything past a few dozen blocks anyway. Above ground this
  removes ~2/3 of all vertices (60M of 95M) with zero visual
  difference; player-dug pockets above the crust stay in the surface
  stream so digging always shows solid hole walls.
* **Mesh memory arena** (`shim/vk_shim.c`) — one `vkAllocateMemory` per
  mesh hits the `maxMemoryAllocationCount` device limit (commonly 4096)
  with thousands of chunk meshes. All vertex buffers are sub-allocated
  from 64 MiB HOST_VISIBLE blocks with a first-fit free list (edits
  recycle regions), a few allocations total.
* **Race-free uniform updates** (`shim/vk_shim.c`) — the globals UBO
  (m_proj / m_view / u_time) is HOST_VISIBLE memory read by every draw.
  The original port wrote it from the game loop *before* the frame
  fence wait; on real GPUs that write can land while the previous frame
  is still executing, so part of that frame renders with the old view
  and part with the new one — seen in game as parts of the world
  flickering in and out of existence while looking around (software
  rasterizers like lavapipe snapshot uniforms at record time, which is
  why headless testing never reproduced it). The shim now stages the
  write in `vke_globals_write()` and flushes it in `vke_begin_frame()`
  right after the fence wait, when the GPU is provably idle;
  `vke_mesh_replace()` likewise waits for the in-flight frame before
  touching live vertex memory during voxel edits.
* **Fog-matched culling (pop-in-proof)** — the terrain and water fog is
  a smoothstep START/END envelope recomputed from the render distance
  every frame: clear out to ~50% of the render distance, then a smooth
  fade that reaches **100% opacity before the mesh frontier**
  (END = render distance x chunk size - 2 blocks). The first unmeshed
  chunk always lies beyond that depth (proved for the 50-degree FOV),
  so chunks streaming in/out while moving are never visible popping —
  the previous exp2 curve capped at ~90% opacity at the frontier and
  let new chunks flicker in. The water plane alpha fades under the same
  envelope (0 at the fog end), keeping terrain and water synchronized.
  `VKE_RENDER_DIST=<chunks>` overrides the default render distance at
  startup; the ESC menu changes it live. Cave streams keep the short
  256-block radius while the camera is underground.
* **VKE_BENCH=1** builds a finite region of the world headlessly (no
  window, no GPU, no uploads; `VKE_BENCH_R=<chunks>` sets the region
  radius, default 32) and prints generation/meshing times,
  height/ocean/snow statistics, the surface/cave vertex split and
  draw-load upper bounds — the numbers above come from it.
* Above ground the whole frame is ~1.5-2k frustum-culled draw calls and
  ~10M vertices at render distance 12-16; it runs interactively even on
  lavapipe (the software rasterizer). Chunk edits rebuild exactly the
  owning chunk (resolved through the streamed grid) plus boundary
  neighbors, in ~1 ms.

## Why a C shim?

Vulkan and SDL2 are C libraries. Mojo's `std.ffi` can call C directly, but
Vulkan's API is ~70 functions built around ~50 C structs whose ABI layout
Mojo cannot guarantee. The port therefore keeps the same layering the
original had: the original's game logic was Python calling into C (moderngl
+ pygame); here the game logic is Mojo calling into C (`shim/`). Everything
above the shim — terrain generation, noise, meshing, ray casting, camera,
frustum culling, the whole game loop — is pure Mojo.

## Build & run (Linux)

```bash
./build.sh          # auto-installs missing build deps, then: shaders ->
                    # SPIR-V, C shim objects, mojo build
./build/minecraft   # launchable from any directory (see below)
```

The game resolves its data files (`shaders/spv/*.spv`, `assets/*.png`)
against the current directory first, then against the executable's
parent directory (`build/..`), then next to the executable itself — so
`./build/minecraft`, `cd build && ./minecraft`, an absolute path from
elsewhere, and double-click launches all work. Missing game data is a
loud error (console message + message box + exit), never a silent
clear-color-only window.

`./build.sh` bootstraps any missing *build* dependency itself — a C
compiler is the only thing it genuinely expects on the machine:

* Mojo 1.0+ (`pip install` of the PyPI wheel `mojo-compiler`)
* `libvulkan-dev` + `libsdl2-dev` (Vulkan/SDL2 headers)
* `glslang-tools` (glslangValidator) or `glslc` (shaderc)
* gcc or clang

How it installs them, in order:

1. the native package manager (apt-get / dnf / pacman / zypper / apk) when
   the script runs as root or has passwordless sudo;
2. otherwise a *root-less* install under `deps/` (nothing touches the
   system): Debian/Ubuntu `.deb`s are downloaded with `apt-get download`
   and extracted into `deps/sysroot` (headers passed to the compiler via
   `-I`, the extracted glslangValidator put on `PATH`), and the Mojo
   compiler comes from `pip install mojo-compiler` (active environment
   first, then `--user`, then `--break-system-packages`, then a private
   venv in `deps/venv`).

Everything downloaded is cached under `deps/` and reused, so re-running
the script only redoes the compiles. `SKIP_DEPS=1 ./build.sh` disables the
install attempts (offline machines); headers at custom paths can still be
injected with `EXTRA_CFLAGS="-I ..."`.

At runtime a Vulkan driver, `libvulkan.so.1` and `libSDL2-2.0.so.0` are
needed (the game dlopens them; it links neither). Validation layers:
`VKE_VALIDATION=1 ./build/minecraft` enables the Khronos validation layer
with an error/warning callback.

## Project layout

| Original (Python)        | This port (Mojo)                | Notes |
|--------------------------|---------------------------------|-------|
| `main.py`                | `src/main.mojo`                 | `VoxelEngine` app + game loop |
| `settings.py`            | `src/settings.mojo`             | constants -> `comptime` values |
| —                        | `src/glm.mojo`                  | PyGLM replacement (vec3/ivec3/mat4, perspective/lookAt/translate, fract/sign/clamp/pymod) |
| —                        | `src/vk.mojo`                    | FFI bindings to the C shim (moderngl + pygame replacement) |
| `noise.py` (+ opensimplex internals) | `src/noise.mojo`     | OpenSimplex 0.4.4 ported bit-exact (see Fidelity) |
| `camera.py`              | `src/camera.mojo`               | Camera struct |
| `player.py`              | `src/player.mojo`               | `class Player(Camera)` -> composition (Mojo has no inheritance) |
| `frustum.py`             | `src/frustum.mojo`              | frustum culling (camera passed as vectors, no back-ref) |
| `terrain_gen.py`         | `src/terrain_gen.mojo`          | infinite continent/ocean terrain, caves, voxel ids, trees (per-column RNG) |
| —                        | `src/worldgrid.mojo`            | streamed chunk-column pool + (cx,cz) hash grid + voxel lookups |
| `textures.py`            | `src/textures.mojo`             | texture loads through the shim (incl. the menu font atlas) |
| `shader_program.py`      | `src/shader_program.mojo`       | 4 programs -> 5 Vulkan pipelines (chunk/marker/water/clouds/ui) + Globals UBO |
| `scene.py`               | `src/scene.mojo`                | world + marker + water + clouds + settings menu |
| `world.py`               | `src/world.mojo`                | streamed infinite world: load/mesh/unload rings, edits, bench |
| `voxel_handler.py`       | `src/voxel_handler.mojo`        | DDA ray cast over the streamed grid (edits applied in world.mojo) |
| `meshes/base_mesh.py`    | `src/meshes/base_mesh.mojo`     | VBO/VAO -> Vulkan vertex buffer |
| `meshes/chunk_mesh_builder.py` | `src/meshes/chunk_mesh_builder.mojo` | packed-uint32 meshing + AO (neighborhood-based) |
| `meshes/cloud_mesh.py`   | `src/meshes/cloud_mesh.mojo`    | cloud merge-meshing around a world cell center; set -> bitmap |
| `meshes/cube_mesh.py`    | `src/meshes/cube_mesh.mojo`      | voxel marker cube |
| `meshes/quad_mesh.py`    | `src/meshes/quad_mesh.mojo`      | water quad |
| `world_objects/chunk.py` | `src/world_objects/chunk.mojo`  | per-chunk render record (meshes, culling, draw) |
| `world_objects/clouds.py`| `src/world_objects/clouds.mojo`  | cloud layer that follows the player |
| `world_objects/voxel_marker.py` | `src/world_objects/voxel_marker.mojo` | |
| `world_objects/water.py` | `src/world_objects/water.mojo`   | water plane that follows the camera |
| —                        | `src/ui.mojo`                   | ESC settings menu (slider, buttons, text) |
| `shaders/*.vert/.frag`   | `shaders/*.vert/.frag`           | Vulkan GLSL 450 (incl. ui.vert/ui.frag) |
| `assets/*.png`           | `assets/*.png`                   | copied from the original + `font_atlas.png` (menu font, generated) |
| —                        | `scripts/make_font_atlas.py`     | regenerates the menu font atlas (PIL) |
| —                        | `shim/`                          | C backend: `vk_shim.c`, `sdl_shim.c`, `vk_loader.c/h`, `shim.h`, vendored `stb_image.h` |

## OpenGL -> Vulkan translation map

| Original (moderngl/OpenGL)                    | This port (Vulkan) |
|-----------------------------------------------|--------------------|
| `pg.display.set_mode(WIN_RES, OPENGL\|DOUBLEBUF)` + gl attrs | SDL2 window + `SDL_Vulkan_CreateSurface`; depth = D32 image (DEPTH_SIZE 24 requested in the original) |
| `mgl.create_context()`                        | `vke_init`: instance + physical/logical device + swapchain |
| `ctx.program(vertex_shader, fragment_shader)` | `vke_pipeline_create(name, ...)`: 4 graphics pipelines from SPIR-V (`glslc`/`glslangValidator` at build time) |
| `program['m_proj'/'m_view'/...].write(v)`     | one shared Globals UBO (std140, 160 B) written each frame: `m_proj`, `m_view`, `bg_color+center`, `params(water_line, water_area, cloud_scale, u_time)` |
| per-draw uniforms (`m_model`, `mode_id`)      | push constants (mat4 `m_model` + vec4 `misc`) |
| `ctx.buffer(data)` + `vertex_array(...)`      | host-visible Vulkan vertex buffers (`vke_mesh_create/replace/draw`); the VAO's attribute layout moved into each pipeline's vertex input state |
| `ctx.texture_array(size, components=4, data)` | `VK_FORMAT_R8G8B8A8_UNORM` 2D-array image, layers stacked from the PNG rows (same math as the original: `num_layers = 3*h/w`) |
| `texture.build_mipmaps()`, `filter=(NEAREST, NEAREST)`, `anisotropy=32` | blit-chain mipmaps + sampler with NEAREST filters and `maxLod = 0` (GL `NEAREST` selects the base level exactly; mipmaps are generated for parity), anisotropy 32 when the device supports it |
| `pg.transform.flip(texture, flip_x=True)`      | the same horizontal flip before upload (in the shim) |
| `ctx.enable(DEPTH_TEST/CULL_FACE/BLEND)`; `ctx.disable(CULL_FACE)` for clouds/water | per-pipeline fixed state: all pipelines depth-tested; chunks/marker cull on, clouds/water cull off; clouds/water/marker blend on (chunks blend off — identical output since chunk alpha = 1) |
| `ctx.clear(color=BG_COLOR)` + scene render + `display.flip()` | render pass with the same clear color + submit/present (`vke_begin_renderpass` / `vke_end_frame`) |
| FPS in window caption (`set_caption`)         | shim updates the title every 0.5 s |

Shader translation details (`shaders/*.vert/.frag`):

* `#version 330 core` -> `#version 450`
* `gl_VertexID` -> `gl_VertexIndex`
* clip space: `glm.perspective` -> a Vulkan-native matrix (Y down, depth 0..1) built in `glm.mojo` (`mat4_perspective`), so the shaders keep computing `gl_Position = m_proj * m_view * ...` unchanged; pipelines declare `frontFace = CLOCKWISE` to compensate the winding flip
* individual uniforms -> the Globals UBO + push constants described above
* vertex formats: `"1u4"` stays one `uint32`; `"3u2"` (uint16 cloud positions) is fed as 3x `uint32`; `"2f2 3f2"` (half-floats) and `"2u1 3u1"` (uint8 water quad) are fed as `float32` attributes — same values, wider types

## Fidelity notes (verified / adapted)

**Terrain is identical.** The OpenSimplex port (`src/noise.mojo`) was
validated numerically against opensimplex 0.4.4: the seed-16 permutation
table (LCG in wrapping Int64) and noise values over a sample grid are
bit-identical. You can re-run the check yourself:
`python3 tools/verify_noise_port.py`. Heights, caves and biome banding
match the original run.

**Tree placement differs run-to-run — as in the original.** The original
called `random()` inside numba kernels (numba's RNG is not seeded
deterministically), so trees/jitter already vary per run there. This port
uses a deterministic xorshift64* RNG instead; the terrain is unaffected,
tree/surface jitter placement is deterministic here but not identical to
any particular Python run.

Other deliberate adaptations (all documented in code comments):

**Player collision physics was added (the biggest gameplay change).**
The original moved the camera straight through the world — no gravity,
no block collision. This port gives the player a Minecraft-style AABB
(0.6 wide, 1.8 tall, eye 1.62 above the feet) with per-axis swept
resolution against the voxel grid: gravity (32 blocks/s^2, terminal
velocity 50 b/s), jump (9 b/s, ~1.27-block apex — enough to climb
1-block steps), time-based walking speed (5 blocks/s — the original's
fly speed was frame-based), sub-stepped falls so a fast drop cannot
tunnel through voxels, and a spawn that resolves onto the terrain
surface instead of mid-air. Press **F** to fall back to the original
free-fly camera (Q/E = down/up there) — the state transfers seamlessly
in both directions. All of it lives in `src/player.mojo`.

Two defects in that physics were found by headless tracing and fixed:

* The spawn resolver only scanned the single center column, so the
  player could start with the AABB overlapping neighboring blocks one
  step higher — wedged from frame one (every jump instantly bonked the
  "ceiling", `on_ground` toggling every frame, and the wall clamps
  pinned the player in place). The spawn now ring-searches (up to 16
  blocks) for a column with two blocks of headroom whose AABB is
  collision-free and centers the body mid-cell (`x + 0.5, z + 0.5`) so
  the 0.6-wide box starts inside one column instead of straddling a
  block boundary.
* Per-axis movement had no threshold: yaw trig leaves ~1e-16 noise in
  the wish vector (`cos(-pi/2)`), which triggered collision clamping and
  silently dragged the player sideways against walls. Moves below 1e-9
  are now ignored.

* Python classes with cross-references became structs + explicit
  parameters (Mojo structs cannot hold cycles): `Player` *has a* `Camera`
  instead of *being* one; `Frustum` gets the camera vectors as arguments;
  `chunk.voxels` numpy views became `(world.voxels pointer, chunk_index)`
  pairs with identical memory layout.
* `numba @njit` wrappers are unnecessary (Mojo is compiled ahead of time).
* Python `int()` truncation, Python modulo (`%` always non-negative) and
  Python `//` floor division are replicated explicitly (`Int()`,
  `pymod()`, `//`), including in the mesh-builder's wrap-around indexing.
* The tree-mesh writer can index one voxel past a chunk edge in rare
  cases (the original would raise `IndexError` there; C/Mojo semantics
  just write into the neighboring chunk's segment — no crash).
* Camera yaw/pitch accumulate in Float64 instead of PyGLM's Float32
  (visually identical).
* `mgl.NEAREST` sampling behavior is reproduced with `maxLod = 0` (the
  original built mipmaps but its NEAREST filter never used them).
* `hash31()` in the original `chunk.vert` was dead code and is kept as
  dead code for parity; the unused `quad.*` shaders are also translated
  but no pipeline is built from them (same as the original, which never
  loaded them).
* The first physics frame after the world build reports a multi-second
  delta (the same `clock.tick()` spike the original had): the physics
  timestep is capped at 50 ms so the first fall cannot tunnel.

## What was compiled/validated where

**Everything below has now been compiled and run end-to-end** (Mojo 1.2.0
from PyPI, gcc 14, Vulkan headers 1.4.309, glslangValidator, SDL2 2.32):
shaders -> SPIR-V, the C shim with `-Wall -Wextra`, the full Mojo build
(`mojo build ... -Xlinker ... -lm`), and the game itself, running headless
(Xvfb + lavapipe software rasterizer) for minutes at a time, presenting
frames at a steady fps and rendering the terrain (verified via window
title / framebuffer screenshots). The run is also **Khronos-validation
clean**: with `VKE_VALIDATION=1` and `VK_LAYER_KHRONOS_validation` active,
the layer reports zero errors over minutes of gameplay.

* The C backend (`shim/*.c`) compiles cleanly with `-Wall -Wextra`
  against the real Vulkan-Headers and SDL2 headers, and links as a
  self-contained object (only libc/dl/libm symbols referenced; Vulkan and
  SDL2 are dlopen'ed at runtime).
* The OpenSimplex port is numerically validated: `python3
  tools/verify_noise_port.py` reports the seed-16 permutation table and
  noise2 values bit-identical to `opensimplex` 0.4.4.
* The Mojo sources target Mojo 1.x syntax: `def` (not the removed `fn`),
  `comptime`, `raises`, `mut self`/`mut arg` argument conventions
  (replacing the removed `inout`), `struct Foo(ImplicitlyCopyable)`,
  `std.ffi external_call` with `Pointer[T, MutUntrackedOrigin]` +
  `p[unsafe_offset=i]`, and `SIMD[DType.float32, 4]` for vec3 (Mojo 1.x
  requires power-of-two SIMD sizes, so the 4th lane is padded/unused).
* The GLSL translates to SPIR-V with `glslc`/`glslangValidator` without
  warnings.

## Mojo 1.2 build fixes (vs. the initial never-compiled state)

* `fn`/`inout` removed by the language -> `def` + `mut` repositioned
  before the parameter name; `raises` kept; `main() raises`.
* `String.as_c_string_slice()` is deprecated+mutating -> copy to a local
  `var` and use `as_c_string_span()` before `external_call`.
* Tuple return types spelled `Tuple[Int, Int]`.
* Structs that get copied (passed by value or stored into other structs)
  conform to `ImplicitlyCopyable`; the two structs holding a `List`
  (World/Scene) do not (List is not implicitly copyable) and don't need to.
* `List` element access is in-place in Mojo 1.x (`chunks[i].build_mesh()`
  mutates the stored element; `var c = chunks[i]` copies), so the
  voxel-edit paths were rewritten to direct element access.
* Mojo 1.x requires SIMD sizes to be powers of two: `Vec3`/`IVec3` became
  `SIMD[..., 4]` with an unused 4th lane (all math only reads lanes 0-2).

## Vulkan/backend fixes found by actually running it

* `vke_sdl_vk_extensions()` returned NULL when called before the count
  was populated -> order-independent init (SDL window creation no longer
  crashes).
* `vkAcquireNextImageKHR` was handed the frame fence *and* the submit
  signaled the same fence -> two pending signals on one fence is UB (it
  corrupted lavapipe's state and crashed rasterizer threads); the acquire
  now signals only the semaphore, the submit signals the fence.
* `VkDeviceQueueCreateInfo qinfos[2]` was uninitialized stack memory
  (garbage `pNext`/`flags`) -> zeroed before use.
* `vkCreateDebugUtilsMessengerEXT` was called before its function
  pointer was resolved (NULL call under `VKE_VALIDATION=1`) -> resolved
  inline right after instance creation.
* Sampler `maxAnisotropy` was hardcoded 32 (the original's moderngl
  request) without honoring the device limit -> clamped to
  `limits.maxSamplerAnisotropy` (lavapipe's is 16).
* The command buffer is begun in `vke_begin_frame()` (and `vkEndCommandBuffer`
  is skipped if no frame was begun), fixing the latent end-without-begin path.
* Game data (SPIR-V, textures) was opened relative to the current working
  directory only: launching the binary from anywhere else (double-click,
  `cd build && ./minecraft`) made every pipeline/texture load fail silently,
  leaving a window that showed only the clear color (on some drivers it
  segfaulted instead). Data files are now also resolved relative to the
  executable (`build/..`), missing data fails loudly (console + message box),
  and draws without a bound pipeline are skipped defensively.
* The shared sampler used CLAMP_TO_EDGE addressing while the original's
  moderngl textures defaulted to REPEAT — and `chunk.frag` relies on
  wrapping: it samples negative UVs (`uv.x/3 - min(face_id,2)/3`) to reach
  the side/bottom tiles of each texture-array layer. With clamping, 5 of
  6 faces per block sampled the layer's leftmost texel (flat color),
  i.e. "the texture is only on the top of the block". The sampler now
  uses REPEAT on all axes.
* `chunk.vert` outputs `voxel_id` at location 0 / `face_id` at location 1,
  but `chunk.frag` declared them crossed (`face_id` @0 / `voxel_id` @1).
  OpenGL links varyings by *name*, so the original GLSL order never
  mattered; SPIR-V links by *location*, so the two were silently swapped:
  the fragment shader selected the texture-array layer with the *face id*
  (top faces → layer 0 = fully transparent → black) and the tile offset
  with the *voxel id*. Every face sampled some other voxel's tile, which
  read as inverted/scrambled textures and black top faces. The frag
  declarations now match the vertex stage.
* The cloud mesh uploaded `count*4` bytes for `count` vertices of 3 x
  uint32 (12 bytes) each — only a third of the vertex array reached the
  GPU and the draw read past the buffer end, so no clouds (and UB on
  strict drivers). The upload now covers the whole array
  (`count*3*4` bytes).

## Third pass: collisions, selection marker, GPU samplers

Three user-reported defects, each reproduced headlessly before fixing:

* **The block-selection marker rendered garbage ("triangles instead of
  complete faces").** `src/meshes/cube_mesh.mojo` expanded the marker
  cube's vertex data with a single 3-component stride helper, but the
  *tex-coord* table is 2 components per vertex: the expansion read
  `tex_vertices[ind*3..ind*3+2]` and ran off the end of the 4x2 table,
  filling the marker's UVs with heap garbage. Every fragment then
  sampled `frame.png` at a (near-)corner texel — an opaque black border
  pixel — so the marker drew as random opaque red blobs and stray
  triangles instead of the thin frame outline (a separate 2-component
  expansion `get_data2` now feeds the UVs; geometry was never affected).
  Verified from a top-down view: the marker is a clean perspective cube
  outline — nested top/bottom face frames plus the connecting edges —
  exactly one block in size.
* **The player could walk through blocks (sometimes).** The per-axis
  AABB resolution clamped the box flush against the wall *without
  checking that the clamped position is itself collision-free*, and the
  landing clamp assumed headroom. In corner pits the X/Z clamps placed
  the box *inside* solid cells; from inside a block the next clamp
  (`floor(nx+HW)-HW-skin`) computed a face *past* the embedded cell and
  teleported the player straight through the wall. Three changes in
  `src/player.mojo`:
  * every axis step now ends on a verified collision-free position
    (free move -> guarded flush clamp -> keep the old free coordinate),
    and the fall-landing is only accepted when the landed box is free;
  * a startup depenetration eject (up to 4 blocks up) recovers any
    pre-existing overlap (a voxel placed into the player, bad spawn);
  * `PHYS_SKIN` grew from 1e-7 to 1e-4: the player position is stored in
    a Float32 vec3 (glm parity) and Float32 rounds ~6e-5 at world
    coordinates (up to 960), which *erased* the 1e-7 skin and let
    freshly-clamped coordinates round a few hundred-thousandths past the
    wall boundary — silently breaking the collision-free invariant every
    time the player hugged a wall (the direct cause of "sometimes").
  Regression: ~1800 frames of spinning + walking + jumping traced with
  `VKE_TRACE=1` — zero overlap warnings, ~140 blocks of terrain crossed
  from the island peak to the shore, terrain blocked and supported the
  player throughout.
* **Textures could look "the wrong way around" on real GPUs.** The Vulkan
  sampler enabled 32x anisotropic filtering (the original's moderngl
  request) on top of NEAREST/NEAREST filters. On real GPUs anisotropic
  footprints at grazing angles smear across the *neighboring tiles* of
  the 3-wide block atlas — grass tops pick up dirt/side texels, sides
  pick up green top texels. GL drivers never apply anisotropy with a
  NEAREST min filter, so the original never showed this; the sampler
  now disables anisotropy to match the original's crisp texel look
  (lavapipe ignores it either way, which is why the headless captures
  always looked correct).

Also fixed while verifying: `tools/raw2png.py` auto-detected the
RGBA/BGRA byte order from a *single* sky pixel — a cloud over that pixel
flipped the channel order and swapped red/blue in the converted PNG (the
lookdown captures where the sky is off-screen always misdetected).
Detection now scores the top 20 rows and a 4th argument (`rgba`/`bgra`)
forces the order.

## Fourth pass: inverted triangle facing ("textures display inwards")

User report: *"The textures are still wrong. I believe that the direction
of the faces are inverted, making the images display inwards."*

The user was right, and the hypothesis was provable without a GPU.
`tools/winding_check.py` projects every face of one voxel through both
pipelines with the game's real camera math:

* the original OpenGL stack: `glm.perspective` (m[5] = +f, NDC Y up),
  framebuffer measured bottom-up, `frontFace = CCW`;
* this port: `mat4_perspective` (m[5] = **-f**, Vulkan-native NDC Y down),
  framebuffer measured top-down, `frontFace = CLOCKWISE` (as shipped).

The result: in OpenGL every camera-facing **outside** face is FRONT, in the
ported setup the exact opposite — the OUTSIDE faces were culled and the
INSIDE faces were drawn. The chain of sign flips is:

1. the projection negates NDC Y (one orientation flip), and
2. the Vulkan viewport (positive height) maps NDC to a y-down framebuffer
   (a second orientation flip) —

two flips **cancel**: a quad emitted CCW-when-viewed-from-outside (the
original mesh layout) still appears CCW on the Vulkan screen, so the
pipeline must keep OpenGL's facing. The earlier note "Y-flipped
projection inverts winding: declare CW as front" double-counted the flip.
One-line fix in `shim/vk_shim.c`:

```c
rs.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE;   /* was CLOCKWISE */
```

What the inverted facing actually showed (all consistent with the user's
wording):

* every visible quad was seen **from behind** — each block face displayed
  the mirror image of its texture ("the images display inwards"); the
  grass fringe stayed at the top (the V axis is unaffected by a mirror),
  which is why earlier orientation checks passed while the handedness
  was still wrong;
* the terrain rendered as its own **inside-out shell**: near hills did not
  occlude far geometry (an "x-rayed" world), which a plain screenshot
  review reads as merely "hazy";
* the selection marker cube also rendered inside-out, which is what
  produced the earlier "shows triangles instead of complete faces"
  symptom after the UV fix had already cured the garbage coordinates.

Verification (all reproduced headlessly):

* **Numeric:** `tools/winding_check.py` — after the fix, the port's facing
  verdicts match OpenGL's for every face and camera position.
* **Glyph field test:** `tools/make_glyph_atlas.py` paints a big red "F"
  plus corner dots (blue = tile top-left, magenta = top-right) onto every
  grass tile; the atlas is flipped horizontally at upload (the original's
  `pg.transform.flip(flip_x=True)`, replicated in the shim). With the fix,
  vertical walls facing the camera show a **readable "F"** with the blue
  dot top-left — i.e. textures read correctly on all four side faces,
  exactly like the original (verified by vision sub-agents on in-game
  captures; before the fix they read mirrored). Horizontal top faces
  show the tile rotated 180°, which is *the original engine's own quirk*
  (`tools/face_appearance_sim.py` derives the expected corner->UV map
  for both pipelines and shows they agree bit-for-bit on every face;
  invisible with the real noise textures, only the glyph test exposes it).
* **Scene-level:** a before/after spawn-view pair — in the "before" frame
  the right-hand cliff is see-through with interior strata and cave voids
  visible; after the fix it is a solid, opaque wall (`screenshots/
  frame1_spawn.png` vs `screenshots/fixed_winding_textures.png`), and the
  style now matches the original game's reference screenshot (grass
  fringe on top of side faces, snow/stone/dirt/grass banding, cherry
  trees, sand, water).
* **Marker:** the selection cube renders as a complete perspective cube
  outline again (nested top-face frame + side edges), red in remove
  mode, one block in size (`screenshots/fixed_marker_wireframe.png`).
* **Collision re-run:** 300+ frames of injected W+SPACE walking/jumping
  with `VKE_TRACE=1` — the player walks, auto-jumps, is stopped by a
  cliff (position pinned against the wall), and `PHYS WARN` never fires
  (the AABB never overlaps terrain).

## Fifth pass: "half-removed" blocks (breaking a block left a visible ghost)

User report: *breaking a block only half removes it — the block stays
visible in the world, but it can no longer be targeted or collided
with.*

**Root cause** — `World.build_chunks` appended each `Chunk` to the
list in the `(x, y, z)` triple-loop order, while the voxel handler
resolves a voxel's owning chunk through the linear index formula
`chunk_index = cx + WORLD_W * cz + WORLD_AREA * cy`
(`get_voxel_id` / `get_chunk_index` — the same layout the world voxel
buffer uses). Those two orders disagree (e.g. grid chunk `(10, 0, 9)`
has `chunk_index 190` but was stored at list slot 409). So on a click:

* `remove_voxel` / `add_voxel` correctly cleared/wrote the voxel **data**
  (indexed through the world buffer — hence no collision/raycast
  interaction anymore),
* then called `chunks[chunk_index].build_mesh(...)` — which resolved to
  the **wrong chunk** (a different, usually empty one), so the chunk
  that actually contained the block kept its stale mesh: the ghost
  block stayed visible forever.

The original Python never had this: `World.build_chunks` there inserts
each chunk **at its index** (`self.chunks[chunk_index] = chunk`), and
the handler holds the chunk object itself.

**Fix** (`src/world.mojo`, `build_chunks` is now two-phase):

1. *Generate* the terrain in the original `(x, y, z)` order — the noise
   RNG stream is sequential (`rand01` is consumed in iteration order by
   `set_voxel_id`/`place_tree`), so the generated world (tree placement,
   block variation) is only identical to the original game if this
   loop order is preserved exactly;
2. *Assemble* the chunk list in `chunk_index` order (slot `i` = the
   chunk with `chunk_index == i`, via the inverse map
   `x = i % WORLD_W`, `z = (i // WORLD_W) % WORLD_D`,
   `y = i // WORLD_AREA`), restoring the original's
   slot == `chunk_index` invariant so every
   `chunks[chunk_index].build_mesh()` rebuilds the chunk that owns the
   voxel region.

**Verification** (headless, `VKE_CLICK` injection + `VKE_SNAP` dumps):
breaking a block now leaves a real 3D hole — interior gray-stone faces
with per-face shading replace the grass block, the red selection marker
re-targets the newly exposed block, and the terrain around the hole is
untouched (`screenshots/final_break_before.png` /
`final_break_after.png`); breaking three blocks in sequence digs a
diagonal tunnel with the marker following the ray; placing a block
(right-click switches to add-mode, left-click places) puts a textured
dirt block that renders correctly even when it lands right in front of
the camera. A related trap was found while verifying: the raw
`VKE_SNAP` dumps are always **BGRA** (the swapchain is
`B8G8R8A8_UNORM`), so `tools/raw2png.py` must be invoked with the
forced `bgra` argument for down-looking shots where no sky is visible
in the top rows (its sky-matching auto-detection defaults to RGBA and
will misorder channels, turning brown dirt into "navy" and the red
marker into "blue").

## Sixth pass: cross-hair, dig/place freeze, distant see-through holes

User report (three issues): *(1) block selection is buggy and
inconsistent — a cross-hair in the centre of the frame would fix it;*
*(2) after moving around the world for a bit, trying to break or place
a block freezes and then crashes the game; (3) at slightly further
distances some blocks are not rendered at all, or only partially
rendered, letting you see through the world.*

**1 — Cross-hair at the exact interaction point** (`src/ui.mojo`,
`build_hud`). The dig/place ray (`voxel_handler.ray_cast`) always
started at the camera and followed `cam.forward` — geometrically the
exact centre of the screen — but nothing marked that point, so aiming
was guesswork and targeting *felt* buggy. The HUD now draws a
Minecraft-style plus (white bars over a soft dark shadow) at the exact
framebuffer centre: the ray origin the interaction is calculated from.
Verified in pixels on a `VKE_SNAP` dump: an 8-px bright plus centred on
(640, 360) of a 1280x720 frame.

**2 — Freeze/crash when breaking or placing after moving around.**
This was a real deadlock, reproduced deterministically under the
lavapipe software rasterizer with the new `VKE_HOLD_LMB` injection
hook: the OLD build freezes at the exact moment a dig starts (2 trace
lines in 55 s, zero frames advancing), the fixed build digs at 50+ fps.
Root cause, in the C shim (`shim/vk_shim.c`):

* `vke_mesh_replace_unsync` (used by the HUD/menu meshes, which are
  rebuilt DURING command-buffer recording) hit its GROW path whenever
  the vertex buffer needed to become larger — and growing called
  `vkWaitForFences(frame_fence, UINT64_MAX)`. During recording the
  fence is in the RESET state (it was reset by `vke_begin_frame` and is
  only signaled by the upcoming `vkQueueSubmit`), so the wait can never
  return: **deadlock**. The trigger is exactly "hold LMB to break a
  block": the first frame of digging makes the HUD mesh grow (the dig
  progress bar appears), freezing the game mid-interaction.
* The same hazard existed whenever `vke_begin_frame` returned 0 after
  a swapchain out-of-date event (resize/minimize/alt-tab): the fence
  had been reset, no submit would ever signal it, and the next frame's
  wait — or the next mesh free/replace — blocked forever.
* `vke_mesh_free` waited on the fence unconditionally (same hazard).

Fixes: a single `wait_frame_if_in_flight()` helper waits only while a
frame is *provably* in flight (`g_gpu_busy`); `vke_begin_frame` resets
the fence only AFTER a successful image acquire (a skipped frame leaves
it signaled); swapchain recreation no longer `fatal()`s on a minimized
window — the game skips frames and retries; failed acquires/presents
recover on the next frame. As belt-and-braces the mesh vertex arena was
rewritten from one global first-fit free list (O(nodes) scan per
allocation, fragmentation-prone under streaming churn) to **O(1)
size-class buckets** (29 classes, 256 B .. 4 MiB; alloc = LIFO pop or
bump, free = push — and the class slack absorbs mesh growth without
buffer re-allocation), and the mesh table grew from 65,536 to 262,144
slots (at render distance 32 the streamed world holds ~35-45k mesh
handles; exhaustion made chunks silently stop rendering — holes).

**3 — See-through holes at slightly further distances.** Two causes:

* *Chunk-border faces misfiled into the cave stream*
  (`src/meshes/chunk_mesh_builder.mojo`, `_is_sky`). Border faces of a
  chunk have their AIR CELL in the *neighboring* column, but the
  surface/cave classification clamped that cell into the CENTER
  column's heightmap. On steep terrain across a chunk border a whole
  cliff face could be classified as "cave interior" — which is only
  drawn while the camera is underground — so above ground the face was
  simply missing: a see-through hole in the world at the border.
  `MeshNeighborhood` now carries the four edge-neighbor heightmaps and
  `_is_sky` classifies against the air cell's OWN column. Verified by
  an A/B `VKE_BENCH` on seed 12345 (radius 24): identical total vertex
  count, but 123,204 border faces change stream — the misfiled ones
  (both directions: real holes closed, hidden faces un-drawn).
* *The half-render fade band visible through.* Terrain past the
  render-distance cutoff was drawn translucent (the anti-pop fade) out
  to cutoff + 96 blocks, but the fog only reached full opacity at the
  END of that band — so at the cutoff you looked through half-faded
  terrain into the sky. `world.fog_cap_blocks()` now caps the fog at
  the CUTOFF itself (Minecraft-style horizon: fog fully opaque at the
  render distance; the fade band and the mesh-hysteresis rings hide
  entirely behind it, so chunk pop-in stays hidden and the fog wall
  still never pulses on chunk crossings).

Also added while diagnosing: `VKE_TRACE=3` per-phase frame timing
(events/player/world/interaction/pipes/render), `VKE_HOLD_LMB="from,to"`
deterministic hold-to-dig injection, and `VKE_ARENA_STATS=1` allocator
diagnostics — all env-gated, zero cost when off.

## Seventh pass: off-by-one targeting, mouse capture on resume

User report (two issues): *(1) the target calculation from the cross-hair
is consistently off by one or more blocks; (2) the mouse capture when
resuming the game from the ESC menu doesn't work.*

**1 — The ray hit the wrong voxel** (`src/voxel_handler.mojo`,
`ray_cast`). The DDA had two defects, both found by simulating the exact
algorithm against a floor-based reference Amanatides-Woo traversal over
20,000 randomized casts (522 mismatches before, 0 after):

* *The start cell truncated instead of flooring.* `Int(x1)` rounds
  toward zero, so at every NEGATIVE fractional eye coordinate the
  traversal began in the cell one step toward +x/+z — and since the
  boundary crossing distances were already floor-based (`fract` is
  `x - floor(x)`), the *entire walk* on that axis stayed shifted by one
  cell: every candidate cell was the cell NEXT TO the one the ray was
  actually in. Half of the infinite world (x < 0 or z < 0) targeted one
  block off — two negative axes = off diagonally ("one or more
  blocks"). `Int(floor(x1))` fixes it.
* *The loop guard skipped cells near the ray's end.* The old
  `while not (max_x > 1 and max_y > 1 and max_z > 1)` condition looks at
  the NEXT boundary crossings — but a cell that was ENTERED at t <= 1
  whose exit crossing already lay past `MAX_RAY_DIST` was never checked
  at all. Blocks up to about one voxel short of full reach could not be
  targeted. The loop now tracks the current cell's entry time
  (`t_enter`) and iterates while `t_enter <= 1.0` — the textbook
  Amanatides-Woo formulation. Also hardened: a zero-direction axis now
  pins its `max_*` to `BIG_T` (an exactly-integer origin with a zero
  component made `max = 0`, "stepping" in place with `Int(0)` and, on
  hit, a degenerate `(0,0,0)` face normal).

Both regressions are pinned in the stream test: standing at a negative
fractional position and looking straight down must select the block
directly under the eye, and a block whose entry is at ~5.8 of the 6-block
reach (exit at 6.8) must be targeted. The OLD code fails both checks on
this build's git-tracked state; the fixed code passes the full suite
(25 checks).

**2 — Resuming via the menu's RESUME button left the pointer free**
(`src/main.mojo`). The menu state and the SDL pointer mode were only kept
in sync on the ESC-key path: `ui.handle()` closes the menu directly when
the RESUME button is clicked, but nothing re-enabled SDL's relative
mouse mode — the game came back with the OS cursor visible and free, and
no mouse capture (look was dead until the menu was toggled again by
ESC). The loop now mirrors `ui.open` into `ui_menu_mode` and syncs the
shim (`vke_set_ui_mode`) from ONE place every frame, covering both the
ESC and the RESUME-button paths; after re-grabbing, one relative-delta
drain drops whatever SDL queued during the switch so the view cannot
snap. `vke_set_ui_mode` logs mode changes to stderr, which made the fix
directly observable in an Xvfb + lavapipe trace run
(`VKE_AUTO_ESC="30,90"` + `VKE_AUTO_CLICK=60` on the RESUME button:
mode `game -> menu -> game -> menu` at frames 30 / 60 / 90, 1,770
frames rendered with no crash).

## Eighth pass: see-through holes at distance, thin black selection box, maximize/fullscreen

User report (three issues): *(1) at large distances, some blocks have
missing faces leading to being able to see through the world; (2) the
selection box doesn't always show clearly, or at all on some edges of
blocks — and change the outline from bold red to a thin black one; (3)
add options to maximise and full-screen the game window.*

**1 — Caves were breaching cliff faces sideways** (`src/terrain_gen.mojo`).
Found with a purpose-built ground-truth audit (`VKE_SKY_AUDIT=1`, see
below): on some seeds the mesher had **453,478 faces** whose air cell is
reachable from the open sky filed into the **cave stream** — the vertex
stream that is intentionally *not drawn while the camera is above
ground* (the two-stream design assumes caves are sealed behind an
8-block crust so skipping them is visually lossless). The crust,
however, was sealed **vertically only**: a carved cave that ran into a
steep cliff — terrain height stepping 9+ blocks between neighboring
columns, e.g. across a ravine — opened *sideways* through the cliff
wall, and the entire cave interior behind that mouth was invisible
above ground: see-through holes in mountainsides, most visible on
distant silhouettes (2,007 breach cells on seed 31337; seed 16/42/777
have none, which is why the bug is seed-dependent). The fix is the
**horizontal crust seal**: a carve cell is only carved when *all 9
columns of its 3x3 block-neighborhood* have their surface 8+ blocks
above it (`carve_top = min-of-3x3-surfaces - 8`, phase A2 of
`generate_column`). Flat terrain carves exactly as before (the minimum
is the own surface); near cliffs the carve band tightens and caves can
no longer open through walls. The border ring of the 3x3 map comes
from the *pure* `get_height()` (a function of seed + world
coordinates), so generation stays deterministic and order-independent
(the stream test's regeneration check still passes). Re-audited on six
seeds after the fix: **0 misfiled faces, 0 missing faces** everywhere;
bench: surface stream byte-identical, cave stream 1% smaller, terrain
generation ~4% slower.

The audit itself is kept as a headless mode (`VKE_SKY_AUDIT=1`,
`VKE_AUDIT_N=<columns per side>`, optional `VKE_SEED`): it generates a
region exactly like the game, flood-fills every air cell reachable
from the open sky over the *actual* voxel data, builds every chunk mesh
through the real mesher, decodes both vertex streams' packed face
records, and cross-checks that every sky-reachable solid/air face is
present and in the surface stream — a one-command regression test for
this whole class of bug.

**2 — The selection box is now a thin black Minecraft-style wireframe**
(`shaders/voxel_marker.*`, `meshes/cube_mesh.mojo`,
`world_objects/voxel_marker.mojo`, `vk_shim.c`). The old marker was a
textured cube (frame.png) whose border *pixels* thinned out and dropped
out at grazing angles — texture-sampled borders alias to nothing when
the face compresses on screen, so "some edges" vanished. It is now 12
LINE-primitives (a new `VKE_PIPE_LINES` pipeline flag →
`VK_PRIMITIVE_TOPOLOGY_LINE_LIST`, `LineCubeMesh`, 24 vertices) drawn
as a 1-px black wireframe inflated 0.2% (0.002 blocks, like
Minecraft's `selectionBox.grow(0.002)`): geometry lines cannot drop
out, keep a constant screen width at any angle, and depth-testing
still hides edges buried against solid neighbours exactly like
Minecraft. The dig-crack overlay (destroy stages) is unchanged.
Verified in pixels on `VKE_SNAP` dumps: long clean horizontal+vertical
black line runs around the targeted block, zero red pixels.

**3 — Window mode options** (`shim/sdl_shim.c`, `vk.mojo`, `ui.mojo`,
`main.mojo`). The ESC settings menu now has a **Window row** with three
segmented buttons — WINDOWED / MAXIMIZED / FULLSCREEN (the live mode
highlighted green) — and **F11 toggles fullscreen** at any time (also
in the menu), like Minecraft. Fullscreen is *borderless desktop*
fullscreen (`SDL_WINDOW_FULLSCREEN_DESKTOP`: no display-mode change,
instant toggle back); the pre-fullscreen windowed size is remembered
and restored. The choice persists in `options.txt`
(`window_mode=0/1/2`; `VKE_WINDOW_MODE=<0/1/2>` pins it for a run).
On compositors without a window manager (bare X11/kiosks/Xvfb CI) the
window is additionally resized explicitly, since the WM messages a
window manager would act on go unheard there. The swapchain follows
the new window size on its own: `vke_begin_frame` polls the live
drawable size every frame and recreates the swapchain eagerly on a
change (in addition to the existing OUT_OF_DATE handling), and the
projection aspect, cull frustum and menu layout are re-derived from
the live extent. Verified end-to-end under Xvfb: startup
`VKE_WINDOW_MODE=2` → 1920x1080 swapchain, ESC-menu WINDOWED click →
back to the remembered 800x450, F11 mid-game → fullscreen; the frame
counter shows no stall or crash across the switches.

## Headless / software-rasterizer verification recipe

On a machine without a GPU (and without root), this exact setup works:

```bash
./build.sh   # auto-installs the build deps (pip Mojo compiler, apt-get
             # download -> deps/sysroot for Vulkan/SDL2 headers + glslang);
             # a C compiler must already be present
Xvfb :99 -screen 0 1920x1080x24 &
DISPLAY=:99 VK_DRIVER_FILES=/path/to/lvp_icd.json ./build/minecraft
```

with `lvp_icd.json` pointing at an extracted `libvulkan_lvp.so`
(`mesa-vulkan-drivers`; the driver is a *runtime* dependency and is not
installed by `./build.sh`).

### Debug facilities built into the shim (all optional, env-driven)

* `VKE_SNAP="1,30,300"` — dump the raw swapchain image of the listed
  (1-based) frames to `snap_NNNN.raw`; convert with
  `python3 tools/raw2png.py snap_0001.raw 1600 900` (auto-detects the
  RGBA/BGRA byte order over the top rows; pass `rgba`/`bgra` as a 4th
  argument to force it — recommended for down-looking shots where no
  sky is visible).
* `VKE_TRACE=1` — print the player state (position, velocity, on-ground,
  fly mode) every 30 frames; `VKE_TRACE=2` — every frame (verbose physics
  debugging); `VKE_TRACE=3` — also print per-phase frame timings
  (events / world streaming / interaction / pipes / render, in ms — the
  render phase includes the in-flight frame's GPU wait, so it pinpoints
  freezes like the mesh-fence deadlock). Used to verify the collision physics headlessly: the
  jump cycle (9 b/s, 32 b/s^2 gravity) and 96 blocks of terrain walked
  with injected W+SPACE were traced this way. With tracing on, the
  physics also self-checks every frame: if the resolved AABB ever sits
  inside terrain a `PHYS WARN ...` line lists the position and the
  overlapping cells (this is how the walk-through-walls invariant break
  was caught and is kept as a regression tripwire).
* `VKE_KEYDOWN="26,44"` — deterministic key injection for headless
  testing (W + SPACE above); when set, only the listed scancodes read as
  held. `VKE_KEYDOWN_RELEASE=<frame>` stops the injection after that
  many event polls (press-hold-release sequences; used to verify the
  momentum physics: the velocity ramp 0 -> 5 b/s, the plateau, and the
  ~0.14 s friction skid on release).
* `VKE_FPS_LOG=1` — print the measured FPS and average frame time to
  stderr every 0.5 s (headless performance runs, where the window
  title is not observable).
* `VKE_MOUSE="dx,dy,nf"` — deterministic *mouse-motion* injection:
  reports (dx, dy) for the first nf frames then zero (camera-look
  reproduction: e.g. `VKE_MOUSE="0,500,1"` pitches the view down ~57°).
* `VKE_HOLD_LMB="from,to"` — deterministic *button hold* injection:
  reads the LEFT mouse button as held for event polls (from, to] — the
  hold-to-dig path (break-progress accumulation + the HUD dig bar).
  This hook reproduced the dig-time freeze: the OLD build hangs the
  moment the bar makes the HUD mesh grow during command recording.
* `VKE_ARENA_STATS=1` — mesh vertex-memory allocator diagnostics on
  stderr (free nodes per size class, total allocs/frees, arena blocks),
  printed every ~2 s while meshes are freed.
* `VKE_CLICK="30,31r"` — deterministic *button* injection for headless
  interaction tests: injects a left (or `r`-suffixed right) click when
  the n-th event poll happens, e.g.
  `VKE_CLICK="30" VKE_SNAP="29,32"` breaks the targeted block between
  two dumped frames, and `VKE_CLICK="30r,31"` switches to add-mode
  (right) then places a block (left). Used to verify the
  break/place-mesh rebuild fix headlessly.
* `VKE_DEBUG_VOXEL=1` — Mojo-side voxel-interaction tracing: at startup
  prints how many chunk meshes hold data (and the center-area chunks
  used by the headless tests), and every remove/add prints the target
  voxel, owning chunk, and the mesh vertex count before/after the
  rebuild (the regression tripwire for the "ghost block" bug).
* `VKE_NO_CHUNK_DRAW=1` — skip the chunk pipeline draws entirely
  (isolation aid: with `VKE_NO_*` all set only the clear color shows).
* `VKE_NO_CLOUDS=1` / `VKE_NO_WATER=1` / `VKE_NO_MARKER=1` — skip one
  scene subsystem (isolates which pipeline draws an artifact; also
  `vke_env_flag("VKE_...")` is the generic C-side gate).
* `VKE_RENDER_DIST=<chunks>` — render distance override in CHUNKS
  (2..32, default 12; also changeable live in the ESC settings menu).
  The load radius is render distance + 2 chunks; cave streams keep the
  short 256-block radius while the camera is underground.
* `VKE_WIN_W=<px>` / `VKE_WIN_H=<px>` — explicit window size overrides;
  by default the window is sized relative to the monitor (85% of the
  usable desktop area, min 1280x720) so the GUI scale follows it.
* `VKE_UI_SCALE=<percent>` — startup GUI-scale multiplier for the ESC
  menu (100 = the monitor auto-scale, 150 = 1.5x it; clamped to
  50..300). The menu's GUI Scale slider overrides it live.
* `VKE_SEED=<int>` — pin the world seed for reproduction. UNSET (the
  default) draws a fresh random seed at every launch, so each game
  instance is a new world; the seed in use is printed at startup and
  by `VKE_BENCH` (feed it back through VKE_SEED to revisit that world).
* `VKE_NO_HUD=1` — skip the in-game hotbar/dig HUD (debug isolation),
  like VKE_NO_MARKER / VKE_NO_WATER and friends.
* `VKE_STREAM_TEST=1` — headless integration test of the streaming
  world (no window/GPU): spawn loading, voxel lookups, regeneration
  determinism, a 260-frame streaming walk with unload accounting,
  ray-cast voxel edits and the Minecraft interaction rules (hold-to-dig
  timing + progress reset, placement against the hit face, the
  player-overlap refusal, bedrock, hold-RMB auto-place cadence);
  prints PASS/FAIL per check and exits nonzero on
  failure.
* `VKE_BENCH_R=<chunks>` — region radius for `VKE_BENCH=1` (default 32).
* `VKE_AUTO_ESC=<frame>` / `VKE_AUTO_CLICK=<frame>` with
  `VKE_AUTO_CLICK_X/Y` / `VKE_AUTO_LOOK=<frame>` with
  `VKE_AUTO_LOOK_YAW/PITCH` — deterministic UI/camera hooks for scripted
  visual tests (toggle the menu, inject one menu click, aim the camera
  at a given frame; combine with `VKE_SNAP`).
* `VKE_AUTO_DRAG=<frame,from_x,from_y,to_x,frames>` — deterministic GUI
  slider DRAG injection: at `frame` the absolute mouse teleports to
  (from_x, from_y), a left click fires and the button reads as held while
  the position lerps toward `to_x` over `frames` polls (then releases).
  Exercises the real click -> hold -> motion -> release path, e.g. for
  verifying the GUI-scale slider resizes the menu live.
* `VKE_DEBUG_DRAW=1` — shim-side trace of every pipeline bind and mesh
  draw (or skip reason); `VKE_UI_FIRST=1` — draw the settings menu
  before the world instead of last (UI isolation aid).
* `VKE_VALIDATION=1` — enable the Khronos validation layer.

## Tests and benchmarks

* `VKE_STREAM_TEST=1` — headless integration test (the live regression
  tripwire): preloads the streamed world, checks grid lookups and
  regeneration determinism, walks 1,560 blocks under the streaming
  budgets, and exercises the Minecraft block mechanics (hold-to-dig
  break timing, progress reset on release/re-aim, place against the
  hit face, player-overlap refusal, unbreakable bedrock, hold-RMB
  auto-place). Prints PASS/FAIL per check and exits nonzero on failure.
* `VKE_BENCH=1` — headless world-build benchmark (no window, no GPU):
  generates + meshes a finite region and reports the same statistics as
  the old fixed-world bench (`VKE_BENCH_R=<radius>` region).
* `VKE_SKY_AUDIT=1` — headless mesh/visibility audit (no window):
  flood-fills every air cell reachable from the open sky over the
  actual voxel data, builds every chunk mesh through the real mesher
  and verifies every sky-reachable face is present and in the surface
  stream (the regression test for the see-through cliff-mouth bug;
  `VKE_AUDIT_N=<2..12>` sets the region size in columns per side).
* `VKE_WINDOW_MODE=<0|1|2>` — pin the window mode for a run (0 =
  windowed, 1 = maximized, 2 = borderless desktop fullscreen);
  otherwise the persisted `options.txt` value set through the ESC menu
  (or the F11 hotkey) applies.

  All headless modes (`VKE_STREAM_TEST`, `VKE_BENCH`, `VKE_SKY_AUDIT`)
  live in `src/headless.mojo` and run before any window is opened.
  (The old `tools/mesh_equivalence_test.mojo` verified the mesher
  against the pre-streaming fixed world; it stopped compiling with the
  infinite-world rewrite and was removed.)

## Credits

* Original project: https://github.com/StanislavPetrovV/Minecraft (MIT,
  Copyright (c) 2023 StanislavPetrovV) — the `assets/*.png` files are
  copied unmodified from that repository.
* OpenSimplex noise: ported from the `opensimplex` 0.4.4 internals
  (https://github.com/lmas/opensimplex), which derive from KdotJPG's
  OpenSimplex.
* `shim/stb_image.h`: public-domain image loading
  (https://github.com/nothings/stb).
* The LICENSE file is the original project's MIT license; this
  translation inherits it.
