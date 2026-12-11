/* vk_loader.c -- dlopen-based Vulkan function loading. */
#include "vk_loader.h"

#include <dlfcn.h>
#include <stdio.h>

PFN_vkGetInstanceProcAddr pvkGetInstanceProcAddr = NULL;

#define VKE_DEFINE(fn) PFN_##fn fn = NULL;
VKE_VK_GLOBAL(VKE_DEFINE)
VKE_VK_INSTANCE(VKE_DEFINE)
#undef VKE_DEFINE

int vk_loader_bootstrap(void)
{
    void *lib = dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
    if (!lib)
        lib = dlopen("libvulkan.so", RTLD_NOW | RTLD_LOCAL);
    if (!lib) {
        fprintf(stderr, "[vke] cannot dlopen the Vulkan loader: %s\n",
                dlerror());
        return -1;
    }
    pvkGetInstanceProcAddr = (PFN_vkGetInstanceProcAddr)dlsym(
        lib, "vkGetInstanceProcAddr");
    if (!pvkGetInstanceProcAddr) {
        fprintf(stderr, "[vke] vkGetInstanceProcAddr not found in loader\n");
        return -1;
    }
    return 0;
}

void vk_loader_load_global(void)
{
#define VKE_LOAD(fn) \
    fn = (PFN_##fn)pvkGetInstanceProcAddr(NULL, #fn);
    VKE_VK_GLOBAL(VKE_LOAD)
#undef VKE_LOAD
}

void vk_loader_load_instance(VkInstance instance)
{
#define VKE_LOAD(fn) \
    fn = (PFN_##fn)pvkGetInstanceProcAddr(instance, #fn);
    VKE_VK_INSTANCE(VKE_LOAD)
#undef VKE_LOAD
}
