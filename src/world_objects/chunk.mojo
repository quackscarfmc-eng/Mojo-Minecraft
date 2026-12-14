# world_objects/chunk.mojo -- vertical chunk render record + helpers.
#
# INFINITE-WORLD UPDATE: a chunk no longer owns voxel data or a position
# inside a fixed world grid. ChunkRec (see worldgrid.mojo) is plain data
# living in a per-column array: a world-space center for culling, the
# packed-vertex counts, and the two GPU vertex buffers (surface stream =
# always drawn terrain skin; cave stream = sealed cavern interiors, drawn
# only while the camera is underground).
#
# rec_build_mesh rebuilds one chunk's meshes from the column-stored
# voxels via the padded-neighborhood mesher; rec_render is the per-frame
# frustum + render-distance culled draw.

from glm import Vec3, Mat4, vec3, mat4_translate
from std.math import abs, sqrt
from frustum import frustum_is_on_frustum
from camera import Camera
from settings import CHUNK_SIZE, CHUNK_VOL
from worldgrid import MeshNeighborhood, ChunkRec
from meshes.chunk_mesh_builder import build_chunk_mesh
from mem import mem_free
from vk import (
    vke_scratch_u32, vke_scratch_f32, vke_mesh_create, vke_mesh_replace,
    vke_mesh_free, vke_push_model, vke_push_misc, vke_mesh_draw,
)


def rec_reset(mut rec: ChunkRec, cx: Int, cy: Int, cz: Int):
    # fresh (unmeshed, empty) record for a new column
    rec.center = vec3(
        (Float32(cx) + 0.5) * Float32(CHUNK_SIZE),
        (Float32(cy) + 0.5) * Float32(CHUNK_SIZE),
        (Float32(cz) + 0.5) * Float32(CHUNK_SIZE),
    )
    rec.surf_handle = 0
    rec.surf_count = 0
    rec.cave_handle = 0
    rec.cave_count = 0
    rec.is_empty = True


def _upload(mut rec: ChunkRec, surface: Bool,
            data: Pointer[UInt32, MutUntrackedOrigin],
            count: Int) raises:
    # upload=True mesh path (VKE_BENCH passes upload=False and only
    # records the counts)
    if surface:
        rec.surf_count = count
        if count == 0:
            return
        if rec.surf_handle == 0:
            rec.surf_handle = vke_mesh_create(data, count * 4, count)
        else:
            vke_mesh_replace(rec.surf_handle, data, count * 4, count)
    else:
        rec.cave_count = count
        if count == 0:
            return
        if rec.cave_handle == 0:
            rec.cave_handle = vke_mesh_create(data, count * 4, count)
        else:
            vke_mesh_replace(rec.cave_handle, data, count * 4, count)


def rec_build_mesh(mut rec: ChunkRec, nh: MeshNeighborhood, cy: Int,
                   upload: Bool, want_caves: Bool = True) raises:
    # mesh the chunk at neighborhood center, vertical index cy. The rec
    # fields are updated through the value passed back by the caller
    # (value-semantics: the caller stores `rec` back into the column).
    # want_caves=False drops the cave stream (columns beyond
    # CAVE_MESH_CHUNKS of the camera -- see chunk_mesh_builder and
    # world._cave_rings; those vertices are never drawn).
    var (s_count, c_count, cave_data) = build_chunk_mesh(nh, cy, want_caves)
    if upload:
        var surface_data = vke_scratch_u32(s_count * 4)
        _upload(rec, True, surface_data, s_count)
        _upload(rec, False, cave_data, c_count)
    else:
        rec.surf_count = s_count
        rec.cave_count = c_count
    mem_free(cave_data)
    if rec.surf_count != 0 or rec.cave_count != 0:
        rec.is_empty = False


def rec_free_meshes(mut rec: ChunkRec) raises:
    if rec.surf_handle != 0:
        vke_mesh_free(rec.surf_handle)
        rec.surf_handle = 0
        rec.surf_count = 0
    if rec.cave_handle != 0:
        vke_mesh_free(rec.cave_handle)
        rec.cave_handle = 0
        rec.cave_count = 0
    rec.is_empty = True


def rec_render(rec: ChunkRec, cam: Camera, render_dist2: Float64,
               cam_underground: Bool, cave_dist2: Float64,
               cx: Int, cy: Int, cz: Int,
               fade_lo: Float64, fade_hi: Float64,
               fog_end2: Float64) raises:
    # fade_lo/hi: the "half-render" band boundaries in radial blocks --
    # chunks at fade_lo (the render-distance cutoff) draw fully opaque,
    # chunks at fade_hi draw at alpha 0, in between the per-draw alpha
    # slides continuously, so terrain materialises/dissolves gradually
    # past the cutoff instead of popping in and out of existence.
    # fog_end2: squared radial distance where the fog is fully opaque
    # (FOG-WALL CULL): a chunk's NEAREST bounding-box point past the fog
    # end is invisible, so it is skipped without a draw call.
    if rec.is_empty:
        return
    if rec.surf_count == 0 and rec.cave_count == 0:
        return
    # render-distance cull (squared norm; cheapest test first).
    # Cave-only chunks (empty surface mesh) are sealed under the
    # terrain crust -- invisible while the camera is above ground, and
    # even underground only worth drawing nearby: cave walls occlude
    # everything past a few dozen blocks anyway.
    var dx = Float64(rec.center[0] - cam.position[0])
    var dy = Float64(rec.center[1] - cam.position[1])
    var dz = Float64(rec.center[2] - cam.position[2])
    var dist2 = dx * dx + dy * dy + dz * dz
    var cave_only = rec.surf_count == 0
    if cave_only:
        if not cam_underground:
            return
        if dist2 > cave_dist2:
            return
    elif dist2 > render_dist2:
        return
    # nearest bounding-box point of the chunk (per-axis clamp to the
    # 32-block box around the center): the fog wall cull AND the fade
    # alpha both key off it.
    var qx = abs(dx) - 16.0
    var qy = abs(dy) - 16.0
    var qz = abs(dz) - 16.0
    if qx < 0.0:
        qx = 0.0
    if qy < 0.0:
        qy = 0.0
    if qz < 0.0:
        qz = 0.0
    var near2 = qx * qx + qy * qy + qz * qz
    # FOG-WALL CULL: fully-opaque fog hides everything past fog_end
    if not cave_only and near2 > fog_end2:
        return
    if frustum_is_on_frustum(
        cam.frustum, cam.position, cam.forward, cam.up, cam.right,
        rec.center
    ):
        # push model = translate(cx, cy, cz) * CHUNK_SIZE
        var t = vec3(
            Float32(cx) * Float32(CHUNK_SIZE),
            Float32(cy) * Float32(CHUNK_SIZE),
            Float32(cz) * Float32(CHUNK_SIZE),
        )
        var m = mat4_translate(t)
        var buf = vke_scratch_f32(64)
        for i in range(16):
            buf[unsafe_offset=i] = m[i]
        vke_push_model(buf)
        # per-draw "half render" alpha: 1 inside the cutoff, sliding to 0
        # across [fade_lo, fade_hi] measured to the chunk's bounding box
        # (continuous in the camera position, so the fade glides as the
        # player walks). Cave interiors stay opaque (sealed, near).
        var alpha = 1.0
        if not cave_only and fade_hi > fade_lo:
            if near2 > 0.0:
                var d = sqrt(near2)
                alpha = (fade_hi - d) / (fade_hi - fade_lo)
                if alpha > 1.0:
                    alpha = 1.0
                if alpha < 0.0:
                    alpha = 0.0
        # push misc.y = per-draw alpha (chunk.vert passes it through to
        # chunk.frag); pushed for EVERY draw so no stale fade leaks from
        # a previous chunk
        vke_push_misc(0.0, Float32(alpha), 0.0, 0.0)
        vke_mesh_draw(rec.surf_handle, rec.surf_count)
        if cam_underground and rec.cave_count > 0:
            # cave stream: fully opaque (see above)
            vke_push_misc(0.0, 1.0, 0.0, 0.0)
            vke_mesh_draw(rec.cave_handle, rec.cave_count)
