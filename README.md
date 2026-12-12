# Minecraft (Mojo + Vulkan)

A 1:1 translation of [StanislavPetrovV/Minecraft](https://github.com/StanislavPetrovV/Minecraft)
("Voxel Engine (like Minecraft) in Python and OpenGL") into the
[Mojo](https://mojolang.org) language, with the OpenGL rendering backend
(moderngl) replaced by a Vulkan backend — **now with an extreme-scale
world generator** (see the next section).

Controls: **WASD + mouse + SPACE (jump)** in the default walk mode
(with gravity and block collision — see below); **F** toggles the
original free-fly camera (**WASDQE** + mouse); left mouse removes a voxel,
right mouse switches remove/add mode, ESC quits.

```
Python + moderngl + pygame + numba + PyGLM + opensimplex
                        |
                  (this port)
                        v
Mojo + Vulkan + SDL2  (all game logic in Mojo; a thin C shim performs the
                       raw Vulkan/SDL calls via dlopen, driven from Mojo
                       through Mojo 1.0's std.ffi external_call FFI)
```

## Extreme-scale world update

The original translation kept the Python game's 960 x 96 x 960 world
(800 chunks of 48^3, island terrain capped at ~96 blocks). This build
stretches the playable volume **~10x** and redesigns the generator around
it (the 1:1 port is preserved in git history):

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
  become flat array reads (no divisions, no cross-chunk math). Verified
  **bit-identical** to the 1:1-ported mesher over the whole world by
  `tools/mesh_equivalence_test.mojo` (compares the sorted vertex
  multisets of every non-empty chunk; the two meshers visit voxels in a
  different order, which is irrelevant to rendering).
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
* **Fog-matched culling** — the distance fog was retuned for the bigger
  world (1 - exp2(-3e-6 d^2): ~21% haze at 300 blocks, horizon melts
  ~1400), and the default render distance covers the whole island so
  the cull never pops; the frustum test does the real work.
  `VKE_RENDER_DIST=<blocks>` adjusts it at runtime.
* **VKE_BENCH=1** builds the whole world headlessly (no window, no GPU,
  no uploads) and prints generation/meshing times, height/ocean/snow
  statistics, the surface/cave vertex split and draw-load upper bounds —
  the numbers above come from it.
* Above ground the whole frame is ~1.5-2k frustum-culled draw calls and
  ~10M vertices; it runs interactively even on lavapipe (the software
  rasterizer) at ~15-30 fps on two cores. Chunk edits rebuild exactly
  the owning chunk (the slot == chunk_index invariant the original
  Python relied on) plus boundary neighbors, in ~1 ms.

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
| `terrain_gen.py`         | `src/terrain_gen.mojo`          | island heightmap, caves, voxel ids, trees |
| `textures.py`            | `src/textures.mojo`             | texture loads through the shim |
| `shader_program.py`      | `src/shader_program.mojo`       | 4 programs -> 4 Vulkan pipelines + Globals UBO |
| `scene.py`               | `src/scene.mojo`                | world + marker + water + clouds |
| `world.py`               | `src/world.mojo`                | 800 chunks, flat voxel array |
| `voxel_handler.py`       | `src/voxel_handler.mojo`        | DDA ray cast, add/remove voxel |
| `meshes/base_mesh.py`    | `src/meshes/base_mesh.mojo`     | VBO/VAO -> Vulkan vertex buffer |
| `meshes/chunk_mesh.py`   | `src/meshes/chunk_mesh.mojo`    | |
| `meshes/chunk_mesh_builder.py` | `src/meshes/chunk_mesh_builder.mojo` | packed-uint32 meshing + AO (1:1) |
| `meshes/cloud_mesh.py`   | `src/meshes/cloud_mesh.mojo`    | cloud merge-meshing; set -> bitmap |
| `meshes/cube_mesh.py`    | `src/meshes/cube_mesh.mojo`      | voxel marker cube |
| `meshes/quad_mesh.py`    | `src/meshes/quad_mesh.mojo`      | water quad |
| `world_objects/chunk.py` | `src/world_objects/chunk.mojo`  | Chunk + generate_terrain |
| `world_objects/clouds.py`| `src/world_objects/clouds.mojo`  | |
| `world_objects/voxel_marker.py` | `src/world_objects/voxel_marker.mojo` | |
| `world_objects/water.py` | `src/world_objects/water.mojo`   | |
| `shaders/*.vert/.frag`   | `shaders/*.vert/.frag`           | Vulkan GLSL 450 (see below) |
| `assets/*.png`           | `assets/*.png`                   | copied from the original |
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
  debugging). Used to verify the collision physics headlessly: the
  jump cycle (9 b/s, 32 b/s^2 gravity) and 96 blocks of terrain walked
  with injected W+SPACE were traced this way. With tracing on, the
  physics also self-checks every frame: if the resolved AABB ever sits
  inside terrain a `PHYS WARN ...` line lists the position and the
  overlapping cells (this is how the walk-through-walls invariant break
  was caught and is kept as a regression tripwire).
* `VKE_KEYDOWN="26,44"` — deterministic key injection for headless
  testing (W + SPACE above); when set, only the listed scancodes read as
  held.
* `VKE_MOUSE="dx,dy,nf"` — deterministic *mouse-motion* injection:
  reports (dx, dy) for the first nf frames then zero (camera-look
  reproduction: e.g. `VKE_MOUSE="0,500,1"` pitches the view down ~57°).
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
* `VKE_RENDER_DIST=<blocks>` — chunk render distance override (default
  2000: the whole island; the cave streams always use the short 256-block
  cave radius while the camera is underground).
* `VKE_BENCH=1` — headless world-build benchmark (no window, no GPU):
  builds terrain + all chunk meshes and prints timings, world statistics
  and draw-load bounds, then exits.
* `VKE_VALIDATION=1` — enable the Khronos validation layer.

## Tools added with the extreme-scale update

* `tools/mesh_equivalence_test.mojo` — regression tripwire for the
  padded-neighborhood mesher: rebuilds the whole world and compares, for
  every non-empty chunk, the sorted vertex multiset of the new mesher
  (surface + cave streams combined) against the original 1:1-ported
  mesher recovered from git history. Run it with the same link line as
  the game (`mojo build tools/mesh_equivalence_test.mojo -I src
  -Xlinker build/vk_shim.o ... -o build/meshtest`).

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
