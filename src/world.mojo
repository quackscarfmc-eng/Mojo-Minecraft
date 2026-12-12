# world.mojo -- world container + build orchestration.
#
# EXTREME-SCALE UPDATE: the original built 800 chunks in (x, y, z) order,
# one chunk at a time (each chunk recomputing its columns' heights and
# re-evaluating cave noise per voxel). The world now holds 27,648 chunks
# (48 x 12 x 48) built COLUMN-MAJOR: for each (cx, cz) the whole 384-tall
# column of 12 chunks is generated in one pass (see terrain_gen.mojo),
# sharing the height pass and the cave-noise lattice.
#
# self.voxels stays one flat WORLD_VOL * CHUNK_VOL byte allocation
# (~864 MiB at the extreme scale); each Chunk stores its index instead of
# holding a numpy view. The list slot == chunk_index invariant
# (x + WORLD_W * z + WORLD_AREA * y) is preserved -- the voxel handler
# resolves owning chunks through that formula.
#
# A world-height Int32 heightmap (WORLD_BX x WORLD_BZ) is filled during
# generation: the chunk mesher uses it to split every chunk's faces into
# a SURFACE stream (drawn always) and a CAVE stream (drawn only while the
# camera is below the crust, see chunk.render), and world.render uses
# get_height() for the per-frame camera-underground test.
#
# VoxelHandler.update() lives here (as update_handler) because putting it
# inside the handler would create a world.mojo <-> voxel_handler.mojo
# import cycle (Mojo forbids circular imports).

from std.collections import List

from glm import IVec3
from noise import NoiseState
from world_objects.chunk import Chunk
from camera import Camera
from terrain_gen import (
    GenStats, generate_column, get_height, CAVE_LATTICE_VOL, CAVE_TOP_MARGIN,
)
from voxel_handler import (
    VoxelHandler, ray_cast, set_voxel, switch_mode,
)
from settings import (
    WORLD_W, WORLD_H, WORLD_D, WORLD_AREA, WORLD_VOL, CHUNK_VOL,
    CHUNK_AREA, CHUNK_SIZE, RENDER_DIST_DEFAULT, RENDER_DIST_CAVE,
    WORLD_BX, WORLD_BZ,
)
from vk import (
    vke_malloc_u8, vke_malloc_i32, vke_malloc_f32, vke_env_flag,
    vke_env_int, vke_time_ns,
)

struct World:
    var chunks: List[Chunk]
    var voxels: Pointer[UInt8, MutUntrackedOrigin]
    var heightmap: Pointer[Int32, MutUntrackedOrigin]  # natural terrain heights
    var voxel_handler: VoxelHandler
    # world-build statistics (filled by build_chunks; printed by VKE_BENCH)
    var gen_stats: GenStats
    var gen_ms: Int               # terrain generation time (ms)
    var mesh_ms: Int              # chunk meshing time (ms)
    var meshed_chunks: Int        # chunks with a non-empty mesh
    var total_vertices: Int       # chunk mesh vertices (x 4 B each)
    var surface_vertices: Int     # always-drawn (terrain skin) vertices
    var cave_vertices: Int        # cave-stream vertices (drawn underground)
    # render config, read from the environment ONCE (the original called
    # getenv per chunk per frame through vke_env_flag inside set_uniform)
    var render_dist2: Float64     # squared render distance for culling
    var cave_dist2: Float64       # squared render distance for cave chunks
    var gen_state: NoiseState     # for get_height() at render time

    def __init__(out self) raises:
        self.chunks = List[Chunk]()
        self.voxels = vke_malloc_u8(WORLD_VOL * CHUNK_VOL)
        self.heightmap = vke_malloc_i32(WORLD_BX * WORLD_BZ)
        self.voxel_handler = VoxelHandler()
        self.gen_stats = GenStats()
        self.gen_ms = 0
        self.mesh_ms = 0
        self.meshed_chunks = 0
        self.total_vertices = 0
        self.surface_vertices = 0
        self.cave_vertices = 0
        self.gen_state = NoiseState(1)
        var rd = Float64(RENDER_DIST_DEFAULT)
        try:
            var v = vke_env_int("VKE_RENDER_DIST")
            if v > 0:
                rd = Float64(v)
        except:
            pass
        self.render_dist2 = rd * rd
        self.cave_dist2 = Float64(RENDER_DIST_CAVE) * Float64(RENDER_DIST_CAVE)

    def build_chunks(mut self, mut state: NoiseState) raises:
        var t0 = vke_time_ns()

        # per-build scratch, reused by every column
        var heights = vke_malloc_i32(CHUNK_AREA)
        var lattice = vke_malloc_f32(CAVE_LATTICE_VOL)

        # create all chunk records in SLOT order. The list slot MUST equal
        # chunk_index (x + WORLD_W * z + WORLD_AREA * y): the voxel handler
        # resolves chunks[chunk_index] for edit rebuilds, and build_chunks
        # below clears is_empty on chunks[ci]. Iterating (x, y, z) instead
        # would scramble both (the original Python inserted at
        # chunks[chunk_index] directly for the same reason).
        for slot in range(WORLD_VOL):
            var x = slot % WORLD_W
            var z = (slot // WORLD_W) % WORLD_D
            var y = slot // WORLD_AREA
            self.chunks.append(Chunk(
                IVec3(Int32(x), Int32(y), Int32(z), Int32(0)), slot
            ))

        # column-major terrain generation; the per-column heights are kept
        # in the world heightmap for the surface/cave mesh split
        var total = WORLD_W * WORLD_D
        var done = 0
        var step = max(1, total // 10)
        # keep a copy of the noise state for get_height() at render time
        # (the perm tables are shared; only the rng stream diverges, and
        # get_height never consumes rng)
        self.gen_state = state
        for cz in range(WORLD_D):
            for cx in range(WORLD_W):
                var mask = generate_column(
                    state, self.voxels, heights, lattice, cx, cz,
                    self.gen_stats
                )
                if mask != 0:
                    for cy in range(WORLD_H):
                        if (mask >> cy) & 1 != 0:
                            var ci = cx + WORLD_W * cz + WORLD_AREA * cy
                            self.chunks[ci].is_empty = False
                # copy this column's heights into the world heightmap
                # (heights is filled in (z, x) row-major by generate_column)
                for z in range(CHUNK_SIZE):
                    var hrow = z * CHUNK_SIZE
                    var hmrow = (cz * CHUNK_SIZE + z) * WORLD_BX \
                        + cx * CHUNK_SIZE
                    for x in range(CHUNK_SIZE):
                        self.heightmap[unsafe_offset=hmrow + x] = \
                            heights[unsafe_offset=hrow + x]
                done += 1
                if done % step == 0:
                    print("world: terrain ", 100 * done // total, "% (",
                          done, "/", total, " columns)", sep="")

        self.gen_ms = Int((vke_time_ns() - t0) / 1_000_000)

    def build_chunk_mesh(mut self, upload: Bool) raises:
        # upload=False is the VKE_BENCH path: build all vertex data but
        # skip the GPU uploads (no Vulkan device needed).
        var t0 = vke_time_ns()
        var total = len(self.chunks)
        var step = max(1, total // 10)
        var meshed = 0
        var verts = 0
        var sverts = 0
        var cverts = 0
        for i in range(total):
            # all-air chunks have no faces of their own: skip entirely
            # (the original meshed every chunk and produced an empty one)
            if self.chunks[i].is_empty:
                continue
            self.chunks[i].build_mesh(self.voxels, self.heightmap, upload)
            sverts += self.chunks[i].mesh.surface.count
            cverts += self.chunks[i].mesh.cave.count
            if self.chunks[i].mesh.surface.count != 0 or (
                self.chunks[i].mesh.cave.count != 0
            ):
                meshed += 1
            if (i + 1) % step == 0:
                print("world: meshing ", 100 * (i + 1) // total, "% (",
                      meshed, " chunks meshed)", sep="")
        self.meshed_chunks = meshed
        self.total_vertices = sverts + cverts
        self.surface_vertices = sverts
        self.cave_vertices = cverts
        self.mesh_ms = Int((vke_time_ns() - t0) / 1_000_000)

        # VKE_DEBUG_VOXEL=1: report mesh state around the world center
        # (regression tripwire used by the headless break-block test)
        var dbg = False
        try:
            dbg = vke_env_flag("VKE_DEBUG_VOXEL")
        except:
            dbg = False
        if dbg:
            var with_handle = 0
            var nonzero_count = 0
            for i in range(len(self.chunks)):
                if self.chunks[i].mesh.surface.handle != 0 or (
                    self.chunks[i].mesh.cave.handle != 0
                ):
                    with_handle += 1
                if self.chunks[i].mesh.surface.count != 0 or (
                    self.chunks[i].mesh.cave.count != 0
                ):
                    nonzero_count += 1
            print(
                "[meshes] chunks=", len(self.chunks),
                " meshed=", meshed,
                " with_handle=", with_handle,
                " nonzero_count=", nonzero_count,
                " total_vertices=", self.total_vertices,
            )

    def update(mut self, cam: Camera) raises:
        # self.voxel_handler.update() -> ray_cast
        ray_cast(self.voxel_handler, cam, self.voxels)

    def render(mut self, cam: Camera) raises:
        # VKE_ONLY_CHUNK=<slot>: render exactly one chunk (debug isolation;
        # only active when the variable is explicitly set)
        var only = -1
        var dbg = False
        try:
            dbg = vke_env_flag("VKE_ONLY_CHUNK")
        except:
            dbg = False
        # camera-underground test (once per frame): the camera is "under"
        # when it sits below the carve-eligible depth (surface - crust) of
        # its own column. Caves are sealed by the crust everywhere, so
        # cave meshes are invisible from above ground and can be skipped
        # entirely; below ground they are drawn (nearby only).
        var cam_under = Float64(cam.position[1]) < get_height(
            self.gen_state, Int(cam.position[0]), Int(cam.position[2])
        ) - Float64(CAVE_TOP_MARGIN)
        if dbg:
            only = vke_env_int("VKE_ONLY_CHUNK")
            if only >= 0:
                self.chunks[only].render(
                    cam, self.render_dist2, cam_under, self.cave_dist2
                )
                return
        var rd2 = self.render_dist2
        var cd2 = self.cave_dist2
        for i in range(len(self.chunks)):
            self.chunks[i].render(cam, rd2, cam_under, cd2)

    def set_voxel(mut self, cam: Camera) raises:
        set_voxel(self.voxel_handler, self.chunks, self.voxels, self.heightmap)

    def switch_mode(mut self):
        switch_mode(self.voxel_handler)
