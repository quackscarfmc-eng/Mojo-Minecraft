# shader_program.mojo -- translated from shader_program.py
#
# moderngl Context.program(vert, frag) becomes a Vulkan graphics pipeline
# built from SPIR-V (shaders/spv/<name>.vert.spv + .frag.spv, produced
# by build.sh from shaders/*.vert / shaders/*.frag).
#
# Uniform handling (the original's set_uniforms_on_init + update):
#   m_proj, m_view, bg_color, water_line, water_area, center,
#   cloud_scale, u_time, fog  ->  Globals UBO (written every frame)
#   m_model, mode_id          ->  push constants (written per draw call)
#
# Globals UBO layout (std140, 176 bytes):
#   float m_proj[16]; float m_view[16];
#   vec4  bg_color_center;      # rgb + unused (was world center)
#   vec4  params;               # water_line, water_area, cloud_scale, u_time
#   vec4  fog;                  # x: chunk fog coefficient (render distance
#                               #    dependent, hides the streaming edge),
#                               # y: water alpha fade coefficient, z/w: spares
#
# The fog coefficients are recomputed from the render distance every
# frame: the streamed world has no far "world edge" to hide, but chunk
# loading needs a soft fade at the load frontier (1 - exp2(-c*d^2) hits
# ~90% opacity at the render distance).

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
    VKE_PIPE_CULL, VKE_PIPE_BLEND, VKE_PIPE_NO_DEPTH,
)

comptime GLOBALS_FLOATS = 44  # 176 bytes / 4

struct Pipelines(ImplicitlyCopyable):
    var chunk: Int
    var voxel_marker: Int
    var water: Int
    var clouds: Int
    var ui: Int

    def __init__(out self) raises:
        # -------- shaders -------- #
        self.chunk = vke_pipeline_create("chunk", VKE_VFMT_U32_1, VKE_PIPE_CULL)
        self.voxel_marker = vke_pipeline_create(
            "voxel_marker", VKE_VFMT_F32_2_F32_3, VKE_PIPE_CULL | VKE_PIPE_BLEND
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
        if self.chunk == 0 or self.voxel_marker == 0 or self.water == 0 \
            or self.clouds == 0 or self.ui == 0:
            print("vke: pipeline creation failed (run build.sh first: shaders/spv/*.spv)")
        self.set_uniforms_on_init()

    def set_uniforms_on_init(self) raises:
        # static values are stored and re-written by update() together with
        # the per-frame matrices; see update()
        pass

    def update(self, cam: Camera, time_secs: Float64,
               render_dist_blocks: Float64) raises:
        # self.chunk['m_view'].write(...) etc -> one globals UBO write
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
        # fog: chunk fog reaches ~90% opacity at the render distance and
        # hides the streaming frontier (the world has no far edge to hide,
        # but chunks pop in at the load rings). No clamps needed: the
        # render distance spans 64..1020 blocks (c in 3.2e-6..8.1e-4).
        var rd_blocks = render_dist_blocks
        if rd_blocks < 64.0:
            rd_blocks = 64.0
        g[unsafe_offset=40] = Float32(3.32 / (rd_blocks * rd_blocks))
        g[unsafe_offset=41] = Float32(2.30 / (rd_blocks * rd_blocks))
        g[unsafe_offset=42] = Float32(0.0)
        g[unsafe_offset=43] = Float32(0.0)

        vke_globals_write(g, GLOBALS_FLOATS * 4)
