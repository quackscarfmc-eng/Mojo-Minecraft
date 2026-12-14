# shader_program.mojo -- translated from shader_program.py
#
# moderngl Context.program(vert, frag) becomes a Vulkan graphics pipeline
# built from SPIR-V (shaders/spv/<name>.vert.spv + .frag.spv, produced
# by build.sh from shaders/*.vert / shaders/*.frag).
#
# Uniform handling (the original's set_uniforms_on_init folded into
# update -- everything is dynamic and written every frame):
#   m_proj, m_view, bg_color, water_line, water_area, center,
#   cloud_scale, u_time, fog  ->  Globals UBO (written every frame)
#   m_model, mode_id          ->  push constants (written per draw call)
#
# Globals UBO layout (std140, 176 bytes):
#   float m_proj[16]; float m_view[16];
#   vec4  bg_color_center;      # rgb + unused (was world center)
#   vec4  params;               # water_line, water_area, cloud_scale, u_time
#   vec4  fog;                  # x/y: fog START/END distances (RADIAL
#                               #    view-space blocks) for the smoothstep
#                               #    envelope that hides the streaming
#                               #    frontier, z/w: spares
#
# The fog envelope follows the world's MESHED frontier every frame:
# update() receives the render distance AND the built frontier radius
# (world.fog_cap_blocks) and caps the end at the smaller of the two, so
# chunk meshes can only ever appear behind the fully-opaque band. The end
# contracts instantly (a new chunk must never be visible early) and
# expands at a capped rate (so the horizon opens up smoothly instead of
# snapping when a burst of streaming completes).

from camera import Camera
from glm import Mat4
from settings import (
    BG_COLOR_R, BG_COLOR_G, BG_COLOR_B,
    WATER_LINE, WATER_AREA, CLOUD_SCALE,
)
from vk import (
    vke_pipeline_create, vke_pipeline_bind, vke_globals_write,
    vke_scratch_f32,
    VKE_VFMT_U32_1, VKE_VFMT_U32_3, VKE_VFMT_F32_2_F32_3, VKE_VFMT_UI,
    VKE_PIPE_CULL, VKE_PIPE_BLEND, VKE_PIPE_NO_DEPTH, VKE_PIPE_LINES,
)

comptime GLOBALS_FLOATS = 44  # 176 bytes / 4
# fog end expansion speed (blocks / second) while the meshed frontier
# grows (streaming catch-up after a raise of the render distance); large
# enough that a single-ring step looks instant, small enough that the
# horizon opens smoothly instead of jumping
comptime FOG_EXPAND_BLOCKS_PER_SEC: Float64 = 640.0

struct Pipelines(ImplicitlyCopyable):
    var chunk: Int
    var voxel_marker: Int
    var crack: Int
    var water: Int
    var clouds: Int
    var ui: Int
    var fog_end_cur: Float64     # smoothed fog end (radial blocks)

    def __init__(out self) raises:
        # -------- shaders -------- #
        self.chunk = vke_pipeline_create(
            "chunk", VKE_VFMT_U32_1, VKE_PIPE_CULL | VKE_PIPE_BLEND
        )
        # blend is needed for the "half render" fade: chunks past the
        # render-distance cutoff draw with a per-draw alpha < 1 (push
        # misc.y), dissolving into the sky; alpha == 1 for the rest is a
        # plain opaque draw
        self.voxel_marker = vke_pipeline_create(
            "voxel_marker", VKE_VFMT_F32_2_F32_3, 0
        )
        # SELECTION-BOX REWORK (v7): the outline is a BOLD frame of 12
        # thin triangle bars straddling the block edges, drawn ON the
        # block texture (no floating gap) -- plain triangle topology,
        # depth-tested so edges buried against solid neighbors stay
        # occluded like Minecraft. No cull flag (bars draw from both
        # sides), no blend (opaque black), and no VKE_PIPE_LINES: the
        # old 1-px/2-px line wireframe read as too faint, hovered just
        # off the surface, and lineWidth > 1 needs the optional
        # wideLines feature that not every GPU provides.
        # dig crack overlay (Minecraft destroy stages): a blended,
        # depth-tested slightly-inflated cube around the block being
        # dug; the fragment shader grows cracks from the dig progress
        self.crack = vke_pipeline_create(
            "crack", VKE_VFMT_F32_2_F32_3, VKE_PIPE_CULL | VKE_PIPE_BLEND
        )
        self.water = vke_pipeline_create(
            "water", VKE_VFMT_F32_2_F32_3, VKE_PIPE_BLEND
        )
        self.clouds = vke_pipeline_create(
            "clouds", VKE_VFMT_U32_3, VKE_PIPE_BLEND
        )
        # settings menu: alpha blended, drawn last, no depth interaction
        self.ui = vke_pipeline_create(
            "ui", VKE_VFMT_UI, VKE_PIPE_BLEND | VKE_PIPE_NO_DEPTH
        )
        # ------------------------- #
        if self.chunk == 0 or self.voxel_marker == 0 or self.crack == 0 \
            or self.water == 0 or self.clouds == 0 or self.ui == 0:
            print("vke: pipeline creation failed (run build.sh first: shaders/spv/*.spv)")
        self.fog_end_cur = 0.0

    def update(mut self, cam: Camera, time_secs: Float64,
               render_dist_blocks: Float64, cap_blocks: Float64,
               delta_ms: Float64) raises:
        # self.chunk['m_view'].write(...) etc -> one globals UBO write
        #
        # render_dist_blocks: the ESC-menu render distance in blocks
        # (the "half-render" fade band starts there). cap_blocks: the
        # world's MESHED frontier capped at the band end
        # (world.fog_cap_blocks()) -- geometry can only appear at radial
        # distances >= the frontier, so the fog must be fully opaque
        # below that. fog.x/y = START/END radial distances (chunk.frag
        # uses length(view_pos), so the envelope is direction-accurate).
        var g = vke_scratch_f32(GLOBALS_FLOATS * 4)

        # m_proj (column-major mat4)
        for i in range(16):
            g[unsafe_offset=i] = cam.m_proj[i]
        # m_view
        for i in range(16):
            g[unsafe_offset=16 + i] = cam.m_view[i]
        # bg_color + spare
        g[unsafe_offset=32] = Float32(BG_COLOR_R)
        g[unsafe_offset=33] = Float32(BG_COLOR_G)
        g[unsafe_offset=34] = Float32(BG_COLOR_B)
        g[unsafe_offset=35] = Float32(0.0)
        # params: water_line, water_area, cloud_scale, u_time
        g[unsafe_offset=36] = Float32(WATER_LINE)
        g[unsafe_offset=37] = Float32(WATER_AREA)
        g[unsafe_offset=38] = Float32(CLOUD_SCALE)
        g[unsafe_offset=39] = Float32(time_secs)
        # fog: a smoothstep START/END envelope (chunk.frag/water.frag)
        # layered over the "half-render" fade band:
        #
        #   * terrain past the render-distance cutoff is drawn
        #     translucent (per-draw alpha 1 -> 0 across the fade band),
        #     and the fog reaches full opacity at the END of that band,
        #     so chunks materialise INSIDE a doubly-soft ramp -- visible
        #     pop-in/pop-out is gone whatever the streaming lag is;
        #   * END targets the meshed frontier capped at the band end,
        #     minus a small margin (FP safety): any chunk that can still
        #     appear lies at radial distance >= the frontier, behind the
        #     fully-opaque band. The half-render margin keeps the
        #     frontier normally 3 rings PAST the cutoff, so ordinary
        #     walking never contracts the fog wall (no horizon pulsing);
        #   * the end CONTRACTS instantly (never let a chunk appear early
        #     while the frontier dips as the player moves) and EXPANDS at
        #     FOG_EXPAND_BLOCKS_PER_SEC so the horizon opens smoothly as
        #     streaming completes (e.g. after raising the render distance
        #     to 24..32 chunks) instead of snapping;
        #   * START trails END by a ramp of ~25% of the end distance
        #     (capped): the last quarter of the view fades into exactly
        #     the sky color, Minecraft-style.
        var cur = self.fog_end_cur
        var target_end = cap_blocks - 2.0
        if target_end < 24.0:
            target_end = 24.0
        if cur <= 0.0:
            cur = target_end    # first frame: start settled, no fade-in
        elif target_end < cur:
            cur = target_end    # frontier dipped: close in immediately
        else:
            var step = FOG_EXPAND_BLOCKS_PER_SEC * delta_ms * 0.001
            if step > target_end - cur:
                step = target_end - cur
            cur += step
        self.fog_end_cur = cur
        var ramp = cur * 0.25
        if ramp > 256.0:
            ramp = 256.0
        var start = cur - ramp
        if start < 12.0:
            start = 12.0
        g[unsafe_offset=40] = Float32(start)
        g[unsafe_offset=41] = Float32(cur)
        g[unsafe_offset=42] = Float32(0.0)
        g[unsafe_offset=43] = Float32(0.0)

        vke_globals_write(g, GLOBALS_FLOATS * 4)
