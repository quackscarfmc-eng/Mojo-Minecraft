# world_objects/chunk.mojo -- one chunk of the world.
#
# EXTREME-SCALE UPDATE: build_voxels/generate_terrain moved to
# terrain_gen.generate_column (terrain is generated a whole chunk COLUMN
# at a time now; the per-chunk entry points are gone). build_mesh takes
# an `upload` flag (False under VKE_BENCH: mesh data is built but not
# sent to the GPU), and render() adds a render-distance cull on top of
# the frustum test. set_uniform() no longer calls getenv() per chunk
# per frame (the original read VKE_DEBUG_VOXEL through the FFI in every
# chunk's draw call -- measurable with thousands of chunks in view).

from glm import Vec3, Mat4, IVec3, vec3, mat4_translate
from frustum import frustum_is_on_frustum
from camera import Camera
from meshes.chunk_mesh import ChunkMesh
from settings import CHUNK_SIZE, CHUNK_VOL
from vk import vke_scratch_f32, vke_push_model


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
        var buf = vke_scratch_f32(64)
        for i in range(16):
            buf[unsafe_offset=i] = self.m_model[i]
        vke_push_model(buf)

    def build_mesh(mut self, world_voxels: Pointer[UInt8, MutUntrackedOrigin],
                   heightmap: Pointer[Int32, MutUntrackedOrigin],
                   upload: Bool) raises:
        self.mesh.rebuild(world_voxels, heightmap, self.chunk_index,
                          Int(self.position[0]), Int(self.position[1]),
                          Int(self.position[2]), upload)

    def render(self, cam: Camera, render_dist2: Float64,
               cam_underground: Bool, cave_dist2: Float64) raises:
        if self.is_empty:
            return
        if self.mesh.surface.count == 0 and self.mesh.cave.count == 0:
            return
        # render-distance cull (squared norm; cheapest test first).
        # Cave-only chunks (empty surface mesh) are sealed under the
        # terrain crust -- invisible while the camera is above ground, and
        # even underground only worth drawing nearby: cave walls occlude
        # everything past a few dozen blocks anyway.
        var dx = Float64(self.center[0] - cam.position[0])
        var dy = Float64(self.center[1] - cam.position[1])
        var dz = Float64(self.center[2] - cam.position[2])
        var dist2 = dx * dx + dy * dy + dz * dz
        var cave_only = self.mesh.surface.count == 0
        if cave_only:
            if not cam_underground:
                return
            if dist2 > cave_dist2:
                return
        elif dist2 > render_dist2:
            return
        if frustum_is_on_frustum(
            cam.frustum, cam.position, cam.forward, cam.up, cam.right,
            self.center
        ):
            self.set_uniform()
            self.mesh.surface.render()
            if cam_underground and self.mesh.cave.count > 0:
                self.mesh.cave.render()
