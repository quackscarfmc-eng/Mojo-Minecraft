# world.mojo -- streamed infinite world container.
#
# INFINITE-WORLD REWRITE. The old engine allocated one flat 905M-voxel
# array for a fixed 48x12x48 chunk grid and built all 27,648 chunks at
# startup. This world is endless:
#
#   * voxel storage lives in worldgrid.WorldGrid -- a dynamically grown
#     pool of chunk columns (32 x 384 x 32 voxels each) addressed by an
#     (cx, cz) hash table, with columns generated on demand and freed
#     when they fall out of range;
#   * update() streams around the camera: generates columns out to
#     render_dist + LOAD_MARGIN (nearest ring first, under a per-frame
#     time budget), meshes chunks out to render_dist once their full
#     8-neighborhood of voxel data exists, and frees columns beyond a
#     hysteresis ring;
#   * the render distance is a live setting (ESC menu, 2..32 chunks) --
#     raising it starts loading the new rings, lowering it trims them;
#   * terrain shape is a pure function of (seed, x, z) with per-column
#     RNG (terrain_gen.mojo), so generation order never changes the world;
#   * get_height() is still used once per frame for the camera-underground
#     test that switches the cave mesh streams on and off.
#
# Voxel edits resolve their target chunk through the grid and rebuild
# only the affected chunk meshes (plus boundary neighbors).

from std.math import floor
from std.sys import size_of
from std.ffi import external_call, c_size_t

from glm import IVec3
from noise import NoiseState
from camera import Camera
from terrain_gen import (
    GenStats, generate_column, get_height, CAVE_LATTICE_VOL, CAVE_TOP_MARGIN,
)
from voxel_handler import VoxelHandler, ray_cast
from worldgrid import (
    WorldGrid, ChunkColumn, ChunkRec, MeshNeighborhood, grid_get, grid_place,
    grid_remove, grid_voxel_id, grid_is_solid, grid_fill_neighborhood,
    COL_CHUNKS, COL_MAX_BYTES, _malloc_i32, _zero_bytes,
)
from world_objects.chunk import rec_build_mesh, rec_render, rec_reset
from settings import (
    CHUNK_SIZE, CHUNK_AREA, CHUNK_VOL, CHUNK_SHIFT, CHUNK_MASK, WORLD_H,
    RENDER_DIST_CHUNKS_DEFAULT, RENDER_DIST_CHUNKS_MIN,
    RENDER_DIST_CHUNKS_MAX, LOAD_MARGIN_CHUNKS, UNLOAD_MARGIN_CHUNKS,
    RENDER_DIST_CAVE, GEN_BUDGET_MS, MESH_BUDGET_MS, UNLOAD_PER_FRAME,
    SEED_DEFAULT, DIRT,
)
from vk import (
    vke_malloc_u8, vke_malloc_i32, vke_malloc_f32, vke_env_flag,
    vke_env_int, vke_time_ns,
)

def _ms_since(t0: Int) raises -> Float64:
    return Float64(vke_time_ns() - t0) / 1_000_000.0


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
    var render_dist2: Float64     # squared render distance for culling
    var cave_dist2: Float64       # squared render distance for cave chunks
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
        self.nh_scratch_ptrs = external_call[
            "malloc",
            Pointer[Pointer[UInt8, MutUntrackedOrigin], MutUntrackedOrigin],
        ](c_size_t(9 * 8))
        self.nh_scratch_stored = _malloc_i32(9)
        self.gen_stats = GenStats()
        self.gen_ms = 0
        self.mesh_ms = 0
        self.meshed_chunks = 0
        self.total_vertices = 0
        self.surface_vertices = 0
        self.cave_vertices = 0
        self.render_dist_chunks = RENDER_DIST_CHUNKS_DEFAULT
        var rd = Float64(RENDER_DIST_CHUNKS_DEFAULT)
        try:
            var v = vke_env_int("VKE_RENDER_DIST")
            if v > 0:
                if v < RENDER_DIST_CHUNKS_MIN:
                    v = RENDER_DIST_CHUNKS_MIN
                if v > RENDER_DIST_CHUNKS_MAX:
                    v = RENDER_DIST_CHUNKS_MAX
                self.render_dist_chunks = v
                rd = Float64(v)
        except:
            pass
        self.render_dist2 = (rd * CHUNK_SIZE + CHUNK_SIZE) * \
            (rd * CHUNK_SIZE + CHUNK_SIZE)
        self.cave_dist2 = Float64(RENDER_DIST_CAVE) * Float64(RENDER_DIST_CAVE)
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
        var rb = Float64(chunks) * Float64(CHUNK_SIZE) + Float64(CHUNK_SIZE)
        self.render_dist2 = rb * rb

    # ---- column lifecycle ----

    def generate_column_at(mut self, cx: Int, cz: Int) raises:
        # generate one chunk column into fresh buffers and insert it
        var col = ChunkColumn()
        external_call["free", NoneType](col.voxels)
        external_call["free", NoneType](col.heights)
        external_call["free", NoneType](col.recs)
        col.cx = Int32(cx)
        col.cz = Int32(cz)
        col.voxels = vke_malloc_u8(COL_MAX_BYTES)
        col.heights = vke_malloc_i32(CHUNK_AREA)
        col.recs = external_call[
            "malloc", Pointer[ChunkRec, MutUntrackedOrigin]
        ](c_size_t(size_of[ChunkRec]() * COL_CHUNKS))
        # zero the voxel buffer (air above the surface is implicit) and
        # the record array (all handles 0 / empty)
        _zero_bytes(col.voxels, COL_MAX_BYTES)
        var rb = col.recs.unsafe_bitcast[UInt8]()
        for i in range(size_of[ChunkRec]() * COL_CHUNKS):
            rb[unsafe_offset=i] = 0

        var lattice = vke_malloc_f32(CAVE_LATTICE_VOL)
        var mask = generate_column(
            self.gen_state, col, col.heights, lattice, self.seed,
            self.gen_stats
        )
        external_call["free", NoneType](lattice)

        # create the chunk records (empty until meshed)
        for cy in range(COL_CHUNKS):
            var rec = col.recs[unsafe_offset=cy]
            rec_reset(rec, cx, cy, cz)
            col.recs[unsafe_offset=cy] = rec
            if (mask >> cy) & 1 != 0:
                rec.is_empty = False
                col.recs[unsafe_offset=cy] = rec

        grid_place(self.grid, cx, cz, col)

    def mesh_column(mut self, cx: Int, cz: Int, upload: Bool) raises:
        # mesh every non-empty chunk of one column (neighbors must exist)
        var slot = grid_get(self.grid, cx, cz)
        if slot < 0:
            return
        var col = self.grid.cols[unsafe_offset=slot]
        if col.meshed:
            return
        var up = upload and self.mesh_upload
        var nh = MeshNeighborhood(
            self.nh_scratch_ptrs, self.nh_scratch_stored,
            col.heights, col.cx, col.cz
        )
        grid_fill_neighborhood(self.grid, nh, cx, cz)
        for cy in range(COL_CHUNKS):
            var rec = col.recs[unsafe_offset=cy]
            if rec.is_empty:
                continue
            rec_build_mesh(rec, nh, cy, up)
            col.recs[unsafe_offset=cy] = rec
        self.grid.cols[unsafe_offset=slot].meshed = True

    # ---- streaming ----

    def _gen_rings(mut self, cam: Camera, budget_ms: Float64) raises -> Bool:
        # generate columns nearest-first out to LOAD_R; True when complete
        var t0 = vke_time_ns()
        var pcx = Int(floor(Float64(cam.position[0]) / CHUNK_SIZE))
        var pcz = Int(floor(Float64(cam.position[2]) / CHUNK_SIZE))
        var load_r = self.render_dist_chunks + LOAD_MARGIN_CHUNKS
        for r in range(0, load_r + 1):
            for dz in range(-r, r + 1):
                for dx in range(-r, r + 1):
                    if max(abs(dx), abs(dz)) != r:
                        continue
                    if grid_get(self.grid, pcx + dx, pcz + dz) < 0:
                        self.generate_column_at(pcx + dx, pcz + dz)
                        self.stream_cols_gen += 1
                        if _ms_since(t0) >= budget_ms:
                            return False
        return True

    def _mesh_rings(mut self, cam: Camera, budget_ms: Float64) raises -> Bool:
        # mesh columns nearest-first out to the render distance; a column
        # is meshable once all 8 neighbors are generated. True when done.
        var t0 = vke_time_ns()
        var pcx = Int(floor(Float64(cam.position[0]) / CHUNK_SIZE))
        var pcz = Int(floor(Float64(cam.position[2]) / CHUNK_SIZE))
        var rd = self.render_dist_chunks
        for r in range(0, rd + 1):
            for dz in range(-r, r + 1):
                for dx in range(-r, r + 1):
                    if max(abs(dx), abs(dz)) != r:
                        continue
                    var cx = pcx + dx
                    var cz = pcz + dz
                    var slot = grid_get(self.grid, cx, cz)
                    if slot < 0:
                        continue
                    var col = self.grid.cols[unsafe_offset=slot]
                    if col.meshed:
                        continue
                    # full 8-neighborhood required (border voxels + AO)
                    var ok = True
                    for nz in range(-1, 2):
                        for nx in range(-1, 2):
                            if grid_get(self.grid, cx + nx, cz + nz) < 0:
                                ok = False
                    if not ok:
                        continue
                    self.mesh_column(cx, cz, True)
                    self.stream_chunks_meshed += 1
                    if _ms_since(t0) >= budget_ms:
                        return False
        return True

    def _unload_rings(mut self, cam: Camera) raises:
        # free columns beyond the load radius (+ hysteresis ring); at most
        # UNLOAD_PER_FRAME per frame so mesh-free fence waits stay short
        var pcx = Int(floor(Float64(cam.position[0]) / CHUNK_SIZE))
        var pcz = Int(floor(Float64(cam.position[2]) / CHUNK_SIZE))
        var limit = self.render_dist_chunks + LOAD_MARGIN_CHUNKS \
            + UNLOAD_MARGIN_CHUNKS
        var freed = 0
        var i = 0
        while i < self.grid.col_count:
            var col = self.grid.cols[unsafe_offset=i]
            if col.used:
                var ddx = Int(col.cx) - pcx
                var ddz = Int(col.cz) - pcz
                if max(abs(ddx), abs(ddz)) > limit:
                    grid_remove(self.grid, Int(col.cx), Int(col.cz))
                    freed += 1
                    self.stream_cols_freed += 1
                    if freed >= UNLOAD_PER_FRAME:
                        return
                    continue    # re-scan this slot (a free slot moved in)
            i += 1

    def update(mut self, cam: Camera) raises:
        # per-frame streaming: edits ray -> unload -> generation -> meshing.
        # Meshing runs every frame (columns whose 8-neighborhood exists are
        # meshed) so the world fills in while the generation frontier is
        # still expanding.
        ray_cast(self.voxel_handler, cam, self.grid)
        self._unload_rings(cam)
        var _gen_done = self._gen_rings(cam, GEN_BUDGET_MS)
        var _mesh_done = self._mesh_rings(cam, MESH_BUDGET_MS)
        self.stream_frames += 1

    def preload_area(mut self, cx: Int, cz: Int) raises:
        # synchronous initial load around the spawn column (no budgets)
        var load_r = self.render_dist_chunks + LOAD_MARGIN_CHUNKS
        for r in range(0, load_r + 1):
            for dz in range(-r, r + 1):
                for dx in range(-r, r + 1):
                    if max(abs(dx), abs(dz)) != r:
                        continue
                    if grid_get(self.grid, cx + dx, cz + dz) < 0:
                        self.generate_column_at(cx + dx, cz + dz)
        for r in range(0, self.render_dist_chunks + 1):
            for dz in range(-r, r + 1):
                for dx in range(-r, r + 1):
                    if max(abs(dx), abs(dz)) != r:
                        continue
                    self.mesh_column(cx + dx, cz + dz, True)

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
        for i in range(self.grid.col_count):
            var col = self.grid.cols[unsafe_offset=i]
            if not col.used:
                continue
            var cx = Int(col.cx)
            var cz = Int(col.cz)
            for cy in range(COL_CHUNKS):
                var rec = col.recs[unsafe_offset=cy]
                rec_render(rec, cam, rd2, cam_under, cd2, cx, cy, cz)

    # ---- voxel edits ----

    def grow_column(mut self, cx: Int, cz: Int, min_chunks: Int) raises:
        # grow a column's voxel storage upward (player built above the
        # natural surface headroom); neighbors' boundary meshes are
        # refreshed because their border reads changed
        var mc = min_chunks
        var slot = grid_get(self.grid, cx, cz)
        if slot < 0:
            return
        var col = self.grid.cols[unsafe_offset=slot]
        if mc <= Int(col.stored_chunks):
            return
        if mc > COL_CHUNKS:
            mc = COL_CHUNKS
        var new_vox = vke_malloc_u8(COL_MAX_BYTES)
        _zero_bytes(new_vox, COL_MAX_BYTES)
        var old_bytes = Int(col.stored_chunks) * CHUNK_VOL
        var _r = external_call["memcpy", c_size_t](
            new_vox, col.voxels, c_size_t(old_bytes)
        )
        external_call["free", NoneType](col.voxels)
        self.grid.cols[unsafe_offset=slot].voxels = new_vox
        self.grid.cols[unsafe_offset=slot].stored_chunks = Int32(mc)
        # mark the column (and its 4 side neighbors) for a rebuild pass:
        # simplest correct behavior is to remesh the affected columns
        # right away
        self.mesh_column(cx, cz, True)
        self.mesh_column(cx + 1, cz, True)
        self.mesh_column(cx - 1, cz, True)
        self.mesh_column(cx, cz + 1, True)
        self.mesh_column(cx, cz - 1, True)

    def _rebuild_chunk_mesh(self, cx: Int, cy: Int, cz: Int) raises:
        var slot = grid_get(self.grid, cx, cz)
        if slot < 0:
            return
        var col = self.grid.cols[unsafe_offset=slot]
        if cy < 0 or cy >= COL_CHUNKS:
            return
        var nh = MeshNeighborhood(
            self.nh_scratch_ptrs, self.nh_scratch_stored,
            col.heights, col.cx, col.cz
        )
        grid_fill_neighborhood(self.grid, nh, cx, cz)
        var rec = col.recs[unsafe_offset=cy]
        rec_build_mesh(rec, nh, cy, self.mesh_upload)
        col.recs[unsafe_offset=cy] = rec

    def set_voxel(mut self) raises:
        # apply the pending voxel interaction (world.set_voxel ->
        # handler.add/remove in the original port)
        var h = self.voxel_handler
        if h.voxel_id == 0:
            return

        if h.interaction_mode:
            # ---- add a voxel against the hit face's normal ----
            var wx = Int(h.voxel_world_pos[0]) + Int(h.voxel_normal[0])
            var wy = Int(h.voxel_world_pos[1]) + Int(h.voxel_normal[1])
            var wz = Int(h.voxel_world_pos[2]) + Int(h.voxel_normal[2])
            if wy < 0 or wy >= WORLD_H * CHUNK_SIZE:
                return
            var cx = wx >> CHUNK_SHIFT
            var cy = wy >> CHUNK_SHIFT
            var cz = wz >> CHUNK_SHIFT
            var slot = grid_get(self.grid, cx, cz)
            if slot < 0:
                return
            var col = self.grid.cols[unsafe_offset=slot]
            if grid_voxel_id(self.grid, wx, wy, wz) != 0:
                return    # not empty
            if cy >= Int(col.stored_chunks):
                # built above the stored headroom: grow the column first
                self.grow_column(cx, cz, cy + 1)
                slot = grid_get(self.grid, cx, cz)
                col = self.grid.cols[unsafe_offset=slot]
            var li = (wx & CHUNK_MASK) + CHUNK_SIZE * (wz & CHUNK_MASK) \
                + CHUNK_AREA * (wy & CHUNK_MASK)
            col.voxels[unsafe_offset=cy * CHUNK_VOL + li] = UInt8(h.new_voxel_id)
            var rec = col.recs[unsafe_offset=cy]
            if rec.is_empty:
                rec.is_empty = False
                col.recs[unsafe_offset=cy] = rec
            self._rebuild_chunk_mesh(cx, cy, cz)
            self._rebuild_boundary(h.voxel_local_pos, wx, wy, wz)
        else:
            # ---- remove the targeted voxel ----
            var wx = Int(h.voxel_world_pos[0])
            var wy = Int(h.voxel_world_pos[1])
            var wz = Int(h.voxel_world_pos[2])
            var cx = Int(h.chunk_cx)
            var cy = Int(h.chunk_cy)
            var cz = Int(h.chunk_cz)
            var slot = grid_get(self.grid, cx, cz)
            if slot < 0:
                return
            var col = self.grid.cols[unsafe_offset=slot]
            var li = (wx & CHUNK_MASK) + CHUNK_SIZE * (wz & CHUNK_MASK) \
                + CHUNK_AREA * (wy & CHUNK_MASK)
            col.voxels[unsafe_offset=cy * CHUNK_VOL + li] = UInt8(0)
            self._rebuild_chunk_mesh(cx, cy, cz)
            self._rebuild_boundary(h.voxel_local_pos, wx, wy, wz)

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

    def switch_mode(mut self):
        self.voxel_handler.interaction_mode = \
            not self.voxel_handler.interaction_mode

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
        var verts = 0
        var sverts = 0
        var cverts = 0
        for i in range(self.grid.col_count):
            var col = self.grid.cols[unsafe_offset=i]
            var cx = Int(col.cx)
            var cz = Int(col.cz)
            var nh = MeshNeighborhood(
                self.nh_scratch_ptrs, self.nh_scratch_stored,
                col.heights, col.cx, col.cz
            )
            grid_fill_neighborhood(self.grid, nh, cx, cz)
            for cy in range(COL_CHUNKS):
                var rec = col.recs[unsafe_offset=cy]
                total += 1
                if rec.is_empty:
                    continue
                rec_build_mesh(rec, nh, cy, False)
                col.recs[unsafe_offset=cy] = rec
                sverts += rec.surf_count
                cverts += rec.cave_count
                if rec.surf_count != 0 or rec.cave_count != 0:
                    meshed += 1
        self.meshed_chunks = meshed
        self.total_vertices = sverts + cverts
        self.surface_vertices = sverts
        self.cave_vertices = cverts
        self.mesh_ms = Int((vke_time_ns() - t1) / 1_000_000)
