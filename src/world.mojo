# world.mojo -- translated from world.py
#
# self.voxels (np.empty([WORLD_VOL, CHUNK_VOL], dtype='uint8')) becomes
# one flat WORLD_VOL * CHUNK_VOL byte allocation; each Chunk stores its
# index instead of holding a numpy view.
#
# VoxelHandler.update() lives here (as update_handler) because putting it
# inside the handler would create a world.mojo <-> voxel_handler.mojo
# import cycle (Mojo forbids circular imports).

from std.collections import List

from glm import IVec3
from noise import NoiseState
from world_objects.chunk import Chunk
from camera import Camera
from voxel_handler import (
    VoxelHandler, ray_cast, set_voxel, switch_mode,
)
from settings import WORLD_W, WORLD_H, WORLD_D, WORLD_AREA, WORLD_VOL, CHUNK_VOL
from vk import vke_malloc_u8, vke_env_flag, vke_env_int

struct World:
    var chunks: List[Chunk]
    var voxels: Pointer[UInt8, MutUntrackedOrigin]
    var voxel_handler: VoxelHandler

    def __init__(out self) raises:
        self.chunks = List[Chunk]()
        self.voxels = vke_malloc_u8(WORLD_VOL * CHUNK_VOL)
        self.voxel_handler = VoxelHandler()

    def build_chunks(mut self, mut state: NoiseState) raises:
        # Phase 1: terrain generation in the ORIGINAL (x, y, z) iteration
        # order. The terrain RNG stream is sequential (set_voxel_id /
        # place_tree consume rand01 in iteration order), so the generated
        # world (tree placement, block variation) is only identical to the
        # original Python game if this loop order is preserved exactly.
        var generated = List[Chunk]()
        for x in range(WORLD_W):
            for y in range(WORLD_H):
                for z in range(WORLD_D):
                    var chunk_index = x + WORLD_W * z + WORLD_AREA * y
                    var chunk = Chunk(
                        IVec3(Int32(x), Int32(y), Int32(z), Int32(0)), chunk_index
                    )

                    # build_voxels writes this chunk's voxel segment
                    # (replaces `chunk.voxels = self.voxels[chunk_index]`)
                    chunk.build_voxels(state, self.voxels)

                    generated.append(chunk)

        # Phase 2: assemble the chunk list so that list slot == chunk_index
        # (x + WORLD_W * z + WORLD_AREA * y), like the original Python's
        # `self.chunks[chunk_index] = chunk` slot assignment. The voxel
        # handler resolves a voxel's chunk via that formula
        # (remove_voxel / add_voxel / rebuild_adjacent_chunks), so the list
        # slot MUST equal chunk_index or the wrong chunk gets rebuilt.
        # Grid (x, y, z) sits at generation-order position
        # (x * WORLD_H + y) * WORLD_D + z.
        for i in range(WORLD_VOL):
            var x = i % WORLD_W
            var z = (i // WORLD_W) % WORLD_D
            var y = i // WORLD_AREA
            var gen_pos = (x * WORLD_H + y) * WORLD_D + z
            self.chunks.append(generated[gen_pos])

    def build_chunk_mesh(mut self) raises:
        for i in range(len(self.chunks)):
            self.chunks[i].build_mesh(self.voxels)
        # VKE_DEBUG_VOXEL=1: report how many chunk meshes actually hold
        # data (handle != 0), plus the state of the chunks around the
        # world center used by the headless break-block test
        var dbg = False
        try:
            dbg = vke_env_flag("VKE_DEBUG_VOXEL")
        except:
            dbg = False
        if dbg:
            var with_handle = 0
            var nonzero_count = 0
            for i in range(len(self.chunks)):
                if self.chunks[i].mesh.mesh.handle != 0:
                    with_handle += 1
                if self.chunks[i].mesh.mesh.count != 0:
                    nonzero_count += 1
            print(
                "[meshes] chunks=", len(self.chunks),
                " with_handle=", with_handle,
                " nonzero_count=", nonzero_count,
            )
            for i in range(len(self.chunks)):
                var p = self.chunks[i].position
                if Int(p[0]) == 10 and Int(p[2]) in (9, 10):
                    print(
                        "[meshes] chunk(", p[0], ",", p[1], ",", p[2], ") idx=", i,
                        " count=", self.chunks[i].mesh.mesh.count,
                        " handle=", self.chunks[i].mesh.mesh.handle,
                        " is_empty=", self.chunks[i].is_empty,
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
        if dbg:
            only = vke_env_int("VKE_ONLY_CHUNK")
            if only >= 0:
                self.chunks[only].render(cam)
                return
        for i in range(len(self.chunks)):
            self.chunks[i].render(cam)

    def set_voxel(mut self, cam: Camera) raises:
        set_voxel(self.voxel_handler, self.chunks, self.voxels)

    def switch_mode(mut self):
        switch_mode(self.voxel_handler)
