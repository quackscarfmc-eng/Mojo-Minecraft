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
    g_window = pSDL_CreateWindow(title, SDL_WINDOWPOS_CENTERED,
                                 SDL_WINDOWPOS_CENTERED, width, height,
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
    for (int i = 0; i < click_count; i++) {
        if (click_frames[i] == polls) {
            bits |= (click_side[i] == 'r') ? VKE_EVT_RCLICK : VKE_EVT_LCLICK;
            fprintf(stderr, "[vke] VKE_CLICK: injected %s click at poll %ld\n",
                    click_side[i] == 'r' ? "right" : "left", polls);
        }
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
     * testing -- when set, only the listed scancodes read as held */
    static int inject_keys[16];
    static int inject_count = -1; /* -1 = not parsed yet */
    if (inject_count < 0) {
        inject_count = 0;
        const char *e = getenv("VKE_KEYDOWN");
        if (e) {
            const char *p = e;
            while (*p && inject_count < 16) {
                char *end;
                long v = strtol(p, &end, 10);
                if (end == p) break;
                inject_keys[inject_count++] = (int)v;
                p = end;
                if (*p == ',') p++;
            }
        }
    }
    if (inject_count > 0) {
        for (int i = 0; i < inject_count; i++)
            if (inject_keys[i] == scancode) return 1;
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
        if (cached > 2) cached = 2;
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
    int x = 0, y = 0;
    if (pSDL_GetMouseState) pSDL_GetMouseState(&x, &y);
    return x;
}

int vke_mouse_y(void)
{
    int x = 0, y = 0;
    if (pSDL_GetMouseState) pSDL_GetMouseState(&x, &y);
    return y;
}

int vke_mouse_lheld(void)
{
    if (!pSDL_GetMouseState) return 0;
    Uint32 st = pSDL_GetMouseState(NULL, NULL);
    return (st & SDL_BUTTON_LMASK) ? 1 : 0;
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
