# world.mojo -- streamed infinite world container.
#
# INFINITE-WORLD REWRITE. The old engine allocated one flat 905M-voxel
# array for a fixed 48x12x48 chunk grid and built all 27,648 chunks at
# startup. This world is endless:
#
#   * voxel storage lives in worldgrid.WorldGrid -- a dynamically grown
#     pool of chunk columns (32 x 576 x 32 voxels each) addressed by an
#     (cx, cz) hash table, with columns generated on demand and freed
#     when they fall out of range;
#   * update() streams around the camera: generates columns out to
#     mesh_r + LOAD_MARGIN (mesh_r = render_dist + MESH_MARGIN, see
#     below), meshes chunks out to mesh_r once their full 8-neighborhood
#     of voxel data exists, and frees columns beyond a hysteresis ring;
#   * the render distance is a live setting (ESC menu, 2..32 chunks) --
#     raising it starts loading the new rings, lowering it trims them;
#   * "HALF RENDERING" (anti-popping): meshes are built and drawn
#     MESH_MARGIN rings PAST the render-distance cutoff, with a per-draw
#     alpha that fades 1 -> 0 across FADE_BLOCKS past the cutoff. Terrain
#     past the cutoff is therefore rendered half (translucent against
#     the sky) instead of absent, and the extra rings are mesh hysteresis:
#     normal walking never lets the meshed frontier dip below the render
#     distance, so the fog wall no longer pulses on chunk crossings;
#   * terrain shape is a pure function of (seed, x, z) with per-column
#     RNG (terrain_gen.mojo), so generation order never changes the world;
#   * get_height() is still used once per frame for the camera-underground
#     test that switches the cave mesh streams on and off.
#
# Voxel edits resolve their target chunk through the grid and rebuild
# only the affected chunk meshes (plus boundary neighbors).

from std.math import floor, sqrt

from glm import IVec3, ivec3, Vec3
from noise import NoiseState
from camera import Camera
from terrain_gen import (
    GenStats, generate_column, get_height, CAVE_LATTICE_VOL, CAVE_TOP_MARGIN,
)
from voxel_handler import VoxelHandler, ray_cast, break_time_for
from worldgrid import (
    WorldGrid, MeshNeighborhood, grid_get, grid_place,
    grid_remove, grid_voxel_id, grid_is_solid, grid_fill_neighborhood,
    COL_CHUNKS, COL_MAX_BYTES, ring_len, ring_cell, column_alloc,
    column_alloc_voxels, bit_index_lowest,
)
from world_objects.chunk import rec_build_mesh, rec_render, rec_reset
from settings import (
    CHUNK_SIZE, CHUNK_AREA, CHUNK_VOL, CHUNK_SHIFT, CHUNK_MASK, WORLD_H,
    RENDER_DIST_CHUNKS_DEFAULT, RENDER_DIST_CHUNKS_MIN,
    RENDER_DIST_CHUNKS_MAX, LOAD_MARGIN_CHUNKS, UNLOAD_MARGIN_CHUNKS,
    MESH_MARGIN_CHUNKS, FADE_BLOCKS, DRAW_SLACK_BLOCKS, PRELOAD_MESH_RINGS,
    RENDER_DIST_CAVE, CAVE_MESH_CHUNKS, STREAM_SHARE, STREAM_SHARE_MIN_MS,
    STREAM_SHARE_MAX_MS, GEN_BUDGET_MS, MESH_BUDGET_MS, UNLOAD_PER_FRAME,
    SEED_DEFAULT, DIRT, SAND, WOOD,
    PLAYER_HW, PLAYER_HEIGHT, PLACE_REPEAT_MS, BEDROCK_Y,
)
from mem import (
    mem_malloc_u8, mem_malloc_i32, mem_malloc_f32, mem_malloc_ptrs,
    mem_free, mem_zero_bytes, mem_copy_bytes,
)
from vk import vke_env_int, vke_time_ns, VKE_EVT_RCLICK

def _ms_since(t0: Int) raises -> Float64:
    return Float64(vke_time_ns() - t0) / 1_000_000.0


def _cell_hits_player(wx: Int, wy: Int, wz: Int, feet: Vec3) -> Bool:
    # would a block placed at integer cell (wx, wy, wz) intersect the
    # player AABB (0.6 x 1.8 at feet)? Minecraft refuses to place a
    # block inside the player's own body.
    var px = Float64(feet[0])
    var py = Float64(feet[1])
    var pz = Float64(feet[2])
    if Float64(wx) >= px + PLAYER_HW or Float64(wx + 1) <= px - PLAYER_HW:
        return False
    if Float64(wy) >= py + PLAYER_HEIGHT or Float64(wy + 1) <= py:
        return False
    if Float64(wz) >= pz + PLAYER_HW or Float64(wz + 1) <= pz - PLAYER_HW:
        return False
    return True


struct World:
    var grid: WorldGrid
    var voxel_handler: VoxelHandler
    var nh_scratch_ptrs: Pointer[
        Pointer[UInt8, MutUntrackedOrigin], MutUntrackedOrigin
    ]
    var nh_scratch_stored: Pointer[Int32, MutUntrackedOrigin]
    # world-build statistics (filled by bench_build; printed by VKE_BENCH)
    var gen_stats: GenStats
    var gen_ms: Int               # terrain generation time (ms)
    var mesh_ms: Int              # chunk meshing time (ms)
    var meshed_chunks: Int        # chunks with a non-empty mesh
    var total_vertices: Int       # chunk mesh vertices (x 4 B each)
    var surface_vertices: Int     # always-drawn (terrain skin) vertices
    var cave_vertices: Int        # cave-stream vertices (drawn underground)
    # render config: render distance in chunks is the live ESC-menu value
    var render_dist_chunks: Int
    var render_dist2: Float64     # squared DRAW radius (cutoff + fade band)
    var cave_dist2: Float64       # squared render distance for cave chunks
    # largest Chebyshev ring around the camera whose columns are ALL
    # meshed (<= render_dist + MESH_MARGIN): the streaming frontier. The
    # fog envelope caps its end near this radius so geometry that is
    # still appearing (streaming lag, freshly raised render distance)
    # always materializes behind 100% fog -- see _built_radius() /
    # fog_cap_blocks().
    var built_radius_chunks: Int
    # ---- STREAMING PERF: incremental frontier caches ------------------
    # The streaming scans used to re-walk EVERY Chebyshev ring around the
    # camera every frame (at 64-chunk render distance: ~19k columns x 3
    # scans = ~55k hash probes/frame just to discover there is nothing
    # to do). Each scan now remembers the largest radius R around the
    # last camera chunk whose columns are ALL done (gen / meshed /
    # cave-meshed) and only walks rings R.. outward -- the first ring
    # that still contains work. When the camera moves by Chebyshev
    # `move` chunks, every "done" radius only loses `move` rings (a
    # column at new ring r was at old ring <= r + move), so the caches
    # shrink by exactly the move distance and the invariant holds;
    # unloaded columns sit strictly beyond the load radius, which is
    # always >= every cached radius, so nothing inside a cache can
    # regress. A render-distance change resets the caches (full rescan
    # -- rare, and the scan is what is being optimized).
    var gen_done_r: Int       # rings < gen_done_r: generated
    var mesh_done_r: Int      # rings < mesh_done_r: meshed (surface)
    var cave_done_r: Int     # rings < cave_done_r: cave-stream complete
    var last_ccx: Int         # camera chunk the caches are valid for
    var last_ccz: Int
    var unload_scan_due: Bool  # camera/render-dist changed: rescan pool
    var gen_state: NoiseState     # noise tables + seed for get_height()
    var seed: Int
    var mesh_upload: Bool         # False = headless test mode (no GPU)
    var stream_frames: Int        # streaming work counters (debug/test)
    var stream_cols_gen: Int
    var stream_chunks_meshed: Int
    var stream_cols_freed: Int

    def __init__(out self) raises:
        self.grid = WorldGrid()
        self.voxel_handler = VoxelHandler()
        self.nh_scratch_ptrs = mem_malloc_ptrs(9)
        self.nh_scratch_stored = mem_malloc_i32(9)
        self.gen_stats = GenStats()
        self.gen_ms = 0
        self.mesh_ms = 0
        self.meshed_chunks = 0
        self.total_vertices = 0
        self.surface_vertices = 0
        self.cave_vertices = 0
        self.render_dist_chunks = RENDER_DIST_CHUNKS_DEFAULT
        try:
            var v = vke_env_int("VKE_RENDER_DIST")
            if v > 0:
                if v < RENDER_DIST_CHUNKS_MIN:
                    v = RENDER_DIST_CHUNKS_MIN
                if v > RENDER_DIST_CHUNKS_MAX:
                    v = RENDER_DIST_CHUNKS_MAX
                self.render_dist_chunks = v
        except:
            pass
        # draw cull radius: the render-distance cutoff plus the
        # half-render fade band plus slack (see rec_render / settings)
        var rb = Float64(self.render_dist_chunks) * Float64(CHUNK_SIZE) \
            + FADE_BLOCKS + DRAW_SLACK_BLOCKS
        self.render_dist2 = rb * rb
        self.cave_dist2 = Float64(RENDER_DIST_CAVE) * Float64(RENDER_DIST_CAVE)
        # preload_area() synchronously meshes min(rd+1, PRELOAD_MESH_RINGS)
        # rings around the spawn, so the meshed frontier starts there
        # (agrees with the first _built_radius() scan -> no first-frame
        # fog snap; the budgets then grow it out to the mesh radius).
        # Inlined: calling a method on the not-yet-initialized self is
        # rejected by Mojo's __init__ checker.
        var pre_r = self.render_dist_chunks + 1
        if pre_r > PRELOAD_MESH_RINGS:
            pre_r = PRELOAD_MESH_RINGS
        self.built_radius_chunks = pre_r
        self.gen_done_r = 0
        self.mesh_done_r = 0
        self.cave_done_r = 0
        self.last_ccx = 0x7FFFFFFF      # force a first-frame "move"
        self.last_ccz = 0x7FFFFFFF
        self.unload_scan_due = True
        self.gen_state = NoiseState(1)
        self.seed = SEED_DEFAULT
        self.mesh_upload = True
        self.stream_frames = 0
        self.stream_cols_gen = 0
        self.stream_chunks_meshed = 0
        self.stream_cols_freed = 0

    def set_render_dist(mut self, mut chunks: Int) raises:
        if chunks < RENDER_DIST_CHUNKS_MIN:
            chunks = RENDER_DIST_CHUNKS_MIN
        if chunks > RENDER_DIST_CHUNKS_MAX:
            chunks = RENDER_DIST_CHUNKS_MAX
        if chunks == self.render_dist_chunks:
            return
        self.render_dist_chunks = chunks
        # draw cull radius: cutoff + half-render fade band + slack
        var rb = Float64(chunks) * Float64(CHUNK_SIZE) \
            + FADE_BLOCKS + DRAW_SLACK_BLOCKS
        self.render_dist2 = rb * rb
        # the meshed/generated sets shrink or grow: rescan the frontiers
        # (cheap; happens only on a slider change)
        self.gen_done_r = 0
        self.mesh_done_r = 0
        self.cave_done_r = 0
        self.unload_scan_due = True

    def mesh_radius_chunks(self) -> Int:
        # chunks are MESHED (and drawn, translucent) out to this ring:
        # the render-distance cutoff plus the half-render margin
        return self.render_dist_chunks + MESH_MARGIN_CHUNKS

    def preload_mesh_r(self) -> Int:
        # synchronous startup radius: render distance + 1 (the fade band
        # anchor), capped so a high render distance does not freeze
        # startup building thousands of meshes -- the rest streams in
        # under the per-frame budgets while the fog opens smoothly
        var r = self.render_dist_chunks + 1
        if r > PRELOAD_MESH_RINGS:
            r = PRELOAD_MESH_RINGS
        return r

    # ---- column lifecycle ----

    def generate_column_at(mut self, cx: Int, cz: Int) raises:
        # generate one chunk column into fresh buffers and insert it
        var col = column_alloc(cx, cz)
        var lattice = mem_malloc_f32(CAVE_LATTICE_VOL)
        var mask = generate_column(
            self.gen_state, col, col.heights, lattice, self.seed,
            self.gen_stats
        )
        mem_free(lattice)

        # create the chunk records (empty until meshed)
        for cy in range(COL_CHUNKS):
            var rec = col.recs[unsafe_offset=cy]
            rec_reset(rec, cx, cy, cz)
            col.recs[unsafe_offset=cy] = rec
            if (mask >> cy) & 1 != 0:
                rec.is_empty = False
                col.recs[unsafe_offset=cy] = rec

        grid_place(self.grid, cx, cz, col)

    def mesh_column(mut self, cx: Int, cz: Int, upload: Bool,
                   want_caves: Bool = True) raises:
        # mesh every non-empty chunk of one column (neighbors must
        # exist). want_caves=False (columns beyond CAVE_MESH_CHUNKS of
        # the camera) skips the cave stream entirely -- see
        # chunk_mesh_builder.build_chunk_mesh. The per-chunk surf/cave
        # draw masks are synced here, so world.render() never iterates
        # chunks that cannot draw.
        var slot = grid_get(self.grid, cx, cz)
        if slot < 0:
            return
        var col = self.grid.cols[unsafe_offset=slot]
        if col.meshed:
            return
        var up = upload and self.mesh_upload
        var nh = MeshNeighborhood(
            self.nh_scratch_ptrs, self.nh_scratch_stored,
            col.heights, col.heights, col.heights, col.heights,
            col.heights, col.heights, col.heights, col.heights,
            col.heights, col.cx, col.cz,
        )
        grid_fill_neighborhood(self.grid, nh, cx, cz)
        var smask = 0
        var cmask = 0
        for cy in range(COL_CHUNKS):
            var rec = col.recs[unsafe_offset=cy]
            if rec.is_empty:
                continue
            rec_build_mesh(rec, nh, cy, up, want_caves)
            if rec.surf_count > 0:
                smask |= 1 << cy
            if rec.cave_count > 0:
                cmask |= 1 << cy
            col.recs[unsafe_offset=cy] = rec
        # direct stores: indexing the pool copies the struct (Mojo value
        # semantics), so the fields must be written through the pointer
        self.grid.cols[unsafe_offset=slot].meshed = True
        self.grid.cols[unsafe_offset=slot].surf_mask = smask
        self.grid.cols[unsafe_offset=slot].cave_mask = cmask
        self.grid.cols[unsafe_offset=slot].has_caves = want_caves

    # ---- streaming (INCREMENTAL FRONTIERS) ----
    #
    # PERF: the scans below cache their progress in gen_done_r /
    # mesh_done_r / cave_done_r (rings around the camera whose columns
    # are ALL done) and only walk the first possibly-incomplete ring
    # outward. The old full rescan of every ring cost ~55k hash-table
    # probes per frame at 64-chunk render distance even with the world
    # fully streamed; the cached version is ring-local while streaming
    # and near-zero at rest. The caches shrink by the camera's Chebyshev
    # move distance on a chunk crossing (a column at new ring r was at
    # old ring <= r + move), which keeps the invariant without rescans.

    def _frontier_shrink(mut self, pcx: Int, pcz: Int):
        # camera chunk changed: shrink the cached "done" radii by the
        # Chebyshev move distance (see the invariant note above), so no
        # ring inside a cache can be un-done without being re-walked
        var move = max(abs(pcx - self.last_ccx), abs(pcz - self.last_ccz))
        if move > 0:
            if move > self.gen_done_r:
                self.gen_done_r = 0
            else:
                self.gen_done_r -= move
            if move > self.mesh_done_r:
                self.mesh_done_r = 0
            else:
                self.mesh_done_r -= move
            if move > self.cave_done_r:
                self.cave_done_r = 0
            else:
                self.cave_done_r -= move
            self.unload_scan_due = True
        self.last_ccx = pcx
        self.last_ccz = pcz

    def _camera_chunk(self, cam: Camera) -> Tuple[Int, Int]:
        return (
            Int(floor(Float64(cam.position[0]) / CHUNK_SIZE)),
            Int(floor(Float64(cam.position[2]) / CHUNK_SIZE)),
        )

    def _gen_rings(mut self, pcx: Int, pcz: Int,
                   budget_ms: Float64) raises -> Bool:
        # generate columns nearest-first out to mesh_r + LOAD_R; True
        # when complete. Scans start at gen_done_r (all inner rings are
        # already generated) and advance the cache past every ring that
        # turns out to be complete.
        var t0 = vke_time_ns()
        var load_r = self.mesh_radius_chunks() + LOAD_MARGIN_CHUNKS
        var r = self.gen_done_r
        while r <= load_r:
            var k = 0
            var ring_full = True
            while k < ring_len(r):
                var (dx, dz) = ring_cell(r, k)
                if grid_get(self.grid, pcx + dx, pcz + dz) < 0:
                    self.generate_column_at(pcx + dx, pcz + dz)
                    self.stream_cols_gen += 1
                    ring_full = False
                    if _ms_since(t0) >= budget_ms:
                        self.gen_done_r = r
                        return False
                k += 1
            if ring_full:
                self.gen_done_r = r + 1
            r += 1
        return True

    def _mesh_rings(mut self, pcx: Int, pcz: Int,
                    budget_ms: Float64) raises -> Bool:
        # mesh columns nearest-first out to the MESH radius (render
        # distance + the half-render margin); a column is meshable once
        # all 8 neighbors are generated. Columns within CAVE_MESH_CHUNKS
        # of the camera are meshed WITH their cave stream in one pass;
        # farther columns are surface-only (the cave remesh frontier
        # fills them when the camera approaches). True when done.
        var t0 = vke_time_ns()
        var rd = self.mesh_radius_chunks()
        var r = self.mesh_done_r
        while r <= rd:
            var k = 0
            var ring_full = True
            while k < ring_len(r):
                var (dx, dz) = ring_cell(r, k)
                var cx = pcx + dx
                var cz = pcz + dz
                var slot = grid_get(self.grid, cx, cz)
                if slot < 0:
                    ring_full = False    # generation frontier not here yet
                else:
                    var col = self.grid.cols[unsafe_offset=slot]
                    if not col.meshed:
                        # full 8-neighborhood required (border voxels+AO)
                        var ok = True
                        for nz in range(-1, 2):
                            for nx in range(-1, 2):
                                if grid_get(self.grid, cx + nx, cz + nz) < 0:
                                    ok = False
                        if ok:
                            self.mesh_column(cx, cz, True, r <= CAVE_MESH_CHUNKS)
                            self.stream_chunks_meshed += 1
                        ring_full = False
                        if _ms_since(t0) >= budget_ms:
                            self.mesh_done_r = r
                            return False
                k += 1
            if ring_full:
                self.mesh_done_r = r + 1
            r += 1
        return True

    def _cave_rings(mut self, pcx: Int, pcz: Int,
                    budget_ms: Float64) raises -> Bool:
        # CAVE-MESH GATING remesh frontier: rebuild (with caves) the
        # columns within CAVE_MESH_CHUNKS of the camera that were
        # originally meshed surface-only. This does NOT touch
        # mesh_done_r / the fog frontier: surface meshes are already
        # correct, and cave meshes are only ever drawn while the camera
        # is underground -- the camera approaches this ring from the
        # outside, so the remesh completes long before it can matter
        # (crossing a 32-block chunk at walk speed takes 6+ seconds;
        # the whole 12-ring cave frontier is < 700 remeshes).
        var t0 = vke_time_ns()
        var top = self.mesh_radius_chunks()
        if top > CAVE_MESH_CHUNKS:
            top = CAVE_MESH_CHUNKS
        var r = self.cave_done_r
        while r <= top:
            var k = 0
            var ring_full = True
            while k < ring_len(r):
                var (dx, dz) = ring_cell(r, k)
                var cx = pcx + dx
                var cz = pcz + dz
                var slot = grid_get(self.grid, cx, cz)
                if slot < 0:
                    ring_full = False    # generation frontier not here yet
                else:
                    var col = self.grid.cols[unsafe_offset=slot]
                    if not col.meshed:
                        ring_full = False    # surface mesh not there yet
                    elif not col.has_caves:
                        # surface-only column entering the cave radius:
                        # remesh WITH the cave stream (mesh_column refuses
                        # already-meshed columns: clear the flag first)
                        ring_full = False
                        self.grid.cols[unsafe_offset=slot].meshed = False
                        self.mesh_column(cx, cz, True, True)
                        self.stream_chunks_meshed += 1
                        if _ms_since(t0) >= budget_ms:
                            self.cave_done_r = r
                            return False
                    # else: meshed + has_caves -> done, keeps ring_full
                k += 1
            if ring_full:
                self.cave_done_r = r + 1
            r += 1
        return True

    def _unload_rings(mut self, pcx: Int, pcz: Int) raises:
        # free columns beyond the load radius (+ hysteresis ring); at most
        # UNLOAD_PER_FRAME per frame so mesh-free fence waits stay short.
        # PERF: only rescans the pool when the camera crossed a chunk
        # boundary or the render distance changed -- with a static camera
        # no column can cross the unload boundary.
        if not self.unload_scan_due:
            return
        var limit = self.mesh_radius_chunks() + LOAD_MARGIN_CHUNKS \
            + UNLOAD_MARGIN_CHUNKS
        var freed = 0
        var i = 0
        while i < self.grid.col_count:
            var col = self.grid.cols[unsafe_offset=i]
            if col.used:
                var ddx = Int(col.cx) - pcx
                var ddz = Int(col.cz) - pcz
                if max(abs(ddx), abs(ddz)) > limit:
                    _ = grid_remove(self.grid, Int(col.cx), Int(col.cz))
                    freed += 1
                    self.stream_cols_freed += 1
                    if freed >= UNLOAD_PER_FRAME:
                        return          # still due: continue next frame
                    continue    # re-scan this slot (a free slot moved in)
            i += 1
        self.unload_scan_due = False    # pool fully scanned: nothing due

    def _built_radius(mut self, pcx: Int, pcz: Int):
        # the meshed frontier: the largest Chebyshev ring R (0..mesh
        # radius) around the camera chunk whose columns are all present
        # AND meshed -- read directly from the cached mesh_done_r (the
        # mesh scan verified exactly that set on its way outward; the
        # cache shrinks with camera moves, see _frontier_shrink).
        #
        # A chunk at Chebyshev ring k has its nearest fragment at radial
        # distance >= (k-1) * CHUNK_SIZE for any camera offset inside its
        # own chunk, so with the frontier at R every chunk that can still
        # appear sits at radial distance >= R * CHUNK_SIZE -- capping the
        # fog end just below that hides ALL pop-in/pop-out, whatever the
        # streaming lag is (walking, flying, or a freshly raised render
        # distance at 32..64 chunks). The half-render margin means R is
        # normally render_dist + 3, well past the cutoff, so walking
        # never drags the fog wall inward.
        var rd = self.mesh_radius_chunks()
        var built = self.mesh_done_r - 1
        if built > rd:
            built = rd
        if built < 0:
            built = 0
        self.built_radius_chunks = built

    def fog_cap_blocks(self) -> Float64:
        # radial distance (blocks) at which the fog reaches FULL opacity.
        # SEE-THROUGH FIX: the cap is the RENDER-DISTANCE CUTOFF (not the
        # far end of the half-render fade band). Terrain past the cutoff
        # is drawn translucent (the anti-pop fade), which previously
        # showed through into the sky at "slightly further distances";
        # with the fog fully opaque AT the cutoff, the whole translucent
        # band hides behind it -- Minecraft-style horizon. While streaming
        # lags (fast flight, a freshly raised render distance) the smaller
        # meshed frontier binds, so newly appearing chunks still
        # materialize behind 100% fog. The extra MESH_MARGIN rings past
        # the cutoff remain as mesh hysteresis, so the fog wall no longer
        # pulses on chunk crossings.
        var b = self.built_radius_chunks
        if b < 0:
            b = 0
        var cap = Float64(b) * Float64(CHUNK_SIZE)
        var cutoff = Float64(self.render_dist_chunks) * Float64(CHUNK_SIZE)
        if cap > cutoff:
            cap = cutoff
        return cap

    def update(mut self, cam: Camera, delta_ms: Float64 = -1.0) raises:
        # per-frame streaming: edits ray -> unload -> generation ->
        # meshing -> cave remesh. Meshing runs every frame (columns whose
        # 8-neighborhood exists are meshed) so the world fills in while
        # the generation frontier is still expanding; the cave remesh
        # frontier keeps the near field's cave streams ready. The meshed
        # frontier is then read for the fog envelope
        # (shader_program.update) to cap itself behind it.
        #
        # ADAPTIVE BUDGETS: delta_ms (the last frame's duration, supplied
        # by main.mojo) scales the gen/mesh time budgets -- a fast frame
        # grants more streaming, a slow frame backs off. The fixed 4+4 ms
        # of the old code could eat 80% of a 100 FPS frame by themselves.
        ray_cast(self.voxel_handler, cam, self.grid)
        var (pcx, pcz) = self._camera_chunk(cam)
        if pcx != self.last_ccx or pcz != self.last_ccz:
            self._frontier_shrink(pcx, pcz)
        self._unload_rings(pcx, pcz)
        var gen_budget = GEN_BUDGET_MS
        var mesh_budget = MESH_BUDGET_MS
        if delta_ms > 0.0:
            var share = delta_ms * STREAM_SHARE
            if share < STREAM_SHARE_MIN_MS:
                share = STREAM_SHARE_MIN_MS
            if share > STREAM_SHARE_MAX_MS:
                share = STREAM_SHARE_MAX_MS
            gen_budget = share * 0.4
            mesh_budget = share * 0.6
        var _gen_done = self._gen_rings(pcx, pcz, gen_budget)
        var _mesh_done = self._mesh_rings(pcx, pcz, mesh_budget)
        var _ = self._cave_rings(pcx, pcz, mesh_budget)
        self._built_radius(pcx, pcz)
        self.stream_frames += 1

    def preload_area(mut self, cx: Int, cz: Int) raises:
        # synchronous initial load around the spawn column (no budgets).
        # Meshes preload_mesh_r() rings (the render distance + 1 for the
        # fade anchor, CAPPED at PRELOAD_MESH_RINGS) and generates one
        # ring beyond that (mesh neighborhoods); the remaining half-render
        # rings fill in via the background budgets within the first
        # seconds, behind the fog -- a high render distance never freezes
        # startup.
        var mesh_r = self.preload_mesh_r()
        var load_r = mesh_r + 1
        for r in range(0, load_r + 1):
            for k in range(ring_len(r)):
                var (dx, dz) = ring_cell(r, k)
                if grid_get(self.grid, cx + dx, cz + dz) < 0:
                    self.generate_column_at(cx + dx, cz + dz)
        for r in range(0, mesh_r + 1):
            for k in range(ring_len(r)):
                var (dx, dz) = ring_cell(r, k)
                self.mesh_column(cx + dx, cz + dz, True,
                                 r <= CAVE_MESH_CHUNKS)
        # the preloaded area is generated+meshed: the incremental
        # frontiers start from it (avoids re-verifying ~600 columns on
        # the first streamed frames; the first update() re-checks the
        # outermost ring only)
        self.last_ccx = cx
        self.last_ccz = cz
        self.gen_done_r = load_r
        self.mesh_done_r = mesh_r + 1
        self.cave_done_r = min(mesh_r, CAVE_MESH_CHUNKS) + 1
        self.unload_scan_due = True

    # ---- rendering ----

    def render(mut self, cam: Camera) raises:
        # camera-underground test (once per frame): the camera is "under"
        # when it sits below the carve-eligible depth (surface - crust) of
        # its own column. Caves are sealed by the crust everywhere, so
        # cave meshes are invisible from above ground and can be skipped
        # entirely; below ground they are drawn (nearby only).
        var cam_under = Float64(cam.position[1]) < get_height(
            self.gen_state, Int(floor(Float64(cam.position[0]))),
            Int(floor(Float64(cam.position[2])))
        ) - Float64(CAVE_TOP_MARGIN)
        var rd2 = self.render_dist2
        var cd2 = self.cave_dist2
        # half-render fade band: alpha 1 at the cutoff, 0 at its far edge
        var fade_lo = Float64(self.render_dist_chunks) * Float64(CHUNK_SIZE)
        var fade_hi = fade_lo + FADE_BLOCKS
        #
        # FOG-WALL CULL: the fog is fully opaque at the fog end (see
        # fog_cap_blocks / shader_program.update), so any chunk whose
        # NEAREST bounding-box point sits past it is invisible -- drawing
        # the translucent fade band beyond the cutoff was pure waste
        # (the SEE-THROUGH fix already made the fog opaque AT the
        # cutoff). Chunks appear as the fog end expands to reveal them,
        # exactly as before, minus the hidden draws (~9% of columns at
        # steady state, more while streaming lags).
        var fog_end = self.fog_cap_blocks()
        if fog_end < 1.0:
            fog_end = 1.0
        var fog_end2 = (fog_end + 1.0) * (fog_end + 1.0)
        #
        # RENDER-LOOP PERF: per column, (a) a single Chebyshev reject on
        # the camera-chunk distance (the draw sphere is bounded, so
        # columns outside it +1 ring cannot contribute), then (b) the
        # column's surf/cave chunk BITMASKS replace the 18-rec probe --
        # only chunks that actually carry mesh data are visited (a
        # typical column has 1-2 surface chunks and its cave chunks are
        # only iterated while the camera is underground).
        var cam_cx = Int(floor(Float64(cam.position[0]) / CHUNK_SIZE))
        var cam_cz = Int(floor(Float64(cam.position[2]) / CHUNK_SIZE))
        var ring_cap = Int(
            (sqrt(self.render_dist2) + Float64(CHUNK_SIZE))
            / Float64(CHUNK_SIZE)
        ) + 1
        for i in range(self.grid.col_count):
            var col = self.grid.cols[unsafe_offset=i]
            if not col.used:
                continue
            var dx = Int(col.cx) - cam_cx
            var dz = Int(col.cz) - cam_cz
            var ring = max(abs(dx), abs(dz))
            if ring > ring_cap:
                continue
            var mask = col.surf_mask
            if cam_under:
                mask |= col.cave_mask
            if mask == 0:
                continue
            var cx = Int(col.cx)
            var cz = Int(col.cz)
            var m = mask
            while m != 0:
                var low = m & (-m)          # lowest set bit
                var cy = bit_index_lowest(low)
                m ^= low
                var rec = col.recs[unsafe_offset=cy]
                rec_render(rec, cam, rd2, cam_under, cd2, cx, cy, cz,
                           fade_lo, fade_hi, fog_end2)

    # ---- voxel edits ----

    def grow_column(mut self, cx: Int, cz: Int, min_chunks: Int) raises:
        # grow a column's voxel storage upward (the player built above
        # the natural surface headroom). Storage-only: the freshly grown
        # range reads as implicit air, so no neighbor's border faces can
        # change here -- set_voxel's _rebuild_chunk_mesh/_rebuild_boundary
        # refresh whatever meshes the actual voxel write affects.
        var mc = min_chunks
        var slot = grid_get(self.grid, cx, cz)
        if slot < 0:
            return
        var col = self.grid.cols[unsafe_offset=slot]
        if mc <= Int(col.stored_chunks):
            return
        if mc > COL_CHUNKS:
            mc = COL_CHUNKS
        var new_bytes = mc * CHUNK_VOL
        var new_vox = mem_malloc_u8(new_bytes)
        mem_zero_bytes(new_vox, new_bytes)
        var old_bytes = Int(col.stored_chunks) * CHUNK_VOL
        mem_copy_bytes(new_vox, col.voxels, old_bytes)
        mem_free(col.voxels)
        self.grid.cols[unsafe_offset=slot].voxels = new_vox
        self.grid.cols[unsafe_offset=slot].stored_chunks = Int32(mc)

    def _rebuild_chunk_mesh(self, cx: Int, cy: Int, cz: Int) raises:
        var slot = grid_get(self.grid, cx, cz)
        if slot < 0:
            return
        var col = self.grid.cols[unsafe_offset=slot]
        if cy < 0 or cy >= COL_CHUNKS:
            return
        # edits happen within ray reach of the player, always inside the
        # cave-mesh radius, so rebuilt meshes keep their cave stream
        var ddx = cx - self.last_ccx
        var ddz = cz - self.last_ccz
        var want_caves = max(abs(ddx), abs(ddz)) <= CAVE_MESH_CHUNKS
        var nh = MeshNeighborhood(
            self.nh_scratch_ptrs, self.nh_scratch_stored,
            col.heights, col.heights, col.heights, col.heights,
            col.heights, col.heights, col.heights, col.heights,
            col.heights, col.cx, col.cz,
        )
        grid_fill_neighborhood(self.grid, nh, cx, cz)
        var rec = col.recs[unsafe_offset=cy]
        if rec.is_empty:
            return    # nothing solid in this vertical chunk: no mesh
        rec_build_mesh(rec, nh, cy, self.mesh_upload, want_caves)
        col.recs[unsafe_offset=cy] = rec
        # keep the per-column draw masks in sync with the rebuilt chunk
        var sm = self.grid.cols[unsafe_offset=slot].surf_mask
        var cm = self.grid.cols[unsafe_offset=slot].cave_mask
        if rec.surf_count > 0:
            sm |= 1 << cy
        else:
            sm &= ~(1 << cy)
        if rec.cave_count > 0:
            cm |= 1 << cy
        else:
            cm &= ~(1 << cy)
        self.grid.cols[unsafe_offset=slot].surf_mask = sm
        self.grid.cols[unsafe_offset=slot].cave_mask = cm
        if want_caves:
            self.grid.cols[unsafe_offset=slot].has_caves = True

    # ---- voxel edits (Minecraft-style digging / placing) ----

    def select_block(mut self, voxel_id: Int):
        # hotbar selection: the block type RMB places (keys 1..7 -> ids
        # SAND..WOOD, see main.mojo)
        if voxel_id >= SAND and voxel_id <= WOOD:
            self.voxel_handler.new_voxel_id = voxel_id

    def remove_voxel(mut self, wx: Int, wy: Int, wz: Int) raises -> Bool:
        # break the block at world cell (wx, wy, wz); returns True when a
        # voxel was actually removed. The bottom layer of the world is
        # unbreakable bedrock (like Minecraft -- the crack overlay never
        # progresses on it either).
        if wy == BEDROCK_Y:
            return False
        var cx = wx >> CHUNK_SHIFT
        var cy = wy >> CHUNK_SHIFT
        var cz = wz >> CHUNK_SHIFT
        var slot = grid_get(self.grid, cx, cz)
        if slot < 0:
            return False
        var col = self.grid.cols[unsafe_offset=slot]
        if cy >= Int(col.stored_chunks):
            return False
        var li = (wx & CHUNK_MASK) + CHUNK_SIZE * (wz & CHUNK_MASK) \
            + CHUNK_AREA * (wy & CHUNK_MASK)
        if col.voxels[unsafe_offset=cy * CHUNK_VOL + li] == 0:
            return False
        col.voxels[unsafe_offset=cy * CHUNK_VOL + li] = UInt8(0)
        self._rebuild_chunk_mesh(cx, cy, cz)
        self._rebuild_boundary(
            ivec3(wx & CHUNK_MASK, wy & CHUNK_MASK, wz & CHUNK_MASK),
            wx, wy, wz,
        )
        return True

    def place_voxel(mut self, wx: Int, wy: Int, wz: Int, voxel_id: Int,
                    player_feet: Vec3) raises -> Bool:
        # place `voxel_id` at world cell (wx, wy, wz): the cell must be
        # empty, loaded and inside the world bounds, and must not
        # intersect the player (Minecraft will not entomb you). Returns
        # True when a block was actually placed.
        if wy < 0 or wy >= WORLD_H * CHUNK_SIZE:
            return False
        if grid_voxel_id(self.grid, wx, wy, wz) != 0:
            return False    # not empty
        if _cell_hits_player(wx, wy, wz, player_feet):
            return False    # would overlap the player AABB
        var cx = wx >> CHUNK_SHIFT
        var cy = wy >> CHUNK_SHIFT
        var cz = wz >> CHUNK_SHIFT
        var slot = grid_get(self.grid, cx, cz)
        if slot < 0:
            return False
        var col = self.grid.cols[unsafe_offset=slot]
        if cy >= Int(col.stored_chunks):
            # built above the stored headroom: grow the column first
            self.grow_column(cx, cz, cy + 1)
            slot = grid_get(self.grid, cx, cz)
            col = self.grid.cols[unsafe_offset=slot]
        var li = (wx & CHUNK_MASK) + CHUNK_SIZE * (wz & CHUNK_MASK) \
            + CHUNK_AREA * (wy & CHUNK_MASK)
        col.voxels[unsafe_offset=cy * CHUNK_VOL + li] = UInt8(voxel_id)
        var rec = col.recs[unsafe_offset=cy]
        if rec.is_empty:
            rec.is_empty = False
            col.recs[unsafe_offset=cy] = rec
        self._rebuild_chunk_mesh(cx, cy, cz)
        self._rebuild_boundary(
            ivec3(wx & CHUNK_MASK, wy & CHUNK_MASK, wz & CHUNK_MASK),
            wx, wy, wz,
        )
        return True

    def update_interaction(mut self, bits: Int, lheld: Bool, rheld: Bool,
                           delta_ms: Float64, player_feet: Vec3) raises:
        # MINECRAFT-STYLE BLOCK INTERACTION, one frame at a time:
        #
        #   LMB (hold): DIG the targeted block. Progress accumulates on
        #     the current target only -- moving the aim to another block
        #     or releasing the button resets it, exactly like Minecraft's
        #     dig progress. When the per-type break time (settings.mojo
        #     BREAK_TIME_*) elapses the block pops, and while the button
        #     stays held digging continues on the next target behind it.
        #     The crack overlay (voxel_marker + the "crack" pipeline)
        #     renders handler.break_progress.
        #
        #   RMB (press): PLACE the selected hotbar block against the hit
        #     face. Holding the button re-places every PLACE_REPEAT_MS
        #     (Minecraft's 4 blocks / second auto-place).
        #
        # The ray target was refreshed by world.update() earlier in the
        # frame, so the handler holds the current hit.
        var h = self.voxel_handler
        var dt = delta_ms
        if dt < 0.0:
            dt = 0.0
        if dt > 250.0:
            dt = 250.0    # tab-out spike guard: progress must not jump

        # ---- RMB: place (press, then auto-repeat while held) ----
        var place_now = (bits & VKE_EVT_RCLICK) != 0
        if not place_now and rheld:
            h.place_timer -= dt
            if h.place_timer <= 0.0:
                place_now = True
        var attempted = place_now and h.voxel_id != 0
        if attempted:
            var px = Int(h.voxel_world_pos[0]) + Int(h.voxel_normal[0])
            var py = Int(h.voxel_world_pos[1]) + Int(h.voxel_normal[1])
            var pz = Int(h.voxel_world_pos[2]) + Int(h.voxel_normal[2])
            _ = self.place_voxel(px, py, pz, h.new_voxel_id, player_feet)
        if attempted or (bits & VKE_EVT_RCLICK) != 0:
            # a placement attempt (or a press with nothing in reach)
            # restarts the auto-repeat window; while the button is merely
            # held, the timer counts down toward the next attempt
            h.place_timer = PLACE_REPEAT_MS
        elif not rheld:
            h.place_timer = 0.0

        # ---- LMB: hold to dig ----
        var same = h.voxel_id != 0 \
            and Int(h.break_target[0]) == Int(h.voxel_world_pos[0]) \
            and Int(h.break_target[1]) == Int(h.voxel_world_pos[1]) \
            and Int(h.break_target[2]) == Int(h.voxel_world_pos[2])
        if lheld and h.voxel_id != 0:
            var wy = Int(h.voxel_world_pos[1])
            if not same:
                h.break_target = h.voxel_world_pos
                h.break_progress = 0.0
            if wy == BEDROCK_Y:
                h.break_progress = 0.0   # bedrock: never cracks, never pops
            else:
                h.break_progress += dt * 0.001 / break_time_for(h.voxel_id)
                if h.break_progress >= 1.0:
                    # the block pops; the next frame's ray cast targets
                    # the block behind it and digging continues while held
                    _ = self.remove_voxel(
                        Int(h.voxel_world_pos[0]), wy,
                        Int(h.voxel_world_pos[2]),
                    )
                    h.break_progress = 0.0
                    h.break_target = ivec3(-1, -1, -1)
        else:
            # released / no target: Minecraft resets the dig progress
            h.break_progress = 0.0
            h.break_target = ivec3(-1, -1, -1)
        self.voxel_handler = h

    def _rebuild_boundary(self, local_pos: IVec3, wx: Int, wy: Int,
                          wz: Int) raises:
        # a voxel on a chunk boundary also changes the neighbor chunk's
        # border faces: remesh the affected adjacent chunk
        var lx = Int(local_pos[0])
        var ly = Int(local_pos[1])
        var lz = Int(local_pos[2])
        if lx == 0:
            self._rebuild_chunk_mesh((wx - 1) >> CHUNK_SHIFT,
                                     wy >> CHUNK_SHIFT, wz >> CHUNK_SHIFT)
        elif lx == CHUNK_SIZE - 1:
            self._rebuild_chunk_mesh((wx + 1) >> CHUNK_SHIFT,
                                     wy >> CHUNK_SHIFT, wz >> CHUNK_SHIFT)
        if ly == 0:
            self._rebuild_chunk_mesh(wx >> CHUNK_SHIFT,
                                     (wy - 1) >> CHUNK_SHIFT,
                                     wz >> CHUNK_SHIFT)
        elif ly == CHUNK_SIZE - 1:
            self._rebuild_chunk_mesh(wx >> CHUNK_SHIFT,
                                     (wy + 1) >> CHUNK_SHIFT,
                                     wz >> CHUNK_SHIFT)
        if lz == 0:
            self._rebuild_chunk_mesh(wx >> CHUNK_SHIFT, wy >> CHUNK_SHIFT,
                                     (wz - 1) >> CHUNK_SHIFT)
        elif lz == CHUNK_SIZE - 1:
            self._rebuild_chunk_mesh(wx >> CHUNK_SHIFT, wy >> CHUNK_SHIFT,
                                     (wz + 1) >> CHUNK_SHIFT)

# ---- headless benchmark (VKE_BENCH=1) ----

    def bench_build(mut self, mut state: NoiseState, radius: Int) raises:
        # generate + mesh a finite (2r+1)^2 column region around the
        # origin; reports the same statistics as the old fixed world
        self.gen_state = state
        var t0 = vke_time_ns()
        for dz in range(-radius, radius + 1):
            for dx in range(-radius, radius + 1):
                self.generate_column_at(dx, dz)
        self.gen_ms = Int((vke_time_ns() - t0) / 1_000_000)

        var t1 = vke_time_ns()
        var total = 0
        var meshed = 0
        var sverts = 0
        var cverts = 0
        for i in range(self.grid.col_count):
            var col = self.grid.cols[unsafe_offset=i]
            var cx = Int(col.cx)
            var cz = Int(col.cz)
            var nh = MeshNeighborhood(
                self.nh_scratch_ptrs, self.nh_scratch_stored,
                col.heights, col.heights, col.heights, col.heights,
                col.heights, col.heights, col.heights, col.heights,
                col.heights, col.cx, col.cz,
            )
            grid_fill_neighborhood(self.grid, nh, cx, cz)
            var smask = 0
            var cmask = 0
            for cy in range(COL_CHUNKS):
                var rec = col.recs[unsafe_offset=cy]
                total += 1
                if rec.is_empty:
                    continue
                rec_build_mesh(rec, nh, cy, False, True)
                col.recs[unsafe_offset=cy] = rec
                if rec.surf_count > 0:
                    smask |= 1 << cy
                if rec.cave_count > 0:
                    cmask |= 1 << cy
                sverts += rec.surf_count
                cverts += rec.cave_count
                if rec.surf_count != 0 or rec.cave_count != 0:
                    meshed += 1
            self.grid.cols[unsafe_offset=i].surf_mask = smask
            self.grid.cols[unsafe_offset=i].cave_mask = cmask
            self.grid.cols[unsafe_offset=i].has_caves = True
        self.meshed_chunks = meshed
        self.total_vertices = sverts + cverts
        self.surface_vertices = sverts
        self.cave_vertices = cverts
        self.mesh_ms = Int((vke_time_ns() - t1) / 1_000_000)
