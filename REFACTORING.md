# Refactoring notes — thermonuclear code quality review

This pass applies an unusually strict maintainability review to the
codebase: not "could this be a bit cleaner", but "is there a restructure
that deletes whole categories of complexity while preserving behavior
exactly". Every change below is behavior-preserving and was verified
against the headless regression harness (see "Verification").

- Source: https://github.com/quackscarfmc-eng/Mojo-Minecraft
- Review style: thermonuclear code quality review (abstraction quality,
  boundary hygiene, dead weight, duplication, spaghetti-condition growth)
- Line count: `src/` + `tools/` went from 6,718 to 6,134 lines of Mojo
  while REMOVING 623 lines of dead tools, i.e. the live code shrank by
  roughly 470 lines and gained one new canonical module (`mem.mojo`)
  plus one extracted test module (`headless.mojo`).

## Verification method

The repo ships a live headless integration test and a deterministic
benchmark, which makes "measure twice, cut once" possible:

```
mojo build src/main.mojo -I src -Xlinker build/vk_shim.o \
      -Xlinker build/vk_loader.o -Xlinker build/sdl_shim.o \
      -Xlinker -lm -o build/minecraft
VKE_STREAM_TEST=1 ./build/minecraft     # 14 PASS/FAIL checks
VKE_BENCH=1 VKE_BENCH_R=8 ./build/minecraft
```

The bench output (vertex counts, height/habitat statistics, draw bounds)
is a pure function of the seed, so it fingerprints the whole
noise -> terrain -> meshing pipeline. Before the refactor a baseline was
recorded; after EVERY stage the build was repeated and both outputs
re-compared. The bench output is byte-identical (except wall-clock
timings) and all 14 stream-test checks pass on the final tree.

## Findings and fixes

### 1. The Vulkan binding module was a god-module (boundary leak)

`vk.mojo` (the C-shim binding layer) exported `vke_malloc_*` / `vke_free`
wrappers, and PURE algorithm modules depended on the engine layer just to
allocate memory: `noise.mojo` (an OpenSimplex math port) imported
`vke_malloc_i32` for its permutation tables. Worse, the same libc `malloc`
was wrapped TWICE: `worldgrid.mojo` carried its own private
`_malloc_bytes/_malloc_i64/_malloc_i32/_malloc_ptrs/_zero_bytes` family,
and `world.mojo` reached across module boundaries to import the
underscore-private `_malloc_i32` / `_zero_bytes`.

This is exactly the "bespoke helper where a canonical one exists" +
"feature logic leaking into shared paths" smell.

**Fix** — new `src/mem.mojo`, the ONE canonical allocation layer (typed
mallocs, a generic `mem_free`, `mem_zero_bytes`, `mem_copy_bytes`):

- `noise.mojo`, `worldgrid.mojo`, `world.mojo`, `ui.mojo` and the mesh
  builders now import from `mem.mojo`, not from the engine bindings;
- worldgrid's private malloc family is deleted;
- `vk.mojo` keeps only genuine engine bindings (pipelines, meshes,
  frames, and the SHARED scratch buffers, which are engine state);
- the layering is now acyclic: `mem` (std.ffi only) <- pure modules,
  and `mem` <- `vk` <- engine-facing modules.

Also fixed here: `NoiseState.__init__` leaked its 1 KB `source`
permutation scratch on every construction (now freed), and
`cube_mesh.mojo` leaked four small tables per startup (see #6).

### 2. Six copy-pasted ring-walk traversals

The "visit every cell of Chebyshev ring r nearest-first" pattern
(triple-nested loop + `if max(abs(dx), abs(dz)) != r: continue`) was
pasted in `world._gen_rings`, `world._mesh_rings`, `world._built_radius`
(with a three-level `hole`-flag break dance), `world.preload_area` (twice)
and `terrain_gen.find_spawn` (a step-8 variant).

**Fix** — one pure pair in worldgrid.mojo:

```
ring_len(r)            # cells in ring r (ring 0 = the center cell)
ring_cell(r, k) -> (dx, dz)
```

`ring_cell` reproduces the original visit order EXACTLY (dz-outer,
dx-inner), which matters because first-match-wins searches depend on it.
All five dz-outer call sites collapsed to a flat two-level loop;
`_built_radius` lost its triple-break dance (a `while`-guard replaces the
cascaded `hole` breaks).

Deliberately NOT converted: `player.init_physics` walks rings dx-outer
(a different order — with first-match-wins semantics, the visit order is
part of the spawn-selection contract), so it keeps its explicit scan.

### 3. The test harness lived inside the app entry point

`main.mojo` interleaved ~250 lines of headless benchmark + integration
test (and its own env parsing) with the game bootstrap, plus ~40 lines
of `VKE_AUTO_*` test-hook state parsed inline in `run()`.

**Fix** — new `src/headless.mojo`:

- `run_world_bench`, `run_stream_test`, `_report` moved verbatim;
- `resolve_seed()` deduplicates the VKE_SEED parsing that was pasted in
  bench AND main;
- a `TestHooks` struct parses the deterministic CI hooks once and exposes
  `esc_due/click_due/look_due(frame)` so the game loop carries no env
  parsing;
- `main.mojo` is now a 243-line bootstrap + run loop that reads like the
  original `main.py` structure it documents. Also: the bench's magic
  numbers `12` / `192` now use `WORLD_H` / `WORLD_BY`.

### 4. Dead tools pretending to be a regression tripwire

`tools/mesh_equivalence_test.mojo` and `tools/mesh_face_diff.mojo`
(623 lines) imported `SEED`, `WORLD_W`, `WORLD_D`, `WORLD_AREA`,
`WORLD_VOL` and the flat `world.voxels` API — all removed by the
infinite-world rewrite. They could not compile; a broken tripwire is
worse than none because it looks like coverage. **Deleted**, and the
README sections that pointed at them now reference the live
`VKE_STREAM_TEST` / `VKE_BENCH` harness instead.

### 5. Repository hygiene

The repo committed build artifacts (`build/minecraft`, `build/*.o`)
and had no `.gitignore` — after any refactor the committed binary is
silently stale and misleading. **Removed** and `.gitignore` added
(`build/`, `deps/sysroot/`, `deps/venv/`). `shaders/spv/*.spv` stay
committed: they are runtime assets the game loads.

### 6. Constant meshes built through heap + helpers (that leaked)

`cube_mesh.get_vertex_data()` expanded its indexed vertex tables through
`get_data`/`get_data2` helpers and four `vke_malloc_*` allocations that
were never freed — for a mesh that is a compile-time constant.
`quad_mesh` filled the shared scratch twice through two temporary
arrays.

**Fix** — each is now one literal interleaved `(u, v, x, y, z)` table
written straight into the scratch buffer (byte-identical vertex stream,
verified by hand against the expansion tables; the stream test exercises
the marker path). `cloud_mesh.build_mesh`'s 6-way `if j == 1 or j == 5
... elif ...` vertex-order chain is now two 6-entry tables.

### 7. Dead calls dressed up as a safety net

`World.grow_column` ended with five `mesh_column(...)` calls "to remesh
the affected columns right away" — but `mesh_column` early-returns when a
column is already meshed, and every column reachable by a player edit IS
meshed (edits happen within ray distance, deep inside the meshed
frontier). The calls were no-ops with a comment claiming they were the
"simplest correct behavior". The real rebuild path is
`_rebuild_chunk_mesh` + `_rebuild_boundary` in `set_voxel`. **Deleted**;
`grow_column` is now storage-only with an honest contract (the freshly
grown range reads as implicit air, so no neighbor's border faces can
change from the grow itself).

### 8. A dangling-pointer fallback papering over an invariant

`grid_fill_neighborhood`, when the center column was missing, "kept the
heights pointer defined" by reading `g.cols[0].heights` — a garbage
pointer from uninitialized pool memory. Every caller guarantees the
center exists. The fallback silently invited a crash instead of stating
the invariant. **Replaced** with an explicit early return.

### 9. The ChunkColumn sentinel-allocation dance

`ChunkColumn.__init__` allocates 1-byte sentinel buffers; the generator
then constructed one, immediately freed all three sentinels and
allocated the real buffers — the "make a live column" recipe was spread
across `world.generate_column_at`. **Fix**: a `column_alloc(cx, cz)`
function in worldgrid.mojo is now the one place that creates a live
column; the sentinel constructor is documented as producing only the
PARKED slot shape used by `_free_column`.

### 10. Smaller items

- `pack_data` recomputed its bit layout through nine chained adds on
  every packed vertex (~12 M vertices in the bench). The layout is
  fixed; it is now literal shifts (26/20/14/6/3/1/0).
- `Pipelines.set_uniforms_on_init` was an empty function with a comment,
  called once. Deleted; the header comment documents the fold into
  `update()`.
- Dead constants removed: `settings.PLAYER_ROT_SPEED` (never read),
  `settings.H_CHUNK_SIZE` (never read), `glm.pymod` (only the dead tools
  used it), `glm.splat3` (never used). The documented port-parity
  constants (OpenGL version/depth/msaa, window shape) stay — they carry
  explanatory comments about the original project.
- `player.walk_control`'s X and Z axis-resolution blocks were literal
  duplicates (modulo axis). Extracted `sweep_axis()` (with the
  flush-clamp guard and its INVARIANT documented once); the Y axis keeps
  its own sub-stepped landing logic.

## Reviewed and deliberately kept

Honesty about what was NOT changed matters as much as the changes:

- **`chunk_mesh_builder`'s six unrolled face blocks** (~250 lines of
  near-duplicate). A table-driven emit would shrink it, but this is the
  hot mesher inner loop (4 ms/frame budget), the winding/AO tables are
  error-prone to re-derive by hand, and the equivalence tool that could
  have verified the rewrite is exactly the dead tool deleted in #4. The
  unrolled form also mirrors the original Python structure the port
  documents. Kept unrolled; `pack_data` inside it got the literal-shift
  fix.
- **`noise.mojo` length**: it is a faithful line-level OpenSimplex port
  whose entire value is numeric identity with the Python original
  (README: terrain must be IDENTICAL). Restructuring it would risk the
  byte-identity guarantee for zero behavioral gain. Only its allocation
  import changed.
- **`ui.mojo`'s drag2 anchor machinery** (`drag2_t0/_fx0/_tw0`): fiddly,
  but it solves a real feedback loop (the panel resizes live while its
  own slider is dragged) and carries an accurate comment. Kept.
- **`worldgrid`'s per-unload sentinel parking**: 3 tiny malloc/free pairs
  per freed column. A shared "closed buffer" would save them but
  reintroduce double-free hazards; not worth cleverness.
- **`scene.render`'s per-frame `vke_env_flag` probes**: 7 getenv calls
  per frame is negligible; caching would add state for no measurable
  gain.

## How to re-verify

```
./build.sh                # or: make
VKE_STREAM_TEST=1 ./build/minecraft      # expect: 20x PASS + ALL CHECKS PASSED
VKE_BENCH=1 VKE_BENCH_R=8 ./build/minecraft
```

Deterministic bench fingerprints for seed 16, radius 8 (must match
before/after any further change):

```
meshing: ... 668 non-empty chunks, 12259398 vertices = 4909548 surface
          + 7349850 cave
heights: min=3 max=101 mean=46.16254190095156
solid voxels: 11186864  carved (cave) voxels: 2474294
```

(Those numbers are the PRE-UPDATE baseline from the 384-tall world;
the height/depth update below intentionally changes them — see the
new fingerprint in the update section.)

## Update: random worlds, taller mountains, real depth, Minecraft mechanics

A follow-up change set on top of the refactor (gameplay-affecting, not
behavior-preserving):

1. **Random seed per game instance.** `resolve_seed` now draws from the
   new `vke_seed_random()` C shim entry (8 bytes of /dev/urandom, with a
   time^clock^pid splitmix64 fallback, clamped to a nonzero positive
   Int) whenever `VKE_SEED` is unset. The old fixed default (16) only
   remains the fallback if even the shim call fails. Verified: two
   bench runs without VKE_SEED produce different seeds/worlds; two runs
   WITH VKE_SEED are byte-identical.

2. **World height: 384 -> 576 (12 -> 18 vertical chunks).** The old
   `MAX_TERRAIN_H = 372` clamp flattened any ridge above y=372 into
   mesas. With the cap raised to 560 (and the ridge amplitude math
   unchanged, topping out ~542 pre-shift), peaks keep their natural
   shape. Bench seed 16 radius 24 now reports max height 483 with no
   column pinned at the cap.

3. **World depth via `TERRAIN_Y_SHIFT = 64`.** The whole terrain band
   (surface heights, band thresholds SNOW/STONE/DIRT/GRASS/SAND_LVL,
   WATER_LINE, cloud height, spawn dry-land floor) is lifted 64 blocks
   inside `settings`/`get_height`, so sea level sits at ~70, the ocean
   floor at ~67, and the cave carver's y=5..surface-9 band now spans
   100+ blocks of deep stone below land. The band constants were
   shifted, not retuned, so relative biome structure is unchanged.

4. **Minecraft-style block interaction.** `world.set_voxel` /
   `switch_mode` are replaced by a per-frame interaction update:
   - `world.update_interaction(bits, lheld, rheld, delta_ms, player_feet)`
     driven from main.mojo every frame while the menu is closed.
   - LMB hold-to-dig with per-type break times
     (`voxel_handler.break_time_for`); progress resets when the aim
     moves or the button releases (Minecraft rule); the crack overlay
     (new `shaders/crack.vert/frag`, procedural 16x16 destroy-stage
     pattern on the marker cube through a new "crack" pipeline) renders
     `break_progress`.
   - RMB places the selected block against the hit face and auto-places
     every 250 ms while held (the repeat window restarts only after a
     placement attempt — an early bug reset it every held frame, caught
     by the new stream-test check).
   - Placement that would intersect the player AABB is refused
     (`_cell_hits_player`), like Minecraft.
   - y=0 is unbreakable bedrock.
   - Keys 1..7 select the block in hand (`world.select_block`); the
     always-on HUD (hotbar + dig bar, `ui.build_hud`/`render_hud`) is a
     second mesh on the menu's ui pipeline, rebuilt only when the
     displayed state changes.

   The stream test grew from 14 to 20 checks: place/remove against the
   ray-cast hit, player-overlap refusal, half-break-time intact,
   progress accumulation, reset on release, break at full time,
   unbreakable bedrock, and the press + auto-repeat placement cadence
   (exactly 2 blocks over 20 held frames).

   New fingerprint for seed 16, radius 8 (576-tall world, depth shift):

   ```
   meshing: ... 1246 non-empty chunks, 24483366 vertices = 4909338 surface
              + 19574028 cave
   heights: min=67 max=165 mean=110.16254190095155
   solid voxels: 25371575  carved (cave) voxels: 7229487
   ```
