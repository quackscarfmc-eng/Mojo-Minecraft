/*
 * shim.h -- public API of the C backend used by the Mojo voxel engine.
 *
 * This layer replaces: moderngl (OpenGL context/objects) + pygame (window,
 * input, timing).  All game logic lives in Mojo and drives this thin
 * C backend through Mojo's std.ffi external_call FFI.
 *
 * Project: Python/OpenGL -> Mojo/Vulkan port of
 * https://github.com/StanislavPetrovV/Minecraft (MIT license).
 */
#ifndef VKE_SHIM_H
#define VKE_SHIM_H

#include <stdint.h>
#include <stddef.h>

/* ---- event bits returned by vke_poll_events() ---- */
#define VKE_EVT_QUIT    0x01   /* window close / SDL_QUIT        */
#define VKE_EVT_ESC     0x02   /* ESC key down (no autorepeat)   */
#define VKE_EVT_LCLICK  0x04   /* left  mouse button down        */
#define VKE_EVT_RCLICK  0x08   /* right mouse button down        */

/* ---- vertex formats (mirror of the original vbo_format strings) ---- */
/* "1u4"      -> 1 x uint32  (packed chunk vertex)        */
#define VKE_VFMT_U32_1        0
/* "3u2"->u32 -> 3 x uint32  (cloud vertex position)      */
#define VKE_VFMT_U32_3        1
/* "2f 3f"    -> 2 x float32 + 3 x float32 (marker/water) */
#define VKE_VFMT_F32_2_F32_3  2
/* ui         -> pos2 + uv2 + rgba4 (settings menu)       */
#define VKE_VFMT_UI           3

/* ---- pipeline raster flags ---- */
#define VKE_PIPE_CULL   0x01   /* enable back-face culling      */
#define VKE_PIPE_BLEND  0x02   /* enable alpha blending         */
#define VKE_PIPE_NO_DEPTH 0x04 /* disable depth test/write (UI) */
#define VKE_PIPE_LINES  0x08   /* LINE_LIST topology (marker box) */

/* ---- window modes (vke_window_set_mode / vke_window_mode) ---- */
#define VKE_WINDOW_WINDOWED  0    /* normal window (restores maximized)  */
#define VKE_WINDOW_MAXIMIZED 1    /* fill the desktop, still a window    */
#define VKE_WINDOW_FULLSCREEN 2   /* borderless desktop fullscreen      */

#ifdef __cplusplus
extern "C" {
#endif

/* ---- lifecycle ---- */
int   vke_init(int width, int height, const char *title);
void  vke_shutdown(void);

/* ---- window helpers ---- */
void  vke_sdl_alert(const char *title, const char *msg); /* msg box on error */

/* ---- window mode (windowed / maximized / fullscreen) ----
 * mode: VKE_WINDOW_WINDOWED 0 = restore a normal window,
 *       VKE_WINDOW_MAXIMIZED 1 = maximize the window,
 *       VKE_WINDOW_FULLSCREEN 2 = borderless desktop fullscreen
 * (SDL_SetWindowFullscreen(0) + SDL_RestoreWindow/SDL_MaximizeWindow).
 * The swapchain is resized automatically afterwards (the game re-polls
 * its extent every frame). vke_window_mode() reports the CURRENT mode
 * from the live window flags. */
void  vke_window_set_mode(int mode);
int   vke_window_mode(void);

/* ---- input (replaces pygame.event / pygame.key / pygame.mouse) ---- */
int   vke_poll_events(void);
int   vke_key_down(int scancode);
void  vke_mouse_rel_poll(void);
int   vke_mouse_rel_x(void);
int   vke_mouse_rel_y(void);

/* ---- settings-menu mouse mode (ESC toggles) ----
 * on = 1: pointer free + cursor visible (absolute position for hit tests)
 * on = 0: pointer grabbed, relative motion, cursor hidden (in game)     */
void  vke_set_ui_mode(int on);
int   vke_mouse_x(void);
int   vke_mouse_y(void);
int   vke_mouse_lheld(void);   /* left button currently held */
int   vke_mouse_rheld(void);   /* right button currently held */

/* ---- world seeding ----
 * A fresh nonzero random seed for every game instance (/dev/urandom,
 * falling back to time^clock^pid mixed with splitmix64). The game uses
 * it when VKE_SEED is not set, so every launch explores a new world. */
int64_t vke_seed_random(void);

/* ---- debug gates (headless testing) ---- */
int   vke_trace_enabled(void);
int   vke_env_flag(const char *name);   /* VKE_NO_WATER=1 style gates */
int   vke_env_int(const char *name);    /* VKE_ONLY_CHUNK=190 style options */
/* atoi of the substring AFTER the first comma ("12,30" -> 30; -1 when
 * there is no comma) -- for comma-list test hooks (VKE_AUTO_ESC) */
int   vke_env_int2(const char *name);

/* ---- timing (replaces pygame.time.Clock) ---- */
void  vke_time_poll(void);
float vke_time_secs(void);        /* seconds since init        */
float vke_time_delta_ms(void);    /* ms since last time_poll  */
int64_t vke_time_ns(void);        /* monotonic ns (VKE_BENCH)  */

/* ---- memory helpers (Mojo allocates game data through these) ---- */
uint8_t  *vke_malloc_u8(size_t count);
uint32_t *vke_malloc_u32(size_t count);
int32_t  *vke_malloc_i32(size_t count);
float    *vke_malloc_f32(size_t count);
void      vke_free(void *ptr);       /* release a vke_malloc_* block */
uint32_t *vke_scratch_u32(size_t bytes);   /* growable shared build scratch */
float    *vke_scratch_f32(size_t bytes);

/* ---- pipelines (replaces moderngl Context.program) ---- */
int64_t vke_pipeline_create(const char *name, int vfmt, uint32_t flags);
void    vke_pipeline_bind(int64_t pipe);

/* ---- uniforms ---- */
/* Globals UBO (176 bytes, std140): mat4 m_proj; mat4 m_view;
 *              vec4 bg_color_center; vec4 params(water_line, water_area,
 *              cloud_scale, u_time); vec4 fog(chunk, water, 0, 0); */
void vke_globals_write(const float *data, size_t bytes);

/* push constants: mat4 m_model + vec4 misc(mode_id, ..) */
void vke_push_model(const float *m16);
void vke_push_misc(float x, float y, float z, float w);

/* ---- meshes (replaces moderngl VBO/VAO) ---- */
int64_t vke_mesh_create(const void *data, size_t bytes, uint32_t vertex_count);
void    vke_mesh_replace(int64_t mesh, const void *data, size_t bytes,
                          uint32_t vertex_count);
void    vke_mesh_replace_unsync(int64_t mesh, const void *data,
                                 size_t bytes, uint32_t vertex_count);
void    vke_mesh_draw(int64_t mesh, uint32_t vertex_count);
void    vke_mesh_free(int64_t mesh);

/* actual swapchain extent (drives the settings-menu layout) */
void    vke_fb_size(int *w, int *h);

/* the SDL window size in logical coordinates (mouse coords live in this
 * space; the ratio window/framebuffer maps them onto the UI layout) */
void    vke_window_size(int *w, int *h);

/* the window's Vulkan drawable size in PIXELS (swapchain extent
 * fallback for compositors that do not report a currentExtent) */
void    vke_sdl_drawable_size(int *w, int *h);

/* ---- persisted options (options.txt next to the game data) ----
 * Simple "key=value" lines; used by the ESC menu so the render distance
 * and GUI scale survive restarts (like Minecraft's options.txt). */
int   vke_config_read_int(const char *key, int def);
void  vke_config_write_int(const char *key, int value);

/* ---- textures (replaces pygame.image + moderngl texture) ----
 * binding: 1 = texture array (tex_array_0.png)
 *          2 = 2D (frame.png)   3 = 2D (water.png)
 *          4 = 2D (font_atlas.png, settings menu)
 * Both functions replicate the original's horizontal flip of the image
 * before upload. The array loader stacks the PNG's rows into layers
 * (3 tiles per layer, exactly like the original's texture_array sizing).
 */
int64_t vke_texture_create(const char *path, int binding);
int64_t vke_texture_array_create(const char *path, int binding);

/* ---- frame (render pass / submit / present) ---- */
int   vke_begin_frame(void);
void  vke_begin_renderpass(float cr, float cg, float cb, float ca);
void  vke_end_frame(void);

#ifdef __cplusplus
}
#endif
#endif /* VKE_SHIM_H */
