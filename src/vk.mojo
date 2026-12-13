# vk.mojo -- Mojo bindings to the C backend (shim/vk_shim.c + sdl_shim.c).
#
# This module replaces moderngl + pygame in the original project. It uses
# Mojo's std.ffi external_call FFI (Mojo 1.0). The C shim is linked into
# the executable (build.sh: `mojo build ... -Xlinker build/vk_shim.o ...`).
#
# Pointer-returning calls follow the documented std.ffi malloc pattern:
# the returned Pointer[...] values are indexed with `p[unsafe_offset=i]`.
#
# REFACTOR: the vke_malloc_* / vke_free bindings used to live here, which
# forced PURE modules (noise, worldgrid) to import the Vulkan engine
# binding layer just to allocate memory. Game-data allocation is now the
# mem.mojo module; vk.mojo keeps only genuine engine bindings (the
# scratch buffers ARE engine state, so vke_scratch_* stays).

from std.ffi import external_call, c_int, c_size_t

from mem import mem_malloc_i32, mem_free

# ---- event bits (sdl_shim.c) ----
comptime VKE_EVT_QUIT = 1
comptime VKE_EVT_ESC = 2
comptime VKE_EVT_LCLICK = 4
comptime VKE_EVT_RCLICK = 8

# ---- vertex formats (vk_shim.c) ----
comptime VKE_VFMT_U32_1 = 0        # "1u4"      chunk packed vertex
comptime VKE_VFMT_U32_3 = 1         # "3u2"->u32 cloud positions
comptime VKE_VFMT_F32_2_F32_3 = 2  # "2f 3f"     marker / water
comptime VKE_VFMT_UI = 3            # pos2+uv2+rgba4 settings menu

# ---- pipeline raster flags ----
comptime VKE_PIPE_CULL = 1
comptime VKE_PIPE_BLEND = 2
comptime VKE_PIPE_NO_DEPTH = 4
comptime VKE_PIPE_LINES = 8   # LINE_LIST topology (selection outline)

# ---- window modes (vke_window_set_mode / vke_window_mode) ----
comptime VKE_WINDOW_WINDOWED = 0
comptime VKE_WINDOW_MAXIMIZED = 1
comptime VKE_WINDOW_FULLSCREEN = 2

# ---- lifecycle ----

def vke_init(w: Int, h: Int, title: String) raises -> Int:
    var t = title
    var r = external_call["vke_init", c_int](
        c_int(w), c_int(h), t.as_c_string_span()
    )
    return Int(r)

def vke_shutdown() raises:
    external_call["vke_shutdown", NoneType]()

# ---- input ----

def vke_poll_events() raises -> Int:
    return Int(external_call["vke_poll_events", c_int]())

def vke_key_down(scancode: Int) raises -> Bool:
    return external_call["vke_key_down", c_int](c_int(scancode)) != 0

def vke_trace_enabled() raises -> Int:
    return Int(external_call["vke_trace_enabled", c_int]())

def vke_env_flag(name: String) raises -> Bool:
    # headless-debug gates (VKE_NO_WATER=1 and friends, see README)
    var n = name
    return external_call["vke_env_flag", c_int](
        n.as_c_string_span()
    ) != 0

def vke_mouse_rel() raises -> Tuple[Int, Int]:
    # one poll per frame (SDL_GetRelativeMouseState resets the counters)
    external_call["vke_mouse_rel_poll", NoneType]()
    var dx = Int(external_call["vke_mouse_rel_x", c_int]())
    var dy = Int(external_call["vke_mouse_rel_y", c_int]())
    return (dx, dy)


def vke_mouse_rel_drain() raises:
    # poll + discard the relative motion (e.g. while the ESC menu is
    # open, so resuming never snaps the camera)
    external_call["vke_mouse_rel_poll", NoneType]()

# ---- settings-menu mouse mode ----

def vke_set_ui_mode(on: Int) raises:
    # 1 = pointer free + cursor visible (settings menu open)
    # 0 = pointer grabbed, relative motion (in game)
    external_call["vke_set_ui_mode", NoneType](c_int(on))

# ---- window mode (windowed / maximized / fullscreen) ----

def vke_window_set_mode(mode: Int) raises:
    # 0 = restore a normal window, 1 = maximize, 2 = borderless desktop
    # fullscreen (SDL_SetWindowFullscreen(FULLSCREEN_DESKTOP)). The
    # swapchain follows the new window size automatically (the frame
    # loop re-polls the drawable size and recreates on a change).
    external_call["vke_window_set_mode", NoneType](c_int(mode))


def vke_window_mode() raises -> Int:
    # the CURRENT window mode, derived from the live SDL window flags
    # (0 windowed / 1 maximized / 2 fullscreen)
    return Int(external_call["vke_window_mode", c_int]())

def vke_mouse_x() raises -> Int:
    return Int(external_call["vke_mouse_x", c_int]())

def vke_mouse_y() raises -> Int:
    return Int(external_call["vke_mouse_y", c_int]())

def vke_mouse_lheld() raises -> Bool:
    return external_call["vke_mouse_lheld", c_int]() != 0

def vke_mouse_rheld() raises -> Bool:
    # right button held -- the hold-to-place repeat timer polls this
    return external_call["vke_mouse_rheld", c_int]() != 0

def vke_seed_random() raises -> Int:
    # fresh nonzero random world seed (see shim/sdl_shim.c)
    return Int(external_call["vke_seed_random", Int]())

def vke_fb_size() raises -> Tuple[Int, Int]:
    # actual swapchain extent (two int* out-params through the FFI);
    # dedicated mallocs -- the shared scratch would alias both pointers
    var px = mem_malloc_i32(1)
    var py = mem_malloc_i32(1)
    external_call["vke_fb_size", NoneType](px, py)
    var w = Int(px[unsafe_offset=0])
    var h = Int(py[unsafe_offset=0])
    mem_free(px)
    mem_free(py)
    return (w, h)

def vke_window_size() raises -> Tuple[Int, Int]:
    # the SDL window size in logical coordinates -- where mouse coords
    # live; may differ from the swapchain extent on HiDPI desktops
    var px = mem_malloc_i32(1)
    var py = mem_malloc_i32(1)
    external_call["vke_window_size", NoneType](px, py)
    var w = Int(px[unsafe_offset=0])
    var h = Int(py[unsafe_offset=0])
    mem_free(px)
    mem_free(py)
    return (w, h)

# ---- timing ----

def vke_time_poll() raises:
    external_call["vke_time_poll", NoneType]()

def vke_time_secs() raises -> Float64:
    return Float64(external_call["vke_time_secs", Float32]())

def vke_time_delta_ms() raises -> Float64:
    return Float64(external_call["vke_time_delta_ms", Float32]())

def vke_time_ns() raises -> Int:
    # monotonic nanoseconds (VKE_BENCH world-build timings)
    return Int(external_call["vke_time_ns", Int]())

# ---- engine scratch buffers (shared staging memory, NOT owned data) ----

def vke_scratch_u32(bytes: Int) raises -> Pointer[UInt32, MutUntrackedOrigin]:
    return external_call["vke_scratch_u32", Pointer[UInt32, MutUntrackedOrigin]](
        c_size_t(bytes)
    )

def vke_scratch_f32(bytes: Int) raises -> Pointer[Float32, MutUntrackedOrigin]:
    return external_call["vke_scratch_f32", Pointer[Float32, MutUntrackedOrigin]](
        c_size_t(bytes)
    )

# ---- pipelines ----

def vke_pipeline_create(name: String, vfmt: Int, flags: Int) raises -> Int:
    var n = name
    return external_call["vke_pipeline_create", Int](
        n.as_c_string_span(), c_int(vfmt), c_int(flags)
    )

def vke_pipeline_bind(handle: Int) raises:
    external_call["vke_pipeline_bind", NoneType](handle)

# ---- uniform state ----

def vke_globals_write(data: Pointer[Float32, MutUntrackedOrigin],
                     bytes: Int) raises:
    external_call["vke_globals_write", NoneType](
        data, c_size_t(bytes)
    )

def vke_push_model(m: Pointer[Float32, MutUntrackedOrigin]) raises:
    external_call["vke_push_model", NoneType](m)

def vke_push_misc(x: Float32, y: Float32, z: Float32, w: Float32) raises:
    external_call["vke_push_misc", NoneType](
        Float32(x), Float32(y), Float32(z), Float32(w)
    )

# ---- meshes ----

def vke_mesh_create(data: Pointer[UInt32, MutUntrackedOrigin],
                   bytes: Int, vertex_count: Int) raises -> Int:
    return external_call["vke_mesh_create", Int](
        data, c_size_t(bytes), c_int(vertex_count)
    )

def vke_mesh_create_f32(data: Pointer[Float32, MutUntrackedOrigin],
                        bytes: Int, vertex_count: Int) raises -> Int:
    return external_call["vke_mesh_create", Int](
        data, c_size_t(bytes), c_int(vertex_count)
    )

def vke_mesh_replace(handle: Int, data: Pointer[UInt32, MutUntrackedOrigin],
                    bytes: Int, vertex_count: Int) raises:
    external_call["vke_mesh_replace", NoneType](
        handle, data, c_size_t(bytes), c_int(vertex_count)
    )

def vke_mesh_replace_unsync(handle: Int,
                            data: Pointer[UInt32, MutUntrackedOrigin],
                            bytes: Int, vertex_count: Int) raises:
    # no fence wait: settings-menu rebuilds during command recording
    external_call["vke_mesh_replace_unsync", NoneType](
        handle, data, c_size_t(bytes), c_int(vertex_count)
    )

def vke_mesh_replace_f32_unsync(
    handle: Int, data: Pointer[Float32, MutUntrackedOrigin],
    bytes: Int, vertex_count: Int
) raises:
    external_call["vke_mesh_replace_unsync", NoneType](
        handle, data, c_size_t(bytes), c_int(vertex_count)
    )

def vke_mesh_replace_f32(handle: Int, data: Pointer[Float32, MutUntrackedOrigin],
                         bytes: Int, vertex_count: Int) raises:
    external_call["vke_mesh_replace", NoneType](
        handle, data, c_size_t(bytes), c_int(vertex_count)
    )

def vke_mesh_draw(handle: Int, vertex_count: Int) raises:
    external_call["vke_mesh_draw", NoneType](handle, c_int(vertex_count))

def vke_mesh_free(handle: Int) raises:
    external_call["vke_mesh_free", NoneType](handle)

# ---- textures ----

def vke_texture_create(path: String, binding: Int) raises -> Int:
    var p = path
    return external_call["vke_texture_create", Int](
        p.as_c_string_span(), c_int(binding)
    )

def vke_texture_array_create(path: String, binding: Int) raises -> Int:
    var p = path
    return external_call["vke_texture_array_create", Int](
        p.as_c_string_span(), c_int(binding)
    )

# ---- frame ----

def vke_begin_frame() raises -> Bool:
    return external_call["vke_begin_frame", c_int]() != 0

def vke_begin_renderpass(cr: Float32, cg: Float32, cb: Float32,
                        ca: Float32) raises:
    external_call["vke_begin_renderpass", NoneType](
        Float32(cr), Float32(cg), Float32(cb), Float32(ca)
    )

def vke_end_frame() raises:
    external_call["vke_end_frame", NoneType]()


def vke_env_int(name: String) raises -> Int:
    # headless-debug integer options (VKE_ONLY_CHUNK=190 etc.)
    var n = name
    return Int(external_call["vke_env_int", c_int](
        n.as_c_string_span()
    ))


def vke_env_int2(name: String) raises -> Int:
    # comma-list variant: atoi of the substring after the first comma
    # ("12,30" -> 30; -1 when there is no comma) -- frame-list test hooks
    var n = name
    return Int(external_call["vke_env_int2", c_int](
        n.as_c_string_span()
    ))


# ---- persisted options (options.txt; see shim/vk_shim.c) ----

def vke_config_read_int(key: String, default: Int) raises -> Int:
    # the value stored for `key`, or `default` when options.txt has none
    var k = key
    return Int(external_call["vke_config_read_int", c_int](
        k.as_c_string_span(), c_int(default)
    ))


def vke_config_write_int(key: String, value: Int) raises:
    var k = key
    external_call["vke_config_write_int", NoneType](
        k.as_c_string_span(), c_int(value)
    )
