# meshes/cloud_mesh.mojo -- translated from meshes/cloud_mesh.py
#
# vbo_format '3u2' (3 x uint16 per vertex) is provided to the shader as
# 3 x uint32 (VKE_VFMT_U32_3) -- see shaders/clouds.vert and README.
# Python's `visited` set becomes a bitmap, z_count_list becomes List[Int].

from std.collections import List

from meshes.base_mesh import BaseMesh
from noise import NoiseState, noise2
from settings import (
    CHUNK_SIZE, CHUNK_AREA, WORLD_W, WORLD_D, WORLD_AREA, CLOUD_HEIGHT,
)
from vk import vke_scratch_u32, vke_mesh_create, vke_malloc_u8

# worst-case mesh size, as in the original: WORLD_AREA * CHUNK_AREA * 6 * 3
comptime CLOUD_MESH_MAX_U32 = WORLD_AREA * CHUNK_AREA * 6 * 3
comptime CLOUD_GRID_W = WORLD_W * CHUNK_SIZE
comptime CLOUD_GRID_D = WORLD_D * CHUNK_SIZE

struct CloudMesh(ImplicitlyCopyable):
    var mesh: BaseMesh

    def __init__(out self):
        self.mesh = BaseMesh()

    def get_vertex_data(mut self, state: NoiseState) raises -> Int:
        var cloud_data = vke_malloc_u8(WORLD_AREA * CHUNK_SIZE * CHUNK_SIZE)
        self.gen_clouds(state, cloud_data)
        var count = self.build_mesh(cloud_data)
        self.mesh.count = count
        return count

    def gen_clouds(self, state: NoiseState,
                   cloud_data: Pointer[UInt8, MutUntrackedOrigin]):
        for x in range(WORLD_W * CHUNK_SIZE):
            for z in range(WORLD_D * CHUNK_SIZE):
                if noise2(state, 0.13 * Float64(x), 0.13 * Float64(z)) < 0.2:
                    continue
                cloud_data[unsafe_offset=x + WORLD_W * CHUNK_SIZE * z] = 1

    def build_mesh(self,
                   cloud_data: Pointer[UInt8, MutUntrackedOrigin]) raises -> Int:
        var mesh = vke_scratch_u32(CLOUD_MESH_MAX_U32 * 4)
        var index = 0
        var width = CLOUD_GRID_W
        var depth = CLOUD_GRID_D
        var y = CLOUD_HEIGHT
        # visited bitmap replaces Python's `visited` set
        var visited = vke_malloc_u8(width * depth)
        for i in range(width * depth):
            visited[unsafe_offset=i] = 0

        for z in range(depth):
            for x in range(width):
                var idx = x + width * z
                if Int(cloud_data[unsafe_offset=idx]) == 0 or Int(visited[unsafe_offset=idx]) != 0:
                    continue

                # find number of continuous quads along x
                var x_count = 1
                idx = (x + x_count) + width * z
                while x + x_count < width and (
                    Int(cloud_data[unsafe_offset=idx]) != 0
                    and Int(visited[unsafe_offset=idx]) == 0
                ):
                    x_count += 1
                    idx = (x + x_count) + width * z

                # find the number of continuous quads along z for each x
                var z_count_list = List[Int]()
                for ix in range(x_count):
                    var z_count = 1
                    idx = (x + ix) + width * (z + z_count)
                    while (z + z_count) < depth and (
                        Int(cloud_data[unsafe_offset=idx]) != 0
                        and Int(visited[unsafe_offset=idx]) == 0
                    ):
                        z_count += 1
                        idx = (x + ix) + width * (z + z_count)
                    z_count_list.append(z_count)

                # find min count z to form a large quad
                var z_count = 1
                if len(z_count_list) > 0:
                    z_count = z_count_list[0]
                    for i in range(len(z_count_list)):
                        if z_count_list[i] < z_count:
                            z_count = z_count_list[i]

                # mark all unit quads of the large quad as visited
                for ix in range(x_count):
                    for iz in range(z_count):
                        visited[unsafe_offset=(x + ix) + width * (z + iz)] = 1

                var v0x = x
                var v1x = x + x_count
                var v2x = x + x_count
                var v3x = x
                var v1z = z + z_count
                var v2z = z
                var v3z = z + z_count

                # for vertex in (v0, v1, v2, v0, v3, v1):
                for j in range(6):
                    var vx = v0x  # j = 0 and j = 3
                    var vz = z
                    if j == 1 or j == 5:
                        vx = v1x
                        vz = v1z
                    elif j == 2:
                        vx = v2x
                        vz = v2z
                    elif j == 4:
                        vx = v3x
                        vz = v3z
                    mesh[unsafe_offset=index] = UInt32(vx)
                    mesh[unsafe_offset=index + 1] = UInt32(y)
                    mesh[unsafe_offset=index + 2] = UInt32(vz)
                    index += 3

        return index // 3

    def create(mut self, state: NoiseState) raises:
        var count = self.get_vertex_data(state)
        self.mesh.count = count
        # 3 uint32s (x, y, z) per vertex -- the upload must cover the
        # whole vertex array, not just one uint32 per vertex
        var data = vke_scratch_u32(count * 3 * 4)
        self.mesh.handle = vke_mesh_create(data, count * 3 * 4, count)

    def render(self) raises:
        self.mesh.render()
