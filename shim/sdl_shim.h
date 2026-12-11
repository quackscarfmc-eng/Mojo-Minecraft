/*
 * sdl_shim.h -- SDL2 window/input/timing layer (dlopen, no link deps).
 * Include vk_loader.h BEFORE this header so VK_NO_PROTOTYPES is already
 * defined when SDL pulls in <vulkan/vulkan.h>.
 */
#ifndef VKE_SDL_SHIM_H
#define VKE_SDL_SHIM_H

#define VK_NO_PROTOTYPES
#include <SDL.h>

int         vke_sdl_init(int width, int height, const char *title);
void        vke_sdl_quit(void);
SDL_Window *vke_sdl_window(void);

/* Number of instance extensions required by SDL + their names. */
uint32_t        vke_sdl_vk_extension_count(void);
const char *const *vke_sdl_vk_extensions(void);

/* Creates the Vulkan surface for the window (VkSurfaceKHR out param). */
int vke_sdl_create_surface(void *instance, void *surface_out);

void vke_sdl_set_title(const char *title);
double vke_sdl_perf_secs(void);   /* high-res timer, seconds */

#endif /* VKE_SDL_SHIM_H */
