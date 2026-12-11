# world_objects/chunk.mojo -- translated from world_objects/chunk.py
#
# `self.voxels` (a numpy view into the world's voxel array) becomes the
# pair (chunk_index, world.voxels pointer): Mojo pointers don't slice
# like numpy views, so all access goes through the world buffer +
# chunk_index * CHUNK_VOL offset (identical memory layout).

from glm import Vec3, Mat4, IVec3, vec3, mat4_translate
from frustum import frustum_is_on_frustum
from camera import Camera
from meshes.chunk_mesh import ChunkMesh
from noise import NoiseState
from terrain_gen import set_voxel_id, get_height_int
from settings import CHUNK_SIZE, CHUNK_VOL
from vk import vke_scratch_f32, vke_push_model, vke_env_flag, vke_env_int


struct Chunk(ImplicitlyCopyable):
    var position: IVec3
    var m_model: Mat4
    var center: Vec3
    var mesh: ChunkMesh
    var is_empty: Bool
    var chunk_index: Int

    def __init__(out self, position: IVec3, chunk_index: Int):
        self.position = position
        # glm.translate(glm.mat4(), glm.vec3(position) * CHUNK_SIZE)
        var t = vec3(
            Float32(Int(position[0])) * Float32(CHUNK_SIZE),
            Float32(Int(position[1])) * Float32(CHUNK_SIZE),
            Float32(Int(position[2])) * Float32(CHUNK_SIZE),
        )
        self.m_model = mat4_translate(t)
        self.is_empty = True
        self.chunk_index = chunk_index

        # (glm.vec3(position) + 0.5) * CHUNK_SIZE
        self.center = vec3(
            (Float32(position[0]) + 0.5) * Float32(CHUNK_SIZE),
            (Float32(position[1]) + 0.5) * Float32(CHUNK_SIZE),
            (Float32(position[2]) + 0.5) * Float32(CHUNK_SIZE),
        )
        self.mesh = ChunkMesh()

    def get_model_matrix(self) -> Mat4:
        return mat4_translate(vec3(
            Float32(Int(self.position[0])) * Float32(CHUNK_SIZE),
            Float32(Int(self.position[1])) * Float32(CHUNK_SIZE),
            Float32(Int(self.position[2])) * Float32(CHUNK_SIZE),
        ))

    def set_uniform(self) raises:
        # program['m_model'].write(...) -> push constant
        var dbg = False
        try:
            dbg = vke_env_flag("VKE_DEBUG_VOXEL")
        except e:
            print("set_uniform env_flag RAISED: ", e)
            dbg = False
        if dbg:
            if vke_env_int("VKE_WATCH_CHUNK") == self.chunk_index:
                print(
                    "m_model chunk ", self.chunk_index, " full=[",
                    self.m_model[0], ",", self.m_model[1], ",", self.m_model[2], ",", self.m_model[3],
                    " | ", self.m_model[4], ",", self.m_model[5], ",", self.m_model[6], ",", self.m_model[7],
                    " | ", self.m_model[8], ",", self.m_model[9], ",", self.m_model[10], ",", self.m_model[11],
                    " | ", self.m_model[12], ",", self.m_model[13], ",", self.m_model[14], ",", self.m_model[15],
                    "] count=", self.mesh.mesh.count,
                )
        var buf = vke_scratch_f32(64)
        for i in range(16):
            buf[unsafe_offset=i] = self.m_model[i]
        vke_push_model(buf)

    def build_mesh(mut self, world_voxels: Pointer[UInt8, MutUntrackedOrigin]) raises:
        self.mesh.rebuild(world_voxels, self.chunk_index, Int(self.position[0]),
                          Int(self.position[1]), Int(self.position[2]))

    def render(self, cam: Camera) raises:
        if not self.is_empty and frustum_is_on_frustum(
            cam.frustum, cam.position, cam.forward, cam.up, cam.right,
            self.center
        ):
            self.set_uniform()
            self.mesh.render()

    def build_voxels(mut self, mut state: NoiseState,
                     world_voxels: Pointer[UInt8, MutUntrackedOrigin]):
        var cx = Int(self.position[0]) * CHUNK_SIZE
        var cy = Int(self.position[1]) * CHUNK_SIZE
        var cz = Int(self.position[2]) * CHUNK_SIZE
        self.generate_terrain(state, world_voxels, self.chunk_index, cx, cy, cz)

        # if np.any(voxels): is_empty = False
        var base = self.chunk_index * CHUNK_VOL
        for i in range(CHUNK_VOL):
            if Int(world_voxels[unsafe_offset=base + i]) != 0:
                self.is_empty = False
                break

    def generate_terrain(self, mut state: NoiseState,
                         world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                         chunk_index: Int, cx: Int, cy: Int, cz: Int):
        for x in range(CHUNK_SIZE):
            var wx = x + cx
            for z in range(CHUNK_SIZE):
                var wz = z + cz
                var world_height = get_height_int(state, wx, wz)
                var local_height = min(world_height - cy, CHUNK_SIZE)

                if local_height > 0:
                    for y in range(local_height):
                        var wy = y + cy
                        set_voxel_id(state, world_voxels, chunk_index,
                                     x, y, z, wx, wy, wz, world_height)
