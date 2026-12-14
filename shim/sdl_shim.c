/*
 * sdl_shim.c -- SDL2 backend: window, events, keyboard, mouse, timing.
 * Replaces pygame (which itself wraps SDL). All SDL entry points are
 * resolved with dlopen/dlsym so the final binary has no link-time
 * dependency on SDL2.
 */
#include "vk_loader.h"   /* must be first: defines VK_NO_PROTOTYPES */
#include "sdl_shim.h"
#include "shim.h"

#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* ---- dlsym'd SDL2 functions ---- */
static int   (*pSDL_Init)(Uint32);
static void  (*pSDL_Quit)(void);
static const char *(*pSDL_GetError)(void);
static SDL_Window *(*pSDL_CreateWindow)(const char *, int, int, int, int, Uint32);
static void  (*pSDL_DestroyWindow)(SDL_Window *);
static void  (*pSDL_SetWindowTitle)(SDL_Window *, const char *);
static int   (*pSDL_PollEvent)(SDL_Event *);
static const Uint8 *(*pSDL_GetKeyboardState)(int *);
static Uint32 (*pSDL_GetRelativeMouseState)(int *, int *);
static int   (*pSDL_SetRelativeMouseMode)(SDL_bool);
static int   (*pSDL_GetMouseState)(int *, int *);
static void  (*pSDL_GetWindowSize)(SDL_Window *, int *, int *);
static void  (*pSDL_SetWindowSize)(SDL_Window *, int, int);
static int   (*pSDL_GetDisplayUsableBounds)(int, SDL_Rect *);
static int   (*pSDL_GetDisplayBounds)(int, SDL_Rect *);
static int   (*pSDL_SetWindowFullscreen)(SDL_Window *, Uint32);
static void  (*pSDL_MaximizeWindow)(SDL_Window *);
static void  (*pSDL_RestoreWindow)(SDL_Window *);
static Uint32 (*pSDL_GetWindowFlags)(SDL_Window *);
static void  (*pSDL_Vulkan_GetDrawableSize)(SDL_Window *, int *, int *);
static int   (*pSDL_ShowCursor)(int);
static Uint64 (*pSDL_GetPerformanceCounter)(void);
static Uint64 (*pSDL_GetPerformanceFrequency)(void);
static Uint32 (*pSDL_Vulkan_GetInstanceExtensions)(SDL_Window *, Uint32 *, const char **);
static SDL_bool (*pSDL_Vulkan_CreateSurface)(SDL_Window *, void *, void *);
static int (*pSDL_ShowSimpleMessageBox)(Uint32, const char *, const char *, SDL_Window *);

static SDL_Window *g_window = NULL;
static int g_keystate_num = 0;

/* cached relative mouse motion for the current frame */
static int g_rel_x = 0, g_rel_y = 0;

/* VKE_AUTO_DRAG absolute-mouse injection state (see vke_poll_events):
 * while a drag is running, the absolute position + held state come from
 * here instead of SDL, so headless runs can exercise slider dragging */
static int g_inj_x = 0, g_inj_y = 0, g_inj_held = 0, g_inj_active = 0;

/* cached timing state (SDL performance counter) */
static Uint64 g_last_counter = 0, g_now_counter = 0;
static double g_freq = 1.0;
static double g_time_secs = 0.0, g_delta_ms = 0.0;

/* cached Vulkan instance extensions reported by SDL */
static const char **g_vk_exts = NULL;
static Uint32 g_vk_ext_count = 0;

#define SDL_LOAD(fn)                                                  \
    do {                                                              \
        *(void **)(&p##fn) = dlsym(lib, #fn);                         \
        if (!p##fn) {                                                 \
            fprintf(stderr, "[vke] SDL symbol missing: %s\n", #fn);   \
            return -1;                                                \
        }                                                             \
    } while (0)

static void vke_pick_window_size(int *ww, int *wh, int req_w, int req_h);

int vke_sdl_init(int width, int height, const char *title)
{
    void *lib = dlopen("libSDL2-2.0.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!lib)
        lib = dlopen("libSDL2.so", RTLD_NOW | RTLD_LOCAL);
    if (!lib) {
        fprintf(stderr, "[vke] cannot dlopen SDL2: %s\n", dlerror());
        return -1;
    }
    SDL_LOAD(SDL_Init);
    SDL_LOAD(SDL_Quit);
    SDL_LOAD(SDL_GetError);
    SDL_LOAD(SDL_CreateWindow);
    SDL_LOAD(SDL_DestroyWindow);
    SDL_LOAD(SDL_SetWindowTitle);
    SDL_LOAD(SDL_PollEvent);
    SDL_LOAD(SDL_GetKeyboardState);
    SDL_LOAD(SDL_GetRelativeMouseState);
    SDL_LOAD(SDL_SetRelativeMouseMode);
    SDL_LOAD(SDL_GetMouseState);
    SDL_LOAD(SDL_GetWindowSize);
    SDL_LOAD(SDL_SetWindowSize);
    SDL_LOAD(SDL_GetDisplayUsableBounds);
    SDL_LOAD(SDL_GetDisplayBounds);
    SDL_LOAD(SDL_SetWindowFullscreen);
    SDL_LOAD(SDL_MaximizeWindow);
    SDL_LOAD(SDL_RestoreWindow);
    SDL_LOAD(SDL_GetWindowFlags);
    /* optional (SDL >= 2.0.5 has it; guard every use): the Vulkan
     * drawable size in PIXELS -- needed when the compositor does not
     * report a swapchain currentExtent (Wayland) */
    *(void **)(&pSDL_Vulkan_GetDrawableSize) = dlsym(lib, "SDL_Vulkan_GetDrawableSize");
    SDL_LOAD(SDL_ShowCursor);
    SDL_LOAD(SDL_GetPerformanceCounter);
    SDL_LOAD(SDL_GetPerformanceFrequency);
    SDL_LOAD(SDL_Vulkan_GetInstanceExtensions);
    SDL_LOAD(SDL_Vulkan_CreateSurface);
    SDL_LOAD(SDL_ShowSimpleMessageBox);

    if (pSDL_Init(SDL_INIT_VIDEO | SDL_INIT_EVENTS) != 0) {
        fprintf(stderr, "[vke] SDL_Init failed: %s\n", pSDL_GetError());
        return -1;
    }

    /* monitor-relative window: a dimension <= 0 asks for a window sized
     * from the monitor but LOCKED to the game's original 16:9 shape
     * (85% of the usable desktop height; see vke_pick_window_size) so
     * the game's proportions are identical on every monitor -- only the
     * SIZE follows the display. Explicit sizes pass through
     * (VKE_WIN_W/VKE_WIN_H). */
    int ww = 0, wh = 0;
    vke_pick_window_size(&ww, &wh, width, height);
    fprintf(stderr, "[vke] window: %dx%d\n", ww, wh);

    g_window = pSDL_CreateWindow(title, SDL_WINDOWPOS_CENTERED,
                                 SDL_WINDOWPOS_CENTERED, ww, wh,
                                 SDL_WINDOW_VULKAN);
    if (!g_window) {
        fprintf(stderr, "[vke] SDL_CreateWindow failed: %s\n", pSDL_GetError());
        return -1;
    }
    /* original: pg.event.set_grab(True); pg.mouse.set_visible(False) */
    pSDL_SetRelativeMouseMode(SDL_TRUE);

    g_freq = (double)pSDL_GetPerformanceFrequency();
    g_last_counter = g_now_counter = pSDL_GetPerformanceCounter();
    return 0;
}

void vke_sdl_quit(void)
{
    if (g_window)
        pSDL_DestroyWindow(g_window);
    g_window = NULL;
    pSDL_Quit();
}

SDL_Window *vke_sdl_window(void) { return g_window; }

uint32_t vke_sdl_vk_extension_count(void)
{
    if (!g_vk_ext_count) {
        Uint32 n = 0;
        pSDL_Vulkan_GetInstanceExtensions(g_window, &n, NULL);
        g_vk_ext_count = n;
    }
    return g_vk_ext_count;
}

const char *const *vke_sdl_vk_extensions(void)
{
    if (!g_vk_exts) {
        /* ensure the count was queried first (order-independent init) */
        if (!g_vk_ext_count)
            vke_sdl_vk_extension_count();
        if (g_vk_ext_count) {
            g_vk_exts = malloc(sizeof(const char *) * g_vk_ext_count);
            pSDL_Vulkan_GetInstanceExtensions(g_window, &g_vk_ext_count,
                                              g_vk_exts);
        }
    }
    return g_vk_exts;
}

int vke_sdl_create_surface(void *instance, void *surface_out)
{
    /* SDL_Vulkan_CreateSurface(window, VkInstance, VkSurfaceKHR*) */
    SDL_bool ok = pSDL_Vulkan_CreateSurface(g_window, instance, surface_out);
    return ok == SDL_TRUE ? 0 : -1;
}

void vke_sdl_set_title(const char *title)
{
    if (g_window)
        pSDL_SetWindowTitle(g_window, title);
}

/* GUI-visible fatal error (missing game data etc.): show a message box
 * on the (already opened) window so double-click launches aren't left
 * with a silently wrong window. */
void vke_sdl_alert(const char *title, const char *msg)
{
    if (g_window && pSDL_ShowSimpleMessageBox)
        pSDL_ShowSimpleMessageBox(SDL_MESSAGEBOX_ERROR, title, msg, g_window);
}

/* ---- exported event/input helpers (see shim.h) ---- */

/* VKE_HOLD_LMB="from,to" bookkeeping (ticks advance in vke_poll_events) */
static long g_poll_count = 0;
static long g_hold_lmb_from = -1, g_hold_lmb_to = -1;

/* VKE_KEYDOWN frame-counter state (shared between vke_poll_events,
 * which ticks exactly once per frame, and vke_key_down, whose queries
 * happen several times per frame and must not advance the counter) */
static int g_inject_keys[16];
static int g_inject_count = -1;        /* -1 = not parsed yet */
static long g_inject_release = -2;     /* -2 = not parsed, -1 = never */
static long g_inject_frames = 0;       /* polls since injection began */

int vke_poll_events(void)
{
    int bits = 0;
    SDL_Event e;
    /* VKE_CLICK="30,90": inject a synthetic left-click (and/or right-click
     * with the 'r' suffix, e.g. "30r") when the n-th poll happens --
     * deterministic button injection for headless testing, matching the
     * VKE_KEYDOWN / VKE_MOUSE scheme. */
    static long click_frames[16];
    static char click_side[16];   /* 'l' or 'r' */
    static int click_count = -1;
    static long polls = 0;
    static long keydown_polls = 0;   /* own base: `polls` below is
                                      * incremented twice per call
                                      * (VKE_CLICK legacy semantics) */
    keydown_polls++;
    g_inject_frames = keydown_polls; /* VKE_KEYDOWN_RELEASE frame base */
    if (click_count < 0) {
        click_count = 0;
        const char *e = getenv("VKE_CLICK");
        if (e) {
            const char *p = e;
            while (*p && click_count < 16) {
                char *end;
                long v = strtol(p, &end, 10);
                if (end == p) break;
                click_frames[click_count] = v;
                click_side[click_count] = 'l';
                if (*end == 'r') { click_side[click_count] = 'r'; end++; }
                click_count++;
                p = end;
                if (*p == ',') p++;
            }
        }
    }
    polls++;
    g_poll_count = polls;
    /* VKE_HOLD_LMB="from,to" (deterministic hold-to-dig testing) */
    if (g_hold_lmb_from < 0) {
        const char *e = getenv("VKE_HOLD_LMB");
        if (e) {
            long a, b;
            if (sscanf(e, "%ld,%ld", &a, &b) == 2 && b > a) {
                g_hold_lmb_from = a;
                g_hold_lmb_to = b;
            }
        }
    }
    for (int i = 0; i < click_count; i++) {
        if (click_frames[i] == polls) {
            bits |= (click_side[i] == 'r') ? VKE_EVT_RCLICK : VKE_EVT_LCLICK;
            fprintf(stderr, "[vke] VKE_CLICK: injected %s click at poll %ld\n",
                    click_side[i] == 'r' ? "right" : "left", polls);
        }
    }

    /* VKE_AUTO_DRAG="frame,from_x,from_y,to_x,frames": deterministic
     * GUI-slider DRAG injection for headless testing. At the given poll
     * the absolute mouse teleports to (from_x, from_y), a left click is
     * injected and the button reads as HELD while the position lerps
     * toward to_x over `frames` polls. This exercises the real UI drag
     * path (click -> hold -> motion -> release) end to end. */
    static long drag_frame = -1, drag_frames = 0;
    static int drag_from_x = 0, drag_from_y = 0, drag_to_x = 0;
    static int drag_active = 0, drag_parsed = 0;
    if (!drag_parsed) {
        drag_parsed = 1;
        const char *e = getenv("VKE_AUTO_DRAG");
        if (e) {
            long f, fx, fy, tx, nf;
            if (sscanf(e, "%ld,%ld,%ld,%ld,%ld", &f, &fx, &fy, &tx, &nf) == 5
                && f > 0 && nf > 0) {
                drag_frame = f;
                drag_from_x = (int)fx;
                drag_from_y = (int)fy;
                drag_to_x = (int)tx;
                drag_frames = nf;
            }
        }
    }
    if (drag_frame > 0) {
        if (polls == drag_frame) {
            g_inj_x = drag_from_x;
            g_inj_y = drag_from_y;
            g_inj_held = 1;
            drag_active = drag_frames;
            bits |= VKE_EVT_LCLICK;
            fprintf(stderr, "[vke] VKE_AUTO_DRAG: start (%d,%d) -> %d over %ld polls\n",
                    drag_from_x, drag_from_y, drag_to_x, drag_frames);
        } else if (drag_active > 0) {
            drag_active--;
            long done = drag_frames - drag_active;
            g_inj_x = drag_from_x + (int)((drag_to_x - drag_from_x) * done / drag_frames);
            if (drag_active == 0) {
                g_inj_held = 0;
                fprintf(stderr, "[vke] VKE_AUTO_DRAG: released at x=%d\n", g_inj_x);
            }
        }
        g_inj_active = (drag_active > 0);
    }

    while (pSDL_PollEvent(&e)) {
        switch (e.type) {
        case SDL_QUIT:
            bits |= VKE_EVT_QUIT;
            break;
        case SDL_KEYDOWN:
            /* ESC opens/closes the settings menu: only fire on genuine
             * presses -- key autorepeat would toggle the menu every
             * repeat frame while the key is held. */
            if (e.key.keysym.sym == SDLK_ESCAPE && !e.key.repeat)
                bits |= VKE_EVT_ESC;
            break;
        case SDL_MOUSEBUTTONDOWN:
            /* pygame: event.button == 1 -> left, == 3 -> right (same ids) */
            if (e.button.button == SDL_BUTTON_LEFT)
                bits |= VKE_EVT_LCLICK;
            else if (e.button.button == SDL_BUTTON_RIGHT)
                bits |= VKE_EVT_RCLICK;
            break;
        default:
            break;
        }
    }
    return bits;
}

int vke_key_down(int scancode)
{
    /* VKE_KEYDOWN="26,44": deterministic key injection for headless
     * testing -- when set, only the listed scancodes read as held.
     * VKE_KEYDOWN_RELEASE=<frame> stops the injection after that many
     * polled frames (drives press-hold-release sequences for the
     * momentum-physics verification: accel ramp, plateau, skid). */
    if (g_inject_count < 0) {
        g_inject_count = 0;
        const char *e = getenv("VKE_KEYDOWN");
        if (e) {
            const char *p = e;
            while (*p && g_inject_count < 16) {
                char *end;
                long v = strtol(p, &end, 10);
                if (end == p) break;
                g_inject_keys[g_inject_count++] = (int)v;
                p = end;
                if (*p == ',') p++;
            }
        }
    }
    if (g_inject_release == -2) {
        g_inject_release = -1;
        const char *r = getenv("VKE_KEYDOWN_RELEASE");
        if (r) g_inject_release = strtol(r, NULL, 10);
    }
    if (g_inject_count > 0) {
        if (g_inject_release >= 0 && g_inject_frames > g_inject_release)
            return 0;   /* released: the real keyboard state applies */
        for (int i = 0; i < g_inject_count; i++)
            if (g_inject_keys[i] == scancode) return 1;
        return 0;
    }

    const Uint8 *state = pSDL_GetKeyboardState(&g_keystate_num);
    if (!state || scancode < 0 || scancode >= g_keystate_num)
        return 0;
    return state[scancode] != 0;
}

int vke_trace_enabled(void)
{
    /* VKE_TRACE=1: main.mojo prints the player state every 30 frames;
     * VKE_TRACE=2: print it every frame (verbose physics debugging) */
    static int cached = -1;
    if (cached < 0) {
        const char *e = getenv("VKE_TRACE");
        cached = e ? atoi(e) : 0;
        if (cached > 3) cached = 3;
    }
    return cached;
}

int vke_env_flag(const char *name)
{
    /* generic headless-debug gate (VKE_NO_WATER=1 etc.): 1 when the env
     * variable is set to a non-empty value */
    const char *e = getenv(name);
    return (e && *e) ? 1 : 0;
}

int vke_env_int(const char *name)
{
    /* headless-debug integer option (VKE_ONLY_CHUNK=190 etc.): the
     * variable's numeric value, 0 when unset/non-numeric */
    const char *e = getenv(name);
    return (e && *e) ? atoi(e) : 0;
}

int vke_env_int2(const char *name)
{
    /* comma-list variant: atoi of the substring after the first comma
     * ("12,30" -> 30, "12" -> -1, unset -> -1). Used by test hooks that
     * take a frame LIST (VKE_AUTO_ESC="12,30"). */
    const char *e = getenv(name);
    if (!e || !*e) return -1;
    const char *c = strchr(e, ',');
    if (!c) return -1;
    int v = atoi(c + 1);
    return v > 0 ? v : -1;
}

void vke_mouse_rel_poll(void)
{
    /* VKE_MOUSE="dx,dy,nf": deterministic mouse-motion injection for
     * headless testing -- reports (dx, dy) for the first nf polls, zero
     * afterwards (normal SDL motion is unaffected when unset). */
    static int inj_dx, inj_dy, inj_frames;
    static int parsed = 0, applied = 0;
    if (!parsed) {
        parsed = 1;
        const char *e = getenv("VKE_MOUSE");
        if (e) {
            int dx = 0, dy = 0, nf = 0;
            if (sscanf(e, "%d,%d,%d", &dx, &dy, &nf) == 3 && nf > 0) {
                inj_dx = dx;
                inj_dy = dy;
                inj_frames = nf;
            }
        }
    }

    pSDL_GetRelativeMouseState(&g_rel_x, &g_rel_y);
    if (inj_frames > 0) {
        if (applied < inj_frames) {
            g_rel_x = inj_dx;
            g_rel_y = inj_dy;
            applied++;
        } else {
            g_rel_x = 0;
            g_rel_y = 0;
        }
    }
}

int vke_mouse_rel_x(void) { return g_rel_x; }
int vke_mouse_rel_y(void) { return g_rel_y; }

/* ---- settings-menu mouse mode (ESC menu) ----
 * In game the pointer is grabbed (relative mode, cursor hidden), like
 * the original pygame setup. The menu needs a real pointer: relative
 * mode off, cursor visible, and an absolute position + button state for
 * hit tests and the render-distance slider. */

void vke_set_ui_mode(int on)
{
    /* mode switches are rare (menu open / resume); log them so input
     * regressions ("mouse capture broken after resume") are visible in
     * a headless Xvfb trace run */
    static int last = -1;
    if (on != last) {
        fprintf(stderr, "[vke] mouse mode -> %s\n",
                on ? "menu (pointer free, cursor shown)"
                   : "game (pointer grabbed, relative motion)");
        last = on;
    }
    if (on) {
        pSDL_SetRelativeMouseMode(SDL_FALSE);
        if (pSDL_ShowCursor) pSDL_ShowCursor(SDL_ENABLE);
    } else {
        if (pSDL_ShowCursor) pSDL_ShowCursor(SDL_DISABLE);
        pSDL_SetRelativeMouseMode(SDL_TRUE);
    }
}

int vke_mouse_x(void)
{
    if (g_inj_active || g_inj_held)
        return g_inj_x;
    int x = 0, y = 0;
    if (pSDL_GetMouseState) pSDL_GetMouseState(&x, &y);
    return x;
}

int vke_mouse_y(void)
{
    if (g_inj_active || g_inj_held)
        return g_inj_y;
    int x = 0, y = 0;
    if (pSDL_GetMouseState) pSDL_GetMouseState(&x, &y);
    return y;
}

int vke_mouse_lheld(void)
{
    /* VKE_HOLD_LMB="from,to": poll ticks [from,to) read as LMB held --
     * deterministic hold-to-dig testing (matches VKE_CLICK; the tick
     * counter advances once per vke_poll_events). */
    if (g_hold_lmb_from >= 0 && g_poll_count > g_hold_lmb_from
        && g_poll_count <= g_hold_lmb_to)
        return 1;
    if (g_inj_active || g_inj_held)
        return g_inj_held;
    if (!pSDL_GetMouseState) return 0;
    Uint32 st = pSDL_GetMouseState(NULL, NULL);
    return (st & SDL_BUTTON_LMASK) ? 1 : 0;
}

int vke_mouse_rheld(void)
{
    /* right button currently held -- the place-block repeat timer in
     * world.update_interaction polls this every frame (like Minecraft's
     * hold-right-click block placing at 4 blocks / second) */
    if (!pSDL_GetMouseState) return 0;
    Uint32 st = pSDL_GetMouseState(NULL, NULL);
    return (st & SDL_BUTTON_RMASK) ? 1 : 0;
}

int64_t vke_seed_random(void)
{
    /* RANDOM-WORLD UPDATE: a fresh random seed for every game instance.
     * 8 bytes from /dev/urandom when available; otherwise a fallback mix
     * of wall time, CPU clock and the process id run through splitmix64
     * (same mixer the terrain generator uses per column). The result is
     * clamped to a nonzero positive Int so callers never confuse it
     * with the "unset env var" sentinel 0. */
    unsigned long long s = 0;
    FILE *f = fopen("/dev/urandom", "rb");
    if (f) {
        size_t n = fread(&s, sizeof s, 1, f);
        fclose(f);
        if (n != 1) s = 0;
    }
    if (s == 0) {
        s = (unsigned long long)time(NULL) * 0x9E3779B97F4A7C15ULL
            ^ ((unsigned long long)clock() << 21)
            ^ ((unsigned long long)getpid() * 0xBF58476D1CE4E5B9ULL);
        s ^= s >> 30; s *= 0xBF58476D1CE4E5B9ULL;
        s ^= s >> 27; s *= 0x94D049BB133111EBULL;
        s ^= s >> 31;
    }
    if (s > 0x7FFFFFFFFFFFFFFFULL) s &= 0x7FFFFFFFFFFFFFFFULL;
    if (s == 0) s = 1;
    return (int64_t)s;
}

/* ---- window mode (windowed / maximized / fullscreen) ----
 *
 * WINDOW-MODE UPDATE: the game can now be maximized and taken
 * fullscreen from the ESC settings menu (three segmented buttons) or
 * with the F11 key. Fullscreen is BORDERLESS DESKTOP fullscreen
 * (SDL_WINDOW_FULLSCREEN_DESKTOP): no display-mode change, the
 * compositor keeps its scale/rotation, and toggling back is instant.
 * The pre-fullscreen window size is remembered so returning to
 * windowed restores it exactly; on compositors without a window
 * manager (bare X11, kiosks, Xvfb CI) the window is resized explicitly
 * as a fallback, because the _NET_WM_STATE messages a WM would act on
 * go unheard. The Vulkan swapchain follows the new window size on its
 * own (the frame loop re-polls the drawable size every frame and
 * recreates the swapchain on a change; the projection aspect + the
 * menu layout are re-derived from the live extent too). */

/* last WINDOWED size (restored when leaving fullscreen/maximized) */
static int g_win_saved_w = 0, g_win_saved_h = 0;

static void vke_win_remember_windowed(void)
{
    /* remember the current window size iff we are in normal windowed
     * state (the size we should come back to later) */
    if (g_window && pSDL_GetWindowFlags && pSDL_GetWindowSize) {
        Uint32 f = pSDL_GetWindowFlags(g_window);
        if (!(f & SDL_WINDOW_FULLSCREEN) && !(f & SDL_WINDOW_MAXIMIZED)) {
            int ww = 0, wh = 0;
            pSDL_GetWindowSize(g_window, &ww, &wh);
            if (ww > 0 && wh > 0) {
                g_win_saved_w = ww;
                g_win_saved_h = wh;
            }
        }
    }
}

void vke_window_set_mode(int mode)
{
    if (!g_window)
        return;
    vke_win_remember_windowed();
    if (mode == VKE_WINDOW_FULLSCREEN) {
        pSDL_SetWindowFullscreen(g_window, 0);
        /* WM-less fallback: resize to the whole display ourselves -- a
         * window manager would cover the screen for FULLSCREEN_DESKTOP,
         * but without one the _NET_WM_STATE message goes unheard */
        if (pSDL_GetDisplayBounds) {
            SDL_Rect r;
            if (pSDL_GetDisplayBounds(0, &r) == 0 && r.w > 0 && r.h > 0)
                pSDL_SetWindowSize(g_window, r.w, r.h);
        }
        pSDL_SetWindowFullscreen(g_window, SDL_WINDOW_FULLSCREEN_DESKTOP);
    } else if (mode == VKE_WINDOW_MAXIMIZED) {
        pSDL_SetWindowFullscreen(g_window, 0);
        pSDL_MaximizeWindow(g_window);
    } else {
        pSDL_SetWindowFullscreen(g_window, 0);
        pSDL_RestoreWindow(g_window);
        /* restore the remembered windowed size (no-op with a WM that
         * already did it; the fix for WM-less compositors) */
        if (g_win_saved_w > 0 && g_win_saved_h > 0)
            pSDL_SetWindowSize(g_window, g_win_saved_w, g_win_saved_h);
    }
    fprintf(stderr, "[vke] window mode -> %s\n",
            mode == 2 ? "fullscreen (borderless desktop)"
                      : (mode == 1 ? "maximized" : "windowed"));
}

int vke_window_mode(void)
{
    if (!g_window || !pSDL_GetWindowFlags)
        return VKE_WINDOW_WINDOWED;
    Uint32 f = pSDL_GetWindowFlags(g_window);
    if (f & SDL_WINDOW_FULLSCREEN)
        return VKE_WINDOW_FULLSCREEN;
    if (f & SDL_WINDOW_MAXIMIZED)
        return VKE_WINDOW_MAXIMIZED;
    return VKE_WINDOW_WINDOWED;
}

void vke_window_size(int *w, int *h)
{
    /* the window size in SDL's *logical* coordinates -- mouse coords from
     * SDL_GetMouseState() live in this space, while the swapchain extent
     * (vke_fb_size) may differ on HiDPI/scaled desktops. The settings menu
     * uses the ratio between the two to map mouse positions onto its
     * framebuffer-space layout. */
    int ww = 0, wh = 0;
    if (g_window && pSDL_GetWindowSize)
        pSDL_GetWindowSize(g_window, &ww, &wh);
    if (w) *w = ww;
    if (h) *h = wh;
}

static void vke_pick_window_size(int *ww, int *wh, int req_w, int req_h)
{
    /* monitor-relative window sizing LOCKED TO 16:9 -- the game's
     * original shape. Sizing each axis independently from the usable
     * desktop area produced windows whose aspect followed the local
     * taskbar/panel layout (rarely 16:9) and the view's proportions
     * changed from the original 1600x900 game. Instead: take 85% of
     * the usable desktop HEIGHT, derive the width from the 16:9 ratio,
     * and clamp to the usable width (re-deriving the height if clamped).
     * The result: the game keeps its proportions on every monitor and
     * only the SIZE follows the display (what "GUI scale depends on the
     * monitor" needs). Must run AFTER SDL_Init. Both VKE_WIN_W and
     * VKE_WIN_H must be set together to override explicitly. */
    if (req_w > 0 && req_h > 0) {
        *ww = req_w;
        *wh = req_h;
        return;
    }
    SDL_Rect r;
    if (pSDL_GetDisplayUsableBounds(0, &r) != 0 || r.w <= 0 || r.h <= 0) {
        /* query failed: fall back to the historical fixed resolution */
        *ww = 1600;
        *wh = 900;
        return;
    }
    int h = r.h * 85 / 100;
    if (h < 720) h = 720;
    if (h > r.h) h = r.h;
    int w = h * 16 / 9;
    if (w > r.w) {
        w = r.w;
        h = w * 9 / 16;
        if (h > r.h) h = r.h;
    }
    *ww = w;
    *wh = h;
}

void vke_sdl_drawable_size(int *w, int *h)
{
    /* the window's Vulkan drawable size in PIXELS (differs from
     * SDL_GetWindowSize on HiDPI/Wayland). Used by the swapchain extent
     * fallback: compositors that do not report a currentExtent
     * (currentExtent == 0xFFFFFFFF, e.g. Wayland) must get the window's
     * own drawable size -- NOT maxImageExtent (the whole monitor), or
     * the compositor stretches the full-monitor swapchain image into
     * the smaller window and the world's proportions break. */
    int dw = 0, dh = 0;
    if (g_window) {
        if (pSDL_Vulkan_GetDrawableSize)
            pSDL_Vulkan_GetDrawableSize(g_window, &dw, &dh);
        else if (pSDL_GetWindowSize)
            pSDL_GetWindowSize(g_window, &dw, &dh);
    }
    if (w) *w = dw;
    if (h) *h = dh;
}

void vke_time_poll(void)
{
    g_last_counter = g_now_counter;
    g_now_counter = pSDL_GetPerformanceCounter();
    double d = (double)(g_now_counter - g_last_counter) / g_freq;
    if (d < 0.0) d = 0.0;
    g_delta_ms = d * 1000.0;
    g_time_secs = (double)g_now_counter / g_freq;
}

float vke_time_secs(void)     { return (float)g_time_secs; }
float vke_time_delta_ms(void) { return (float)g_delta_ms; }

double vke_sdl_perf_secs(void)
{
    return (double)pSDL_GetPerformanceCounter() / g_freq;
}
