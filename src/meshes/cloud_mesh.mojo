# meshes/cloud_mesh.mojo -- translated from meshes/cloud_mesh.py
#
# INFINITE-WORLD UPDATE: the cloud layer is built around an arbitrary
# world noise-cell (center_cx, center_cz): cell (x, z) of the mesh maps
# to world cell (center_cx + x, center_cz + z) and the cloud noise is
# sampled at those WORLD coordinates, so the pattern is fixed in the
# world -- rebuilding the layer elsewhere only moves the covered window,
# never the clouds themselves. rebuild() replaces the GPU buffer in
# place (vke_mesh_create on first build, vke_mesh_replace after).
#
# vbo_format '3u2' (3 x uint16 per vertex) is provided to the shader as
# 3 x uint32 (VKE_VFMT_U32_3) -- see shaders/clouds.vert and README.
# Python's `visited` set becomes a bitmap, z_count_list becomes List[Int].

from std.collections import List

from meshes.base_mesh import BaseMesh
from noise import NoiseState, noise2
from settings import CLOUD_GRID, CLOUD_HEIGHT
from vk import (
    vke_scratch_u32, vke_mesh_create, vke_mesh_replace, vke_malloc_u8,
    vke_free,
)

# worst-case mesh size: CLOUD_GRID^2 cells * 6 verts * 3 u32
comptime CLOUD_MESH_MAX_U32 = CLOUD_GRID * CLOUD_GRID * 6 * 3


struct CloudMesh(ImplicitlyCopyable):
    var mesh: BaseMesh
    var created: Bool

    def __init__(out self):
        self.mesh = BaseMesh()
        self.created = False

    def rebuild(mut self, mut state: NoiseState, center_cx: Int,
                center_cz: Int) raises:
        # whole-layer rebuild around a new world cell center
        var cloud_data = vke_malloc_u8(CLOUD_GRID * CLOUD_GRID)
        self.gen_clouds(state, cloud_data, center_cx, center_cz)

        var mesh = vke_scratch_u32(CLOUD_MESH_MAX_U32 * 4)
        var count = self.build_mesh(cloud_data, mesh)
        vke_free(cloud_data)

        self.mesh.count = count
        if not self.created:
            self.mesh.handle = vke_mesh_create(mesh, count * 3 * 4, count)
            self.created = True
        else:
            vke_mesh_replace(self.mesh.handle, mesh, count * 3 * 4, count)

    def gen_clouds(self, mut state: NoiseState,
                   cloud_data: Pointer[UInt8, MutUntrackedOrigin],
                   center_cx: Int, center_cz: Int):
        # noise sampled at WORLD cell coordinates -> pattern fixed in world
        for x in range(CLOUD_GRID):
            var wx = 0.13 * Float64(center_cx + x)
            for z in range(CLOUD_GRID):
                var wz = 0.13 * Float64(center_cz + z)
                if noise2(state, wx, wz) < 0.2:
                    continue
                cloud_data[unsafe_offset=x + CLOUD_GRID * z] = 1

    def build_mesh(self,
                   cloud_data: Pointer[UInt8, MutUntrackedOrigin],
                   mesh: Pointer[UInt32, MutUntrackedOrigin]) raises -> Int:
        var index = 0
        var width = CLOUD_GRID
        var depth = CLOUD_GRID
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

        vke_free(visited)
        return index // 3

    def render(self) raises:
        self.mesh.render()
