/*
 * vk_shim.c -- Vulkan 1.x renderer backend for the Mojo voxel engine.
 *
 * Replaces the original project's moderngl usage:
 *   ctx.create_context()          -> vke_init() (instance/device/swapchain)
 *   ctx.program(vert, frag)       -> vke_pipeline_create(name,...) (SPIR-V)
 *   ctx.buffer(data) / VAO        -> vke_mesh_create / vke_mesh_draw
 *   program['uniform'].write(v)   -> globals UBO / push constants
 *   ctx.texture_array(...)        -> vke_texture_array_create
 *   ctx.clear(); scene.render();
 *   display.flip()                -> begin_renderpass / end_frame
 *
 * All functions are dlopen/dlsym based: the final binary links against
 * libc only. Vulkan loader: libvulkan.so.1. SDL2: libSDL2-2.0.so.0.
 */
#include "vk_loader.h"     /* must be first: defines VK_NO_PROTOTYPES */
#include "sdl_shim.h"
#include "shim.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <unistd.h>
#include <signal.h>
#include <time.h>
#include <malloc.h>

#define STB_IMAGE_IMPLEMENTATION
#include "stb_image.h"

/* 262144 slots: at render distance 32 the streamed world holds ~7000
 * chunk columns x ~5-10 meshed chunks each; 65536 could run out (the
 * create path then silently skipped chunks -> holes in the world) */
#define MAX_MESHES   262144
#define MAX_PIPES    16
#define MAX_TEXTURES 8
#define GLOBALS_UBO_BYTES  176    /* mat4, mat4, vec4, vec4, vec4 (std140) */
#define PUSH_RANGE_BYTES    80    /* mat4 m_model + vec4 misc          */

typedef struct { int used; VkBuffer buf; VkDeviceMemory mem;
                 void *mapped; size_t cap;
                 /* arena sub-allocation (mem == VK_NULL_HANDLE when set);
                  * aclass = the size class of the arena region (-1 = none) */
                 int arena_block; size_t arena_off; size_t acap;
                 int aclass; } MeshSlot;
typedef struct { int used; VkPipeline pipe; } PipeSlot;
typedef struct { int used; VkImage img; VkDeviceMemory mem;
                 VkImageView view; } TexSlot;

/* ---- core handles ---- */
static VkInstance vk_inst = VK_NULL_HANDLE;
static VkSurfaceKHR vk_surface = VK_NULL_HANDLE;
static VkPhysicalDevice pdev = VK_NULL_HANDLE;
static VkDevice dev = VK_NULL_HANDLE;
static uint32_t q_graphics = 0, q_present = 0;
static VkQueue queue_graphics = VK_NULL_HANDLE;
static VkQueue queue_present = VK_NULL_HANDLE;
static int q_same = 1;
static VkDebugUtilsMessengerEXT dbg_messenger = VK_NULL_HANDLE;

/* ---- swapchain ---- */
static VkSwapchainKHR swap = VK_NULL_HANDLE;
static VkFormat swap_fmt = VK_FORMAT_B8G8R8A8_UNORM;
static VkExtent2D swap_extent = {0, 0};
static uint32_t swap_img_count = 0;
static VkImage *swap_imgs = NULL;
static VkImageView *swap_views = NULL;
static VkFramebuffer *swap_fbs = NULL;
static VkImage depth_img = VK_NULL_HANDLE;
static VkDeviceMemory depth_mem = VK_NULL_HANDLE;
static VkImageView depth_view = VK_NULL_HANDLE;
static VkRenderPass rp = VK_NULL_HANDLE;

/* ---- command / sync ---- */
static VkCommandPool cmd_pool = VK_NULL_HANDLE;
static VkCommandBuffer cmd = VK_NULL_HANDLE;
static VkSemaphore sem_acq = VK_NULL_HANDLE;
static VkSemaphore sem_rnd = VK_NULL_HANDLE;
static VkFence frame_fence = VK_NULL_HANDLE;

/* ---- descriptor state ---- */
static VkDescriptorSetLayout ds_layout = VK_NULL_HANDLE;
static VkDescriptorPool ds_pool = VK_NULL_HANDLE;
static VkDescriptorSet ds_set = VK_NULL_HANDLE;
static VkSampler sampler = VK_NULL_HANDLE;
static VkPipelineLayout pipe_layout = VK_NULL_HANDLE;
static VkBuffer ubo_buf = VK_NULL_HANDLE;
static VkDeviceMemory ubo_mem = VK_NULL_HANDLE;
static float *ubo_map = NULL;

/* ---- object tables ---- */
static MeshSlot g_meshes[MAX_MESHES];
static int g_mesh_next = 0;   /* free-slot scan hint (create is O(1) amortized) */
static PipeSlot g_pipes[MAX_PIPES];
static TexSlot g_textures[MAX_TEXTURES];

/* ---- misc state ---- */
static uint8_t *g_scratch = NULL;
static size_t g_scratch_cap = 0;
static int g_frame_open = 0;
static int g_pass_open = 0;
static int g_cb_open = 0;
static int g_pipe_bound = 0;   /* a pipeline must be bound before draws */
static int g_frame_draws = 0;   /* VKE_DEBUG_DRAW: draws per frame */
static uint32_t cur_swap_image = 0;
static int g_has_aniso = 0;
static float g_max_aniso = 1.0f;   /* device limit (VkPhysicalDeviceLimits) */
static int g_has_wide_lines = 0;   /* lineWidth > 1 support (block outline) */
static int g_fb_w = 1600, g_fb_h = 900;

/* ---- fps window title (replaces pg.display.set_caption) ---- */
static uint32_t g_frames = 0;
static double g_fps_t0 = 0.0, g_fps_accum = 0.0;

/* ---- screenshot readback (VKE_SNAP="1,60,300" dumps snap_XXXX.raw) ---- */
static int g_snap_frames[64];
static int g_snap_count = 0;
static VkBuffer snap_buf = VK_NULL_HANDLE;
static VkDeviceMemory snap_mem = VK_NULL_HANDLE;
static void *snap_map = NULL;
static int g_snap_pending = 0;   /* this frame's copy was recorded */
static uint32_t g_total_frames = 0;  /* monotonic (g_frames resets for fps) */

static void fatal(const char *what)
{
    fprintf(stderr, "[vke] fatal: %s\n", what);
    exit(1);
}

/* mesh vertex-memory arena (defined below, ahead of vke_shutdown) */
static void arena_destroy(void);

/* monotonic wall clock in nanoseconds (used by the Mojo side for the
 * VKE_BENCH world-build timings; independent of SDL/Vulkan init) */
int64_t vke_time_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000000 + (int64_t)ts.tv_nsec;
}

/* ------------------------------------------------------------------ */
/* game-data path resolution                                          */
/* ------------------------------------------------------------------ */

/* All game data (shaders/spv/..spv files, assets/..png files) used to be opened
 * relative to the current working directory only, so launching the
 * binary from anywhere else (double-click, `cd build && ./minecraft`)
 * silently produced a window showing only the clear color: every
 * pipeline and texture failed to load, and the draws then ran with no
 * pipeline bound. Data files are now resolved relative to the
 * executable as well: the working directory first, then the parent of
 * the executable's directory (the project root for build/minecraft),
 * then the executable's own directory. */

static const char *exe_dir(void)
{
    static char dir[512];
    static int ready = 0;
    if (!ready) {
        ready = 1;
        ssize_t n = readlink("/proc/self/exe", dir, sizeof(dir) - 1);
        if (n > 0) {
            dir[n] = '\0';
            char *slash = strrchr(dir, '/');
            if (slash) *slash = '\0'; else dir[0] = '\0';
        } else {
            dir[0] = '\0';
        }
    }
    return dir;
}

/* Returns `path` itself when the file is found as given (or is
 * absolute); otherwise returns a resolved candidate in `buf`; if
 * nothing matches, returns `path` so error messages show the
 * original name. */
static const char *resolve_path(const char *path, char *buf, size_t buflen)
{
    if (!path || path[0] == '/' || access(path, R_OK) == 0)
        return path;
    const char *ed = exe_dir();
    if (ed[0] != '\0') {
        if (snprintf(buf, buflen, "%s/../%s", ed, path) < (int)buflen
            && access(buf, R_OK) == 0)
            return buf;
        if (snprintf(buf, buflen, "%s/%s", ed, path) < (int)buflen
            && access(buf, R_OK) == 0)
            return buf;
    }
    return path;
}

/* Missing game data used to degrade into a clear-color-only window;
 * fail loudly instead (console + a message box for GUI launches). The
 * box is modal, so an alarm guarantees termination even on headless
 * displays where nobody can click it away. */
static void fatal_resource(const char *what, const char *path)
{
    char msg[768];
    fprintf(stderr, "[vke] fatal: %s: %s\n", what, path);
    fflush(stderr);
    snprintf(msg, sizeof(msg),
             "%s: %s\n\n"
             "Game data is looked up next to the executable (build/..) "
             "and in the working directory. Run ./build.sh and launch "
             "from the project root if the problem persists.",
             what, path);
    signal(SIGALRM, SIG_DFL);
    alarm(20);
    vke_sdl_alert("Minecraft (Mojo + Vulkan) - missing game data", msg);
    alarm(0);
    exit(1);
}

/* ------------------------------------------------------------------ */
/* memory / buffer / image helpers                                     */
/* ------------------------------------------------------------------ */

static uint32_t find_memory_type(uint32_t type_filter,
                                 VkMemoryPropertyFlags props)
{
    VkPhysicalDeviceMemoryProperties mem;
    vkGetPhysicalDeviceMemoryProperties(pdev, &mem);
    for (uint32_t i = 0; i < mem.memoryTypeCount; i++) {
        if ((type_filter & (1u << i)) &&
            (mem.memoryTypes[i].propertyFlags & props) == props)
            return i;
    }
    return 0xFFFFFFFFu;
}

static int create_buffer(VkDeviceSize size, VkBufferUsageFlags usage,
                         VkMemoryPropertyFlags props, VkBuffer *out_buf,
                         VkDeviceMemory *out_mem, void **out_mapped)
{
    VkBufferCreateInfo ci = {0};
    ci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
    ci.size = size;
    ci.usage = usage;
    ci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    if (vkCreateBuffer(dev, &ci, NULL, out_buf) != VK_SUCCESS) return -1;

    VkMemoryRequirements req;
    vkGetBufferMemoryRequirements(dev, *out_buf, &req);
    VkMemoryAllocateInfo ai = {0};
    ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    ai.allocationSize = req.size;
    ai.memoryTypeIndex = find_memory_type(req.memoryTypeBits, props);
    if (ai.memoryTypeIndex == 0xFFFFFFFFu) return -1;
    if (vkAllocateMemory(dev, &ai, NULL, out_mem) != VK_SUCCESS) return -1;
    vkBindBufferMemory(dev, *out_buf, *out_mem, 0);
    if (out_mapped) {
        if (vkMapMemory(dev, *out_mem, 0, size, 0, out_mapped) != VK_SUCCESS)
            return -1;
    }
    return 0;
}

static int create_image_2d(uint32_t w, uint32_t h, uint32_t layers,
                           uint32_t mips, VkFormat fmt,
                           VkImageUsageFlags usage, VkImageAspectFlags aspect,
                           VkImageViewType view_type,
                           VkImage *out_img, VkDeviceMemory *out_mem,
                           VkImageView *out_view)
{
    VkImageCreateInfo ci = {0};
    ci.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
    ci.imageType = VK_IMAGE_TYPE_2D;
    ci.format = fmt;
    ci.extent.width = w;
    ci.extent.height = h;
    ci.extent.depth = 1;
    ci.mipLevels = mips;
    ci.arrayLayers = layers;
    ci.samples = VK_SAMPLE_COUNT_1_BIT;
    ci.tiling = VK_IMAGE_TILING_OPTIMAL;
    ci.usage = usage;
    ci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    ci.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    if (vkCreateImage(dev, &ci, NULL, out_img) != VK_SUCCESS) return -1;

    VkMemoryRequirements req;
    vkGetImageMemoryRequirements(dev, *out_img, &req);
    VkMemoryAllocateInfo ai = {0};
    ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    ai.allocationSize = req.size;
    ai.memoryTypeIndex =
        find_memory_type(req.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    if (ai.memoryTypeIndex == 0xFFFFFFFFu) {
        ai.memoryTypeIndex = find_memory_type(req.memoryTypeBits,
                                              VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT);
    }
    if (ai.memoryTypeIndex == 0xFFFFFFFFu) return -1;
    if (vkAllocateMemory(dev, &ai, NULL, out_mem) != VK_SUCCESS) return -1;
    vkBindImageMemory(dev, *out_img, *out_mem, 0);

    VkImageViewCreateInfo vi = {0};
    vi.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
    vi.image = *out_img;
    vi.viewType = view_type;
    vi.format = fmt;
    vi.subresourceRange.aspectMask = aspect;
    vi.subresourceRange.baseMipLevel = 0;
    vi.subresourceRange.levelCount = mips;
    vi.subresourceRange.baseArrayLayer = 0;
    vi.subresourceRange.layerCount = layers;
    if (vkCreateImageView(dev, &vi, NULL, out_view) != VK_SUCCESS) return -1;
    return 0;
}

/* one-shot command recording for init-time uploads */
static VkCommandBuffer begin_one_shot(void)
{
    VkCommandBufferAllocateInfo ai = {0};
    ai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
    ai.commandPool = cmd_pool;
    ai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
    ai.commandBufferCount = 1;
    VkCommandBuffer buf;
    if (vkAllocateCommandBuffers(dev, &ai, &buf) != VK_SUCCESS)
        fatal("vkAllocateCommandBuffers");
    VkCommandBufferBeginInfo bi = {0};
    bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
    bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    vkBeginCommandBuffer(buf, &bi);
    return buf;
}

static void submit_one_shot(VkCommandBuffer buf)
{
    vkEndCommandBuffer(buf);
    VkSubmitInfo si = {0};
    si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    si.commandBufferCount = 1;
    si.pCommandBuffers = &buf;
    if (vkQueueSubmit(queue_graphics, 1, &si, VK_NULL_HANDLE) != VK_SUCCESS)
        fatal("vkQueueSubmit(one-shot)");
    vkQueueWaitIdle(queue_graphics);
    vkFreeCommandBuffers(dev, cmd_pool, 1, &buf);
}

static void image_barrier(VkCommandBuffer cb, VkImage img,
                          VkPipelineStageFlags src_stage,
                          VkPipelineStageFlags dst_stage,
                          VkAccessFlags src_access, VkAccessFlags dst_access,
                          VkImageAspectFlags aspect,
                          VkImageLayout old_layout, VkImageLayout new_layout,
                          uint32_t base_mip, uint32_t mip_count,
                          uint32_t layer_count)
{
    VkImageMemoryBarrier b = {0};
    b.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
    b.srcAccessMask = src_access;
    b.dstAccessMask = dst_access;
    b.oldLayout = old_layout;
    b.newLayout = new_layout;
    b.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    b.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    b.image = img;
    b.subresourceRange.aspectMask = aspect;
    b.subresourceRange.baseMipLevel = base_mip;
    b.subresourceRange.levelCount = mip_count;
    b.subresourceRange.baseArrayLayer = 0;
    b.subresourceRange.layerCount = layer_count;
    vkCmdPipelineBarrier(cb, src_stage, dst_stage, 0, 0, NULL, 0, NULL, 1, &b);
}

/* ------------------------------------------------------------------ */
/* instance / device                                                  */
/* ------------------------------------------------------------------ */

static VKAPI_ATTR VkBool32 VKAPI_CALL debug_callback(
    VkDebugUtilsMessageSeverityFlagBitsEXT severity,
    VkDebugUtilsMessageTypeFlagsEXT types,
    const VkDebugUtilsMessengerCallbackDataEXT *data, void *user_data)
{
    (void)severity; (void)types; (void)user_data;
    fprintf(stderr, "[vke-validation] %s\n", data->pMessage);
    return VK_FALSE;
}

static int create_instance(void)
{
    const char *const *sdl_exts = vke_sdl_vk_extensions();
    uint32_t sdl_ext_count = vke_sdl_vk_extension_count();
    const char *exts[64];
    uint32_t ext_count = 0;
    if (sdl_ext_count > 48) return -1;
    for (uint32_t i = 0; i < sdl_ext_count; i++)
        exts[ext_count++] = sdl_exts[i];
    int validation = getenv("VKE_VALIDATION") ? 1 : 0;
    if (validation)
        exts[ext_count++] = VK_EXT_DEBUG_UTILS_EXTENSION_NAME;

    const char *layers[1] = {"VK_LAYER_KHRONOS_validation"};

    VkApplicationInfo app = {0};
    app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
    app.pApplicationName = "Minecraft (Mojo + Vulkan)";
    app.pEngineName = "vke-shim";
    app.apiVersion = VK_API_VERSION_1_1;

    VkInstanceCreateInfo ci = {0};
    ci.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    ci.pApplicationInfo = &app;
    ci.enabledExtensionCount = ext_count;
    ci.ppEnabledExtensionNames = exts;
    if (validation) {
        ci.enabledLayerCount = 1;
        ci.ppEnabledLayerNames = layers;
    }
    VkResult r = vkCreateInstance(&ci, NULL, &vk_inst);
    if (r != VK_SUCCESS) {
        fprintf(stderr, "[vke] vkCreateInstance failed (%d)\n", r);
        return -1;
    }
    if (validation) {
        VkDebugUtilsMessengerCreateInfoEXT mi = {0};
        mi.sType = VK_STRUCTURE_TYPE_DEBUG_UTILS_MESSENGER_CREATE_INFO_EXT;
        mi.messageSeverity = VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT |
                             VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT;
        mi.messageType = VK_DEBUG_UTILS_MESSAGE_TYPE_GENERAL_BIT_EXT |
                         VK_DEBUG_UTILS_MESSAGE_TYPE_VALIDATION_BIT_EXT |
                         VK_DEBUG_UTILS_MESSAGE_TYPE_PERFORMANCE_BIT_EXT;
        mi.pfnUserCallback = debug_callback;
        /* vk_loader_load_instance() has not run yet (it is called after
         * this function returns), so resolve the entry point directly. */
        PFN_vkCreateDebugUtilsMessengerEXT create_messenger =
            (PFN_vkCreateDebugUtilsMessengerEXT)pvkGetInstanceProcAddr(
                vk_inst, "vkCreateDebugUtilsMessengerEXT");
        if (create_messenger)
            create_messenger(vk_inst, &mi, NULL, &dbg_messenger);
    }
    return 0;
}

static int pick_physical_device(void)
{
    uint32_t count = 0;
    vkEnumeratePhysicalDevices(vk_inst, &count, NULL);
    if (count == 0) {
        fprintf(stderr, "[vke] no Vulkan physical device\n");
        return -1;
    }
    VkPhysicalDevice *devices = malloc(sizeof(VkPhysicalDevice) * count);
    vkEnumeratePhysicalDevices(vk_inst, &count, devices);

    int best = -1, best_score = -1;
    for (uint32_t i = 0; i < count; i++) {
        VkPhysicalDeviceProperties props;
        vkGetPhysicalDeviceProperties(devices[i], &props);
        uint32_t fam_count = 0;
        vkGetPhysicalDeviceQueueFamilyProperties(devices[i], &fam_count, NULL);
        VkQueueFamilyProperties *fams =
            malloc(sizeof(VkQueueFamilyProperties) * fam_count);
        vkGetPhysicalDeviceQueueFamilyProperties(devices[i], &fam_count, fams);

        int graphics = -1, present = -1;
        for (uint32_t f = 0; f < fam_count; f++) {
            if ((fams[f].queueFlags & VK_QUEUE_GRAPHICS_BIT) && graphics < 0)
                graphics = f;
            VkBool32 supported = VK_FALSE;
            vkGetPhysicalDeviceSurfaceSupportKHR(devices[i], f, vk_surface,
                                                 &supported);
            if (supported && present < 0)
                present = f;
        }
        free(fams);
        if (graphics < 0 || present < 0)
            continue;

        int score = 1;
        if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU) score += 100;
        else if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU) score += 50;
        if (score > best_score) {
            best_score = score;
            best = (int)i;
            q_graphics = graphics;
            q_present = present;
            /* the original asked moderngl for anisotropy=32 (it clamps);
             * Vulkan requires honoring the device limit */
            g_max_aniso = props.limits.maxSamplerAnisotropy;
        }
    }
    if (best < 0) {
        fprintf(stderr, "[vke] no device with graphics+present queues\n");
        free(devices);
        return -1;
    }

    pdev = devices[best];
    free(devices);

    q_same = (q_graphics == q_present) ? 1 : 0;

    VkPhysicalDeviceFeatures feats;
    vkGetPhysicalDeviceFeatures(pdev, &feats);
    g_has_aniso = feats.samplerAnisotropy ? 1 : 0;
    /* BLOCK OUTLINE: wideLines (lineWidth > 1) is an optional Vulkan
     * feature -- nearly universal on desktop GPUs, absent on some
     * mobile/embedded. Supported: the selection outline draws 2 px wide
     * ("a bit more obvious" than the old 1 px hairline); unsupported:
     * it stays a crisp 1 px line (spec forbids other values). */
    g_has_wide_lines = feats.wideLines ? 1 : 0;
    fprintf(stderr, "[vke] device features: wideLines=%d\n", g_has_wide_lines);
    return 0;
}

static int create_logical_device(void)
{
    float priority = 1.0f;
    VkDeviceQueueCreateInfo qinfos[2];
    memset(qinfos, 0, sizeof(qinfos));  /* pNext/flags must not be garbage */
    qinfos[0].sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
    qinfos[0].queueFamilyIndex = q_graphics;
    qinfos[0].queueCount = 1;
    qinfos[0].pQueuePriorities = &priority;
    qinfos[1].sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
    qinfos[1].queueFamilyIndex = q_present;
    qinfos[1].queueCount = 1;
    qinfos[1].pQueuePriorities = &priority;

    const char *exts[1] = {VK_KHR_SWAPCHAIN_EXTENSION_NAME};
    VkPhysicalDeviceFeatures feats = {0};
    feats.samplerAnisotropy = g_has_aniso ? VK_TRUE : VK_FALSE;
    feats.wideLines = g_has_wide_lines ? VK_TRUE : VK_FALSE;

    VkDeviceCreateInfo ci = {0};
    ci.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
    ci.queueCreateInfoCount = q_same ? 1 : 2;
    ci.pQueueCreateInfos = qinfos;
    ci.enabledExtensionCount = 1;
    ci.ppEnabledExtensionNames = exts;
    ci.pEnabledFeatures = &feats;
    if (vkCreateDevice(pdev, &ci, NULL, &dev) != VK_SUCCESS) {
        fprintf(stderr, "[vke] vkCreateDevice failed\n");
        return -1;
    }
    vkGetDeviceQueue(dev, q_graphics, 0, &queue_graphics);
    vkGetDeviceQueue(dev, q_present, 0, &queue_present);
    return 0;
}

/* ------------------------------------------------------------------ */
/* swapchain / renderpass / framebuffers                              */
/* ------------------------------------------------------------------ */

static void destroy_swapchain_objects(void)
{
    if (swap_fbs) {
        for (uint32_t i = 0; i < swap_img_count; i++)
            if (swap_fbs[i]) vkDestroyFramebuffer(dev, swap_fbs[i], NULL);
        free(swap_fbs); swap_fbs = NULL;
    }
    if (swap_views) {
        for (uint32_t i = 0; i < swap_img_count; i++)
            if (swap_views[i]) vkDestroyImageView(dev, swap_views[i], NULL);
        free(swap_views); swap_views = NULL;
    }
    if (swap_imgs) { free(swap_imgs); swap_imgs = NULL; }
    if (rp) { vkDestroyRenderPass(dev, rp, NULL); rp = VK_NULL_HANDLE; }
    if (depth_view) { vkDestroyImageView(dev, depth_view, NULL); depth_view = VK_NULL_HANDLE; }
    if (depth_img) { vkDestroyImage(dev, depth_img, NULL); depth_img = VK_NULL_HANDLE; }
    if (depth_mem) { vkFreeMemory(dev, depth_mem, NULL); depth_mem = VK_NULL_HANDLE; }
    if (swap) { vkDestroySwapchainKHR(dev, swap, NULL); swap = VK_NULL_HANDLE; }
}

static int create_swapchain_objects(void)
{
    VkSurfaceCapabilitiesKHR caps;
    vkGetPhysicalDeviceSurfaceCapabilitiesKHR(pdev, vk_surface, &caps);

    /* choose surface format */
    uint32_t fmt_count = 0;
    vkGetPhysicalDeviceSurfaceFormatsKHR(pdev, vk_surface, &fmt_count, NULL);
    VkSurfaceFormatKHR *fmts = malloc(sizeof(VkSurfaceFormatKHR) * fmt_count);
    vkGetPhysicalDeviceSurfaceFormatsKHR(pdev, vk_surface, &fmt_count, fmts);
    VkSurfaceFormatKHR chosen = fmts[0];
    for (uint32_t i = 0; i < fmt_count; i++) {
        if (fmts[i].format == VK_FORMAT_B8G8R8A8_UNORM &&
            fmts[i].colorSpace == VK_COLOR_SPACE_SRGB_NONLINEAR_KHR) {
            chosen = fmts[i];
            break;
        }
    }
    free(fmts);
    swap_fmt = chosen.format;

    /* choose present mode (uncapped first, like the original) */
    uint32_t pm_count = 0;
    vkGetPhysicalDeviceSurfacePresentModesKHR(pdev, vk_surface, &pm_count, NULL);
    VkPresentModeKHR *pms = malloc(sizeof(VkPresentModeKHR) * pm_count);
    vkGetPhysicalDeviceSurfacePresentModesKHR(pdev, vk_surface, &pm_count, pms);
    VkPresentModeKHR pm = VK_PRESENT_MODE_FIFO_KHR;
    for (uint32_t i = 0; i < pm_count; i++) {
        if (pms[i] == VK_PRESENT_MODE_MAILBOX_KHR) { pm = pms[i]; break; }
        if (pms[i] == VK_PRESENT_MODE_IMMEDIATE_KHR && pm == VK_PRESENT_MODE_FIFO_KHR)
            pm = VK_PRESENT_MODE_IMMEDIATE_KHR;
    }
    free(pms);

    /* image count */
    uint32_t img_count = caps.minImageCount + 1;
    if (caps.maxImageCount > 0 && img_count > caps.maxImageCount)
        img_count = caps.maxImageCount;

    /* extent: match what the compositor actually displays.
     * currentExtent is authoritative on X11; compositors that do not
     * report one (currentExtent == 0xFFFFFFFF, e.g. Wayland) need the
     * window's own Vulkan drawable size -- falling back to
     * maxImageExtent (the whole monitor) made the compositor stretch a
     * full-monitor swapchain image into the smaller window, visibly
     * distorting the world's proportions. */
    if (caps.currentExtent.width != 0xFFFFFFFFu
        && caps.currentExtent.width != 0) {
        swap_extent = caps.currentExtent;
        if (getenv("VKE_DEBUG_RESIZE"))
            fprintf(stderr, "[vke] surface currentExtent %ux%u\n",
                    swap_extent.width, swap_extent.height);
    } else {
        int dw = 0, dh = 0;
        vke_sdl_drawable_size(&dw, &dh);
        if (dw <= 0 || dh <= 0)
            vke_window_size(&dw, &dh);
        if (dw <= 0 || dh <= 0) {
            dw = (int)caps.maxImageExtent.width;
            dh = (int)caps.maxImageExtent.height;
        }
        if (dw < (int)caps.minImageExtent.width)
            dw = (int)caps.minImageExtent.width;
        if (dw > (int)caps.maxImageExtent.width)
            dw = (int)caps.maxImageExtent.width;
        if (dh < (int)caps.minImageExtent.height)
            dh = (int)caps.minImageExtent.height;
        if (dh > (int)caps.maxImageExtent.height)
            dh = (int)caps.maxImageExtent.height;
        swap_extent.width = (uint32_t)dw;
        swap_extent.height = (uint32_t)dh;
        fprintf(stderr, "[vke] surface reports no currentExtent: using "
                        "window drawable size %ux%u\n",
                swap_extent.width, swap_extent.height);
    }

    VkSwapchainCreateInfoKHR ci = {0};
    ci.sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR;
    ci.surface = vk_surface;
    ci.minImageCount = img_count;
    ci.imageFormat = chosen.format;
    ci.imageColorSpace = chosen.colorSpace;
    ci.imageExtent = swap_extent;
    ci.imageArrayLayers = 1;
    ci.imageUsage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT |
                     VK_IMAGE_USAGE_TRANSFER_SRC_BIT; /* VKE_SNAP readback */
    ci.imageSharingMode = VK_SHARING_MODE_EXCLUSIVE;
    ci.preTransform = caps.currentTransform;
    ci.compositeAlpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
    ci.presentMode = pm;
    ci.clipped = VK_TRUE;
    ci.oldSwapchain = swap; /* may be NULL */
    if (vkCreateSwapchainKHR(dev, &ci, NULL, &swap) != VK_SUCCESS) {
        fprintf(stderr, "[vke] vkCreateSwapchainKHR failed\n");
        return -1;
    }
    /* destroy the old swapchain after successful recreate */
    if (ci.oldSwapchain) {
        vkDestroySwapchainKHR(dev, ci.oldSwapchain, NULL);
        ci.oldSwapchain = VK_NULL_HANDLE;
    }

    vkGetSwapchainImagesKHR(dev, swap, &swap_img_count, NULL);
    swap_imgs = malloc(sizeof(VkImage) * swap_img_count);
    vkGetSwapchainImagesKHR(dev, swap, &swap_img_count, swap_imgs);

    swap_views = malloc(sizeof(VkImageView) * swap_img_count);
    for (uint32_t i = 0; i < swap_img_count; i++) {
        VkImageViewCreateInfo vi = {0};
        vi.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
        vi.image = swap_imgs[i];
        vi.viewType = VK_IMAGE_VIEW_TYPE_2D;
        vi.format = swap_fmt;
        vi.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        vi.subresourceRange.levelCount = 1;
        vi.subresourceRange.layerCount = 1;
        if (vkCreateImageView(dev, &vi, NULL, &swap_views[i]) != VK_SUCCESS)
            return -1;
    }

    /* depth buffer (DEPTH_SIZE=24 in the original; D32 chosen) */
    if (create_image_2d(swap_extent.width, swap_extent.height, 1, 1,
                        VK_FORMAT_D32_SFLOAT,
                        VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT,
                        VK_IMAGE_ASPECT_DEPTH_BIT,
                        VK_IMAGE_VIEW_TYPE_2D,
                        &depth_img, &depth_mem, &depth_view) != 0) {
        fprintf(stderr, "[vke] depth image creation failed\n");
        return -1;
    }

    /* render pass: color + depth, single subpass */
    VkAttachmentDescription attachments[2];
    memset(attachments, 0, sizeof(attachments));
    attachments[0].format = swap_fmt;
    attachments[0].samples = VK_SAMPLE_COUNT_1_BIT;
    attachments[0].loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
    attachments[0].storeOp = VK_ATTACHMENT_STORE_OP_STORE;
    attachments[0].stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    attachments[0].stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
    attachments[0].initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    attachments[0].finalLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
    attachments[1].format = VK_FORMAT_D32_SFLOAT;
    attachments[1].samples = VK_SAMPLE_COUNT_1_BIT;
    attachments[1].loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
    attachments[1].storeOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
    attachments[1].stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    attachments[1].stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
    attachments[1].initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    attachments[1].finalLayout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;

    VkAttachmentReference color_ref = {0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
    VkAttachmentReference depth_ref = {1, VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL};

    VkSubpassDescription subpass = {0};
    subpass.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
    subpass.colorAttachmentCount = 1;
    subpass.pColorAttachments = &color_ref;
    subpass.pDepthStencilAttachment = &depth_ref;

    VkSubpassDependency dep = {0};
    dep.srcSubpass = VK_SUBPASS_EXTERNAL;
    dep.dstSubpass = 0;
    dep.srcStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT |
                       VK_PIPELINE_STAGE_EARLY_FRAGMENT_TESTS_BIT;
    dep.dstStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT |
                       VK_PIPELINE_STAGE_EARLY_FRAGMENT_TESTS_BIT;
    dep.srcAccessMask = 0;
    dep.dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT |
                        VK_ACCESS_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT;

    VkRenderPassCreateInfo rci = {0};
    rci.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
    rci.attachmentCount = 2;
    rci.pAttachments = attachments;
    rci.subpassCount = 1;
    rci.pSubpasses = &subpass;
    rci.dependencyCount = 1;
    rci.pDependencies = &dep;
    if (vkCreateRenderPass(dev, &rci, NULL, &rp) != VK_SUCCESS) return -1;

    swap_fbs = malloc(sizeof(VkFramebuffer) * swap_img_count);
    for (uint32_t i = 0; i < swap_img_count; i++) {
        VkImageView views[2] = {swap_views[i], depth_view};
        VkFramebufferCreateInfo fi = {0};
        fi.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO;
        fi.renderPass = rp;
        fi.attachmentCount = 2;
        fi.pAttachments = views;
        fi.width = swap_extent.width;
        fi.height = swap_extent.height;
        fi.layers = 1;
        if (vkCreateFramebuffer(dev, &fi, NULL, &swap_fbs[i]) != VK_SUCCESS)
            return -1;
    }
    return 0;
}

static int recreate_swapchain(void)
{
    vkQueueWaitIdle(queue_graphics);
    destroy_swapchain_objects();
    if (create_swapchain_objects() != 0) {
        /* minimized / zero-size surface: stay frameless; the game skips
         * frames and retries (a hard fatal here used to CRASH on
         * minimize). The previous swapchain objects were already
         * destroyed, so the callers must tolerate swap == NULL. */
        fprintf(stderr, "[vke] swapchain recreation failed (minimized?) "
                        "-- will retry\n");
        return -1;
    }
    return 0;
}

/* ------------------------------------------------------------------ */
/* descriptors / sampler / pipeline layout                            */
/* ------------------------------------------------------------------ */

static int create_descriptor_objects(void)
{
    /* shared sampler: (NEAREST, NEAREST) filter like the original;
     * maxLod=0 replicates GL_NEAREST base-level sampling.
     * REPEAT addressing matches moderngl's default wrap mode -- the
     * chunk shader samples negative/wrapped UVs (face_uv.x =
     * uv.x/3 - min(face_id,2)/3) to select the side/bottom tiles, so
     * CLAMP_TO_EDGE would flatten 5 of 6 faces to the left-edge texel. */
    VkSamplerCreateInfo sci = {0};
    sci.sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO;
    sci.magFilter = VK_FILTER_NEAREST;
    sci.minFilter = VK_FILTER_NEAREST;
    sci.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;
    sci.addressModeU = VK_SAMPLER_ADDRESS_MODE_REPEAT;
    sci.addressModeV = VK_SAMPLER_ADDRESS_MODE_REPEAT;
    sci.addressModeW = VK_SAMPLER_ADDRESS_MODE_REPEAT;
    sci.maxLod = 0.0f;
    /* Anisotropy deliberately OFF even though the original requested
     * .anisotropy=32: with NEAREST/NEAREST filters the original's GL
     * driver never applied it, but the Vulkan sampler would on real
     * GPUs -- 32x anisotropic footprints smear across the neighboring
     * tiles of the 3-wide block atlas at grazing angles, so faces pick
     * up wrong-tile texels (grass tops dirt-smearing etc.). NEAREST
     * matches the original's crisp texel look. */
    if (vkCreateSampler(dev, &sci, NULL, &sampler) != VK_SUCCESS) return -1;

    /* set layout: b0 globals UBO, b1 tex array, b2/b3/b4 2D textures
     * (b4 = settings-menu font atlas) */
    VkDescriptorSetLayoutBinding bindings[5];
    memset(bindings, 0, sizeof(bindings));
    bindings[0].binding = 0;
    bindings[0].descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
    bindings[0].descriptorCount = 1;
    bindings[0].stageFlags = VK_SHADER_STAGE_VERTEX_BIT |
                            VK_SHADER_STAGE_FRAGMENT_BIT;
    for (int i = 1; i <= 4; i++) {
        bindings[i].binding = (uint32_t)i;
        bindings[i].descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
        bindings[i].descriptorCount = 1;
        bindings[i].stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT;
    }
    VkDescriptorSetLayoutCreateInfo dci = {0};
    dci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
    dci.bindingCount = 5;
    dci.pBindings = bindings;
    if (vkCreateDescriptorSetLayout(dev, &dci, NULL, &ds_layout) != VK_SUCCESS)
        return -1;

    /* push constants: mat4 m_model + vec4 misc (80 bytes) */
    VkPushConstantRange push = {0};
    push.stageFlags = VK_SHADER_STAGE_VERTEX_BIT |
                      VK_SHADER_STAGE_FRAGMENT_BIT;
    push.offset = 0;
    push.size = PUSH_RANGE_BYTES;
    VkPipelineLayoutCreateInfo pci = {0};
    pci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    pci.setLayoutCount = 1;
    pci.pSetLayouts = &ds_layout;
    pci.pushConstantRangeCount = 1;
    pci.pPushConstantRanges = &push;
    if (vkCreatePipelineLayout(dev, &pci, NULL, &pipe_layout) != VK_SUCCESS)
        return -1;

    /* globals UBO (host visible, persistently mapped) */
    if (create_buffer(GLOBALS_UBO_BYTES, VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT,
                      VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                      VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                      &ubo_buf, &ubo_mem, (void **)&ubo_map) != 0)
        return -1;
    memset(ubo_map, 0, GLOBALS_UBO_BYTES);

    /* pool + set (4 combined image sampler bindings written once each) */
    VkDescriptorPoolSize sizes[2];
    memset(sizes, 0, sizeof(sizes));
    sizes[0].type = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
    sizes[0].descriptorCount = 2;
    sizes[1].type = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
    sizes[1].descriptorCount = 8;
    VkDescriptorPoolCreateInfo pool_ci = {0};
    pool_ci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
    pool_ci.poolSizeCount = 2;
    pool_ci.pPoolSizes = sizes;
    pool_ci.maxSets = 2;
    if (vkCreateDescriptorPool(dev, &pool_ci, NULL, &ds_pool) != VK_SUCCESS)
        return -1;

    VkDescriptorSetAllocateInfo sai = {0};
    sai.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
    sai.descriptorPool = ds_pool;
    sai.descriptorSetCount = 1;
    sai.pSetLayouts = &ds_layout;
    if (vkAllocateDescriptorSets(dev, &sai, &ds_set) != VK_SUCCESS)
        return -1;

    /* write the UBO binding right away */
    VkDescriptorBufferInfo bi = {0};
    bi.buffer = ubo_buf;
    bi.offset = 0;
    bi.range = GLOBALS_UBO_BYTES;
    VkWriteDescriptorSet wr = {0};
    wr.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    wr.dstSet = ds_set;
    wr.dstBinding = 0;
    wr.descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
    wr.descriptorCount = 1;
    wr.pBufferInfo = &bi;
    vkUpdateDescriptorSets(dev, 1, &wr, 0, NULL);
    return 0;
}

static void write_texture_descriptor(int binding, VkImageView view)
{
    VkDescriptorImageInfo ii = {0};
    ii.sampler = sampler;
    ii.imageView = view;
    ii.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    VkWriteDescriptorSet wr = {0};
    wr.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    wr.dstSet = ds_set;
    wr.dstBinding = (uint32_t)binding;
    wr.descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
    wr.descriptorCount = 1;
    wr.pImageInfo = &ii;
    vkUpdateDescriptorSets(dev, 1, &wr, 0, NULL);
}

/* ------------------------------------------------------------------ */
/* vke_init / vke_shutdown                                            */
/* ------------------------------------------------------------------ */

int vke_init(int width, int height, const char *title)
{
    /* streamed worlds churn hundreds of KB per column (voxel buffers,
     * record arrays): keep glibc from munmapping them on every free, so
     * malloc reuse makes column load/unload cheap (one-line tuning, the
     * arena below already does the same for mesh vertex data). */
    mallopt(M_MMAP_THRESHOLD, 8 * 1024 * 1024);

    memset(g_meshes, 0, sizeof(g_meshes));
    memset(g_pipes, 0, sizeof(g_pipes));
    memset(g_textures, 0, sizeof(g_textures));
    g_fb_w = width;
    g_fb_h = height;

    if (vke_sdl_init(width, height, title) != 0) return -1;
    if (vk_loader_bootstrap() != 0) return -1;
    vk_loader_load_global();
    if (create_instance() != 0) return -1;
    vk_loader_load_instance(vk_inst);
    if (vke_sdl_create_surface(vk_inst, &vk_surface) != 0) {
        fprintf(stderr, "[vke] SDL_Vulkan_CreateSurface failed\n");
        return -1;
    }
    if (pick_physical_device() != 0) return -1;
    if (create_logical_device() != 0) return -1;

    /* command pool + per-frame command buffer */
    VkCommandPoolCreateInfo cpi = {0};
    cpi.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
    cpi.queueFamilyIndex = q_graphics;
    cpi.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
    if (vkCreateCommandPool(dev, &cpi, NULL, &cmd_pool) != VK_SUCCESS)
        return -1;
    VkCommandBufferAllocateInfo cai = {0};
    cai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
    cai.commandPool = cmd_pool;
    cai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
    cai.commandBufferCount = 1;
    if (vkAllocateCommandBuffers(dev, &cai, &cmd) != VK_SUCCESS) return -1;

    /* sync objects (fence starts signaled for frame 0) */
    VkSemaphoreCreateInfo sci = {0};
    sci.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO;
    if (vkCreateSemaphore(dev, &sci, NULL, &sem_acq) != VK_SUCCESS ||
        vkCreateSemaphore(dev, &sci, NULL, &sem_rnd) != VK_SUCCESS)
        return -1;
    VkFenceCreateInfo fci = {0};
    fci.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
    fci.flags = VK_FENCE_CREATE_SIGNALED_BIT;
    if (vkCreateFence(dev, &fci, NULL, &frame_fence) != VK_SUCCESS) return -1;

    if (create_swapchain_objects() != 0) return -1;
    if (create_descriptor_objects() != 0) return -1;
    return 0;
}

void vke_shutdown(void)
{
    if (!dev) return;
    vkQueueWaitIdle(queue_graphics);
    destroy_swapchain_objects();
    if (sampler) vkDestroySampler(dev, sampler, NULL);
    if (ds_set) { /* freed with the pool */ }
    if (ds_pool) vkDestroyDescriptorPool(dev, ds_pool, NULL);
    if (ds_layout) vkDestroyDescriptorSetLayout(dev, ds_layout, NULL);
    if (pipe_layout) vkDestroyPipelineLayout(dev, pipe_layout, NULL);
    for (int i = 0; i < MAX_MESHES; i++) {
        if (g_meshes[i].used) vke_mesh_free(i + 1);
    }
    arena_destroy();   /* mesh vertex-memory blocks (see mesh arena) */
    for (int i = 0; i < MAX_PIPES; i++) {
        if (g_pipes[i].used) vkDestroyPipeline(dev, g_pipes[i].pipe, NULL);
    }
    for (int i = 0; i < MAX_TEXTURES; i++) {
        if (g_textures[i].used) {
            vkDestroyImageView(dev, g_textures[i].view, NULL);
            vkDestroyImage(dev, g_textures[i].img, NULL);
            vkFreeMemory(dev, g_textures[i].mem, NULL);
        }
    }
    if (ubo_map) vkUnmapMemory(dev, ubo_mem);
    if (ubo_buf) vkDestroyBuffer(dev, ubo_buf, NULL);
    if (ubo_mem) vkFreeMemory(dev, ubo_mem, NULL);
    if (frame_fence) vkDestroyFence(dev, frame_fence, NULL);
    if (sem_acq) vkDestroySemaphore(dev, sem_acq, NULL);
    if (sem_rnd) vkDestroySemaphore(dev, sem_rnd, NULL);
    if (snap_buf) vkDestroyBuffer(dev, snap_buf, NULL);
    if (snap_mem) vkFreeMemory(dev, snap_mem, NULL);
    snap_buf = VK_NULL_HANDLE;
    snap_mem = VK_NULL_HANDLE;
    snap_map = NULL;
    if (cmd_pool) vkDestroyCommandPool(dev, cmd_pool, NULL);
    if (dev) vkDestroyDevice(dev, NULL);
    if (dbg_messenger) vkDestroyDebugUtilsMessengerEXT(vk_inst, dbg_messenger, NULL);
    if (vk_inst) vkDestroyInstance(vk_inst, NULL);
    vke_sdl_quit();
}

/* ------------------------------------------------------------------ */
/* frame loop                                                         */
/* ------------------------------------------------------------------ */

/* ---- screenshot readback (VKE_SNAP="1,60,300"): after the render pass
 * the swap image is in PRESENT_SRC layout; transition it to TRANSFER_SRC,
 * copy to a host buffer, transition back, and dump the raw pixels after
 * the queue submit completes. Byte order follows swap_fmt (BGRA8 or RGBA8);
 * tools/raw2png.py converts. */
static int g_snap_parsed = 0;

static void snap_parse_env(void)
{
    const char *e = getenv("VKE_SNAP");
    g_snap_parsed = 1;
    if (!e) return;
    const char *p = e;
    while (*p && g_snap_count < 64) {
        char *end;
        long v = strtol(p, &end, 10);
        if (end == p) break;
        g_snap_frames[g_snap_count++] = (int)v;
        p = end;
        if (*p == ',') p++;
    }
    if (g_snap_count)
        fprintf(stderr, "[vke] VKE_SNAP: will dump %d frame(s) as raw RGBA\n",
                g_snap_count);
}

static void snap_record_copy(int frame_no)
{
    if (!snap_buf) {
        size_t bytes = (size_t)swap_extent.width * swap_extent.height * 4;
        VkDeviceMemory mem;
        void *map;
        if (create_buffer((VkDeviceSize)bytes,
                          VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                          VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                          VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                          &snap_buf, &mem, &map) != 0) {
            fprintf(stderr, "[vke] snap buffer alloc failed\n");
            return;
        }
        snap_mem = mem;
        snap_map = map;
    }
    VkImage img = swap_imgs[cur_swap_image];

    /* PRESENT_SRC -> TRANSFER_SRC */
    image_barrier(cmd, img, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
                  VK_PIPELINE_STAGE_TRANSFER_BIT,
                  VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
                  VK_ACCESS_TRANSFER_READ_BIT, VK_IMAGE_ASPECT_COLOR_BIT,
                  VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,
                  VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, 0, 1, 1);

    VkBufferImageCopy c = {0};
    c.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    c.imageSubresource.layerCount = 1;
    c.imageExtent.width = swap_extent.width;
    c.imageExtent.height = swap_extent.height;
    c.imageExtent.depth = 1;
    vkCmdCopyImageToBuffer(cmd, img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                           snap_buf, 1, &c);

    /* TRANSFER_SRC -> PRESENT_SRC (restore the layout present expects) */
    image_barrier(cmd, img, VK_PIPELINE_STAGE_TRANSFER_BIT,
                  VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT,
                  VK_ACCESS_TRANSFER_READ_BIT, 0, VK_IMAGE_ASPECT_COLOR_BIT,
                  VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                  VK_IMAGE_LAYOUT_PRESENT_SRC_KHR, 0, 1, 1);
    g_snap_pending = frame_no;
}

static void snap_write_file(int frame_no)
{
    char name[64];
    snprintf(name, sizeof(name), "snap_%04d.raw", frame_no);
    size_t bytes = (size_t)swap_extent.width * swap_extent.height * 4;
    FILE *f = fopen(name, "wb");
    if (!f) {
        fprintf(stderr, "[vke] cannot write %s\n", name);
        return;
    }
    fwrite(snap_map, 1, bytes, f);
    fclose(f);
    fprintf(stderr, "[vke] wrote %s (%ux%u)\n", name,
            swap_extent.width, swap_extent.height);
    g_snap_pending = 0;
}

void vke_fb_size(int *w, int *h)
{
    /* actual swapchain extent (drives the settings-menu layout) */
    if (w) *w = (int)swap_extent.width;
    if (h) *h = (int)swap_extent.height;
}

/* ---- persisted options (options.txt) ----------------------------------
 * The ESC menu persists the render distance and the GUI scale so the
 * settings survive restarts (like Minecraft's options.txt). The file is
 * resolved with the same search order as the game data (shaders/spv,
 * assets/): working directory first, then the executable's parent
 * directory (the project root for build/minecraft), then the
 * executable's own directory -- so reads find what writes wrote no
 * matter where the game was launched from. Format: one "key=value" per
 * line, '#' starts a comment. */
#define CFG_MAX_FILE (16 * 1024)

static const char *config_resolve(char *buf, size_t buflen, int for_write)
{
    const char *name = "options.txt";
    if (access(name, R_OK) == 0)
        return name;
    const char *ed = exe_dir();
    if (ed[0] != '\0') {
        if (snprintf(buf, buflen, "%s/../%s", ed, name) < (int)buflen
            && (for_write ? 1 : access(buf, R_OK) == 0))
            return buf;
        if (snprintf(buf, buflen, "%s/%s", ed, name) < (int)buflen
            && (for_write ? 1 : access(buf, R_OK) == 0))
            return buf;
    }
    return name;   /* last resort: the working directory */
}

int vke_config_read_int(const char *key, int def)
{
    char buf[CFG_MAX_FILE];
    char path[600];
    const char *p = config_resolve(path, sizeof(path), 0);
    FILE *f = fopen(p, "rb");
    if (!f)
        return def;
    size_t n = fread(buf, 1, sizeof(buf) - 1, f);
    fclose(f);
    buf[n] = '\0';
    size_t klen = strlen(key);
    char *line = buf;
    while (line) {
        while (*line == ' ' || *line == '\t')
            line++;
        if ((size_t)(strncmp(line, key, klen)) == 0 && line[klen] == '=') {
            return atoi(line + klen + 1);
        }
        char *nl = strchr(line, '\n');
        line = nl ? nl + 1 : NULL;
    }
    return def;
}

void vke_config_write_int(const char *key, int value)
{
    /* rewrite the file keeping every other line intact */
    char buf[CFG_MAX_FILE];
    char path[600];
    const char *p = config_resolve(path, sizeof(path), 1);
    buf[0] = '\0';
    FILE *f = fopen(p, "rb");
    if (f) {
        size_t n = fread(buf, 1, sizeof(buf) - 1, f);
        fclose(f);
        buf[n] = '\0';
    }
    char out[CFG_MAX_FILE];
    size_t off = 0, klen = strlen(key);
    int found = 0;
    char *line = buf;
    while (line && *line) {
        char *nl = strchr(line, '\n');
        size_t llen = nl ? (size_t)(nl - line) : strlen(line);
        char save = line[llen];
        line[llen] = '\0';
        const char *s = line;
        while (*s == ' ' || *s == '\t')
            s++;
        int is_key = (strncmp(s, key, klen) == 0 && s[klen] == '=');
        int is_comment = (*s == '#');
        line[llen] = save;
        if (!is_key) {
            /* keep unrelated keys + comments; drop empty lines */
            if (!is_comment && llen == 0) {
                line = nl ? nl + 1 : NULL;
                continue;
            }
            if (off + llen + 2 < sizeof(out)) {
                memcpy(out + off, line, llen);
                off += llen;
                out[off++] = '\n';
            }
        } else {
            found = 1;
            if (off + klen + 32 < sizeof(out)) {
                memcpy(out + off, key, klen);
                off += klen;
                off += (size_t)snprintf(out + off, 32, "=%d\n", value);
            }
        }
        line = nl ? nl + 1 : NULL;
    }
    if (!found && off + klen + 32 < sizeof(out)) {
        memcpy(out + off, key, klen);
        off += klen;
        off += (size_t)snprintf(out + off, 32, "=%d\n", value);
    }
    out[off] = '\0';
    f = fopen(p, "wb");
    if (!f) {
        fprintf(stderr, "[vke] cannot write %s\n", p);
        return;
    }
    fwrite(out, 1, off, f);
    fclose(f);
}

/* ---- globals UBO staging -------------------------------------------
 * The globals UBO (m_proj/m_view/u_time) is HOST_VISIBLE|HOST_COHERENT
 * and is read by every draw of every pipeline. The game loop calls
 * pipelines.update() -> vke_globals_write() BEFORE vke_begin_frame(),
 * so a direct write could land while the PREVIOUS frame was still
 * executing: draws before the write rendered with the old view, draws
 * after it with the new view, and the presented frame was torn in two
 * -- in game this showed up as "parts of the world flicker in and out
 * of existence" while looking around. vke_globals_write() therefore
 * only STAGES the bytes; vke_begin_frame() flushes them into the
 * mapped UBO right after the fence wait, when the GPU is provably
 * idle and this frame's draws have not been submitted yet. */
static float g_globals_stage[GLOBALS_UBO_BYTES / 4];
static size_t g_globals_stage_bytes = 0;

/* 1 between vkQueueSubmit(frame) and the fence wait in the next
 * vke_begin_frame(): live GPU memory (UBO, mesh vertex buffers) must
 * not be written while a frame is in flight. */
static int g_gpu_busy = 0;

static void globals_flush_pending(void)
{
    if (g_globals_stage_bytes == 0) return;
    memcpy(ubo_map, g_globals_stage, g_globals_stage_bytes);
    g_globals_stage_bytes = 0;
}

int vke_begin_frame(void)
{
    /* a destroyed swapchain (failed recreation, e.g. while minimized):
     * retry the recreation instead of touching a NULL handle */
    if (swap == VK_NULL_HANDLE) {
        if (recreate_swapchain() != 0)
            return 0;
    }
    /* WINDOW-MODE RESIZE (maximize / fullscreen / restore): most
     * compositors report OUT_OF_DATE on the next acquire, but some only
     * flag it at present time (one stale-sized frame). Poll the window's
     * actual drawable size against the created swapchain extent and
     * recreate eagerly -- the mode switch then applies on THIS frame. */
    {
        int dw = 0, dh = 0;
        vke_sdl_drawable_size(&dw, &dh);
        if (getenv("VKE_DEBUG_RESIZE") && dw > 0)
            fprintf(stderr, "[vke] drawable %dx%d vs swapchain %ux%u\n",
                    dw, dh, swap_extent.width, swap_extent.height);
        if (dw > 0 && dh > 0
            && ((uint32_t)dw != swap_extent.width
                || (uint32_t)dh != swap_extent.height)) {
            (void)recreate_swapchain();
            if (swap == VK_NULL_HANDLE)
                return 0;
        }
    }
    if (vkWaitForFences(dev, 1, &frame_fence, VK_TRUE, UINT64_MAX) != VK_SUCCESS)
        return 0;
    g_gpu_busy = 0;              /* previous frame has fully retired */
    globals_flush_pending();     /* publish the new view: GPU idle here */

    VkResult r = vkAcquireNextImageKHR(dev, swap, UINT64_MAX, sem_acq,
                                       VK_NULL_HANDLE, &cur_swap_image);
    if (r == VK_ERROR_OUT_OF_DATE_KHR) {
        /* FREEZE FIX: do NOT reset the fence before we know this frame
         * will be recorded and submitted. The old code reset it first,
         * then returned 0 here without any submit -- the fence stayed
         * unsignaled forever and every later vkWaitForFences (this
         * function, mesh free/replace) blocked for eternity: the game
         * froze after any swapchain out-of-date event (window resize,
         * minimize, alt-tab, driver hiccup). */
        (void)recreate_swapchain();
        return 0;
    }
    if (r != VK_SUCCESS && r != VK_SUBOPTIMAL_KHR)
        fatal("vkAcquireNextImageKHR");
    /* this frame WILL be submitted by vke_end_frame (main.mojo always
     * calls it after a successful begin) -- arm the fence now */
    vkResetFences(dev, 1, &frame_fence);
    if (vkResetCommandBuffer(cmd, 0) != VK_SUCCESS)
        fatal("vkResetCommandBuffer");
    VkCommandBufferBeginInfo bi = {0};
    bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
    if (vkBeginCommandBuffer(cmd, &bi) != VK_SUCCESS)
        fatal("vkBeginCommandBuffer");
    g_frame_open = 1;
    g_cb_open = 1;
    g_pipe_bound = 0;   /* fresh command buffer: nothing bound yet */
    g_frame_draws = 0;
    return 1;
}

void vke_begin_renderpass(float cr, float cg, float cb, float ca)
{
    if (!g_frame_open)
        return;

    VkClearValue clears[2];
    memset(clears, 0, sizeof(clears));
    clears[0].color.float32[0] = cr;
    clears[0].color.float32[1] = cg;
    clears[0].color.float32[2] = cb;
    clears[0].color.float32[3] = ca;
    clears[1].depthStencil.depth = 1.0f;

    VkRenderPassBeginInfo rb = {0};
    rb.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO;
    rb.renderPass = rp;
    rb.framebuffer = swap_fbs[cur_swap_image];
    rb.renderArea.extent = swap_extent;
    rb.clearValueCount = 2;
    rb.pClearValues = clears;
    vkCmdBeginRenderPass(cmd, &rb, VK_SUBPASS_CONTENTS_INLINE);

    VkViewport vp = {0};
    vp.width = (float)swap_extent.width;
    vp.height = (float)swap_extent.height;
    vp.maxDepth = 1.0f;
    vkCmdSetViewport(cmd, 0, 1, &vp);
    VkRect2D sc = {0};
    sc.extent = swap_extent;
    vkCmdSetScissor(cmd, 0, 1, &sc);

    vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipe_layout,
                            0, 1, &ds_set, 0, NULL);
    g_pass_open = 1;
}

void vke_end_frame(void)
{
    if (!g_frame_open)
        return;
    if (g_pass_open) {
        vkCmdEndRenderPass(cmd);
        g_pass_open = 0;
    }

    /* screenshot request for this frame? (after the render pass, image is
     * in PRESENT_SRC layout; the copy restores it) */
    if (!g_snap_parsed) snap_parse_env();
    if (g_snap_count > 0 && g_snap_pending == 0) {
        int frame_no = (int)(g_total_frames + 1); /* 1-based, monotonic */
        for (int i = 0; i < g_snap_count; i++) {
            if (g_snap_frames[i] == frame_no) {
                snap_record_copy(frame_no);
                break;
            }
        }
    }

    if (g_cb_open) {
        if (vkEndCommandBuffer(cmd) != VK_SUCCESS)
            fatal("vkEndCommandBuffer");
        g_cb_open = 0;
    }

    VkPipelineStageFlags wait_stage =
        VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
    VkSubmitInfo si = {0};
    si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    si.waitSemaphoreCount = 1;
    si.pWaitSemaphores = &sem_acq;
    si.pWaitDstStageMask = &wait_stage;
    si.commandBufferCount = 1;
    si.pCommandBuffers = &cmd;
    si.signalSemaphoreCount = 1;
    si.pSignalSemaphores = &sem_rnd;
    if (vkQueueSubmit(queue_graphics, 1, &si, frame_fence) != VK_SUCCESS)
        fatal("vkQueueSubmit");
    g_gpu_busy = 1;   /* frame in flight: defer live-memory writes */

    /* snapshot: the copy was recorded in this submit; dump after it retires */
    if (g_snap_pending != 0) {
        vkWaitForFences(dev, 1, &frame_fence, VK_TRUE, UINT64_MAX);
        snap_write_file(g_snap_pending);
    }

    VkPresentInfoKHR pi = {0};
    pi.sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR;
    pi.waitSemaphoreCount = 1;
    pi.pWaitSemaphores = &sem_rnd;
    pi.swapchainCount = 1;
    pi.pSwapchains = &swap;
    pi.pImageIndices = &cur_swap_image;
    VkResult r = vkQueuePresentKHR(queue_present, &pi);
    if (r == VK_ERROR_OUT_OF_DATE_KHR || r == VK_SUBOPTIMAL_KHR)
        (void)recreate_swapchain();   /* retry next frame (no fatal) */
    else if (r != VK_SUCCESS)
        fatal("vkQueuePresentKHR");

    g_frame_open = 0;
    g_total_frames++;
    if (getenv("VKE_DEBUG_DRAW"))
        fprintf(stderr, "[vke] frame %llu: %d draws\n",
                (unsigned long long)g_total_frames, g_frame_draws);

    /* window title with fps (replaces pg.display.set_caption) */
    g_frames++;
    double now = vke_sdl_perf_secs();
    if (g_fps_t0 == 0.0) {
        g_fps_t0 = now;
    } else {
        g_fps_accum = now - g_fps_t0;
        if (g_fps_accum >= 0.5) {
            char title[96];
            int fps = (int)((double)g_frames / g_fps_accum + 0.5);
            snprintf(title, sizeof(title),
                     "Minecraft (Mojo + Vulkan) -- %d fps", fps);
            vke_sdl_set_title(title);
            /* VKE_FPS_LOG=1: also log fps + avg frame time to stderr
             * (headless/automated performance runs -- the window title
             * is not observable there) */
            if (getenv("VKE_FPS_LOG"))
                fprintf(stderr, "[vke] fps=%d avg_frame_ms=%.2f\n",
                        fps, 1000.0 * g_fps_accum / (double)g_frames);
            g_frames = 0;
            g_fps_t0 = now;
        }
    }
}

/* ------------------------------------------------------------------ */
/* uniforms (globals UBO + push constants)                            */
/* ------------------------------------------------------------------ */

void vke_globals_write(const float *data, size_t bytes)
{
    /* stage only; the mapped UBO is touched in vke_begin_frame() once
     * the previous frame has retired (see the staging note above) */
    if (bytes > GLOBALS_UBO_BYTES) bytes = GLOBALS_UBO_BYTES;
    if (bytes == 0) return;
    memcpy(g_globals_stage, data, bytes);
    g_globals_stage_bytes = bytes;
}

void vke_push_model(const float *m16)
{
    if (!g_pass_open) return;
    vkCmdPushConstants(cmd, pipe_layout,
                       VK_SHADER_STAGE_VERTEX_BIT |
                       VK_SHADER_STAGE_FRAGMENT_BIT,
                       0, 64, m16);
}

void vke_push_misc(float x, float y, float z, float w)
{
    if (!g_pass_open) return;
    float v[4] = {x, y, z, w};
    vkCmdPushConstants(cmd, pipe_layout,
                       VK_SHADER_STAGE_VERTEX_BIT |
                       VK_SHADER_STAGE_FRAGMENT_BIT,
                       64, 16, v);
}

/* ------------------------------------------------------------------ */
/* pipelines                                                          */
/* ------------------------------------------------------------------ */

static uint32_t *read_file(const char *path, size_t *out_size)
{
    char resolved[600];
    const char *p = resolve_path(path, resolved, sizeof(resolved));
    FILE *f = fopen(p, "rb");
    if (!f) {
        fatal_resource("cannot open shader file", path);
        return NULL;
    }
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (sz <= 0) { fclose(f); fatal_resource("empty shader file", path); return NULL; }
    uint32_t *data = malloc((size_t)sz);
    if (!data) { fclose(f); fatal_resource("out of memory", path); return NULL; }
    if (fread(data, 1, (size_t)sz, f) != (size_t)sz) {
        free(data); fclose(f);
        fatal_resource("cannot read shader file", path);
        return NULL;
    }
    fclose(f);
    *out_size = (size_t)sz;
    return data;
}

static VkShaderModule create_shader_from_file(const char *path)
{
    size_t sz;
    uint32_t *code = read_file(path, &sz);
    if (!code) return VK_NULL_HANDLE;
    VkShaderModuleCreateInfo ci = {0};
    ci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
    ci.codeSize = sz;
    ci.pCode = code;
    VkShaderModule module;
    VkResult r = vkCreateShaderModule(dev, &ci, NULL, &module);
    free(code);
    if (r != VK_SUCCESS) {
        fprintf(stderr, "[vke] shader module failed: %s\n", path);
        return VK_NULL_HANDLE;
    }
    return module;
}

static void fill_vertex_input(int vfmt, VkPipelineVertexInputStateCreateInfo *vi,
                              VkVertexInputBindingDescription *bind,
                              VkVertexInputAttributeDescription *attrs,
                              uint32_t *attr_count)
{
    bind->binding = 0;
    bind->inputRate = VK_VERTEX_INPUT_RATE_VERTEX;
    attrs[0].binding = 0;
    attrs[0].location = 0;
    if (vfmt == VKE_VFMT_U32_1) {            /* "1u4" */
        bind->stride = 4;
        attrs[0].format = VK_FORMAT_R32_UINT;
        attrs[0].offset = 0;
        *attr_count = 1;
    } else if (vfmt == VKE_VFMT_U32_3) {     /* "3u2" widened to u32 */
        bind->stride = 12;
        attrs[0].format = VK_FORMAT_R32G32B32_UINT;
        attrs[0].offset = 0;
        *attr_count = 1;
    } else if (vfmt == VKE_VFMT_UI) {
        /* settings menu: pos2 + uv2 + rgba4 (32 bytes) */
        bind->stride = 32;
        attrs[0].format = VK_FORMAT_R32G32_SFLOAT;
        attrs[0].offset = 0;
        attrs[1].binding = 0;
        attrs[1].location = 1;
        attrs[1].format = VK_FORMAT_R32G32_SFLOAT;
        attrs[1].offset = 8;
        attrs[2].binding = 0;
        attrs[2].location = 2;
        attrs[2].format = VK_FORMAT_R32G32B32A32_SFLOAT;
        attrs[2].offset = 16;
        *attr_count = 3;
    } else {                                  /* "2f 3f" (half-f -> f32) */
        bind->stride = 20;
        attrs[0].location = 0;
        attrs[0].format = VK_FORMAT_R32G32_SFLOAT;
        attrs[0].offset = 0;
        attrs[1].binding = 0;
        attrs[1].location = 1;
        attrs[1].format = VK_FORMAT_R32G32B32_SFLOAT;
        attrs[1].offset = 8;
        *attr_count = 2;
    }
    vi->sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO;
    vi->vertexBindingDescriptionCount = 1;
    vi->pVertexBindingDescriptions = bind;
    vi->vertexAttributeDescriptionCount = *attr_count;
    vi->pVertexAttributeDescriptions = attrs;
}

int64_t vke_pipeline_create(const char *name, int vfmt, uint32_t flags)
{
    char path[256];
    snprintf(path, sizeof(path), "shaders/spv/%s.vert.spv", name);
    VkShaderModule vert = create_shader_from_file(path);
    snprintf(path, sizeof(path), "shaders/spv/%s.frag.spv", name);
    VkShaderModule frag = create_shader_from_file(path);
    if (!vert || !frag) return 0;

    VkPipelineShaderStageCreateInfo stages[2];
    memset(stages, 0, sizeof(stages));
    stages[0].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT;
    stages[0].module = vert;
    stages[0].pName = "main";
    stages[1].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT;
    stages[1].module = frag;
    stages[1].pName = "main";

    VkVertexInputBindingDescription bind;
    VkVertexInputAttributeDescription attrs[3];   /* UI format uses 3 */
    uint32_t attr_count = 0;
    VkPipelineVertexInputStateCreateInfo vi;
    memset(&vi, 0, sizeof(vi));
    fill_vertex_input(vfmt, &vi, &bind, attrs, &attr_count);

    VkPipelineInputAssemblyStateCreateInfo ia = {0};
    ia.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
    /* VKE_PIPE_LINES -> LINE_LIST (the block selection outline is a thin
     * 1-px wireframe cube, Minecraft-style: geometry lines instead of
     * textured triangle borders, so the outline keeps a constant screen
     * width and no edge can be lost to texture undersampling) */
    ia.topology = (flags & VKE_PIPE_LINES)
                       ? VK_PRIMITIVE_TOPOLOGY_LINE_LIST
                       : VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;

    VkPipelineViewportStateCreateInfo vs = {0};
    vs.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
    vs.viewportCount = 1; /* dynamic viewport/scissor */
    vs.scissorCount = 1;

    VkPipelineRasterizationStateCreateInfo rs = {0};
    rs.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
    rs.polygonMode = VK_POLYGON_MODE_FILL;
    /* WINDING ANALYSIS (verified numerically, see tools/winding_check.py and
     * tools/face_appearance_sim.py): the projection matrix is built
     * Vulkan-native (m[5] = -f, Y down in NDC) AND the Vulkan framebuffer
     * itself is y-down (viewport with positive height).  These two flips
     * CANCEL for triangle orientation: a quad emitted CCW-from-outside
     * (the original OpenGL mesh layout) still appears CCW on the Vulkan
     * screen.  Declaring CLOCKWISE as "front" therefore culled the OUTSIDE
     * faces and rendered the INSIDE faces of every block (textures seen
     * from behind = mirrored, "the images display inwards"; the marker
     * cube rendered inside-out and its outline broke into triangles).  The
     * fix: keep the default OpenGL facing, frontFace = COUNTER_CLOCKWISE. */
    rs.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE;
    rs.cullMode = (flags & VKE_PIPE_CULL) ? VK_CULL_MODE_BACK_BIT
                                          : VK_CULL_MODE_NONE;
    /* BLOCK OUTLINE THICKNESS: the selection outline (VKE_PIPE_LINES)
     * draws 2 px wide when the device supports wideLines -- a thin
     * 1-px hairline read as too faint at some block edges. Every other
     * pipeline keeps the default 1 px (Vulkan requires 1.0 without the
     * wideLines feature). */
    rs.lineWidth = ((flags & VKE_PIPE_LINES) && g_has_wide_lines)
                       ? 2.0f : 1.0f;

    VkPipelineMultisampleStateCreateInfo ms = {0};
    ms.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
    ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;

    VkPipelineDepthStencilStateCreateInfo ds = {0};
    ds.sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO;
    /* the settings-menu UI draws after everything else with no depth
     * attachment interaction (VKE_PIPE_NO_DEPTH) */
    ds.depthTestEnable = (flags & VKE_PIPE_NO_DEPTH) ? VK_FALSE : VK_TRUE;
    ds.depthWriteEnable = ds.depthTestEnable;
    ds.depthCompareOp = VK_COMPARE_OP_LESS;

    VkPipelineColorBlendAttachmentState cba = {0};
    cba.colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT |
                         VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT;
    if (flags & VKE_PIPE_BLEND) {
        cba.blendEnable = VK_TRUE;
        cba.srcColorBlendFactor = VK_BLEND_FACTOR_SRC_ALPHA;
        cba.dstColorBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
        cba.colorBlendOp = VK_BLEND_OP_ADD;
        cba.srcAlphaBlendFactor = VK_BLEND_FACTOR_SRC_ALPHA;
        cba.dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
        cba.alphaBlendOp = VK_BLEND_OP_ADD;
    } else {
        cba.blendEnable = VK_FALSE;
    }

    VkPipelineColorBlendStateCreateInfo cb = {0};
    cb.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
    cb.attachmentCount = 1;
    cb.pAttachments = &cba;

    VkDynamicState dyn[2] = {VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR};
    VkPipelineDynamicStateCreateInfo dsci = {0};
    dsci.sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO;
    dsci.dynamicStateCount = 2;
    dsci.pDynamicStates = dyn;

    VkGraphicsPipelineCreateInfo pci = {0};
    pci.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
    pci.stageCount = 2;
    pci.pStages = stages;
    pci.pVertexInputState = &vi;
    pci.pInputAssemblyState = &ia;
    pci.pViewportState = &vs;
    pci.pRasterizationState = &rs;
    pci.pMultisampleState = &ms;
    pci.pDepthStencilState = &ds;
    pci.pColorBlendState = &cb;
    pci.pDynamicState = &dsci;
    pci.layout = pipe_layout;
    pci.renderPass = rp;
    pci.subpass = 0;

    VkPipeline pipe;
    VkResult r = vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &pci, NULL, &pipe);
    vkDestroyShaderModule(dev, vert, NULL);
    vkDestroyShaderModule(dev, frag, NULL);
    if (r != VK_SUCCESS) {
        fprintf(stderr, "[vke] pipeline '%s' creation failed (%d)\n", name, r);
        return 0;
    }

    for (int i = 0; i < MAX_PIPES; i++) {
        if (!g_pipes[i].used) {
            g_pipes[i].used = 1;
            g_pipes[i].pipe = pipe;
            return i + 1;
        }
    }
    vkDestroyPipeline(dev, pipe, NULL);
    return 0;
}

void vke_pipeline_bind(int64_t handle)
{
    if (!g_pass_open || handle <= 0 || handle > MAX_PIPES)
        return;
    vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS,
                      g_pipes[handle - 1].pipe);
    g_pipe_bound = 1;
    if (getenv("VKE_DEBUG_DRAW"))
        fprintf(stderr, "[vke] bind pipe %lld\n", (long long)handle);
}

/* ---- mesh vertex-memory arena --------------------------------------
 * One vkAllocateMemory per mesh runs into the device limit
 * maxMemoryAllocationCount (commonly 4096) as soon as the world holds
 * thousands of chunk meshes. All mesh vertex buffers are therefore
 * sub-allocated out of a handful of large HOST_VISIBLE|HOST_COHERENT
 * blocks, with a first-fit free list (rounded to 256-byte classes) so
 * voxel-edit rebuilds reuse freed regions instead of leaking space.
 * ------------------------------------------------------------------ */
#define ARENA_BLOCK_BYTES ((size_t)64 * 1024 * 1024)   /* 64 MiB */
#define ARENA_MAX_BLOCKS  128                           /* 8 GiB cap */

typedef struct {
    VkDeviceMemory mem;
    uint8_t *mapped;
    size_t size;
    size_t bump;          /* next never-allocated offset */
} ArenaBlock;

typedef struct ArenaNode {   /* per-class LIFO free-list node */
    struct ArenaNode *next;
    int block;
    size_t off;
} ArenaNode;

/* SIZE-CLASS ARENA (FREEZE FIX). The previous allocator kept ONE global
 * first-fit free list: every allocation scanned it front-to-back, and
 * streaming churn (walking) grew the fragmented list without bound, so
 * per-frame mesh updates got slower the longer the session ran. Here
 * every region belongs to a size class, and regions of one class are
 * interchangeable: alloc = O(1) LIFO pop (or bump from a 64 MiB block),
 * free = O(1) push. No scans, no coalescing needed, and the per-class
 * waste is bounded by the class step (< 50%). Requests larger than the
 * top class, or with an exotic buffer alignment, take the dedicated
 * allocation path instead (the cloud layer is the only such mesh). */
static const size_t g_class_size[] = {
    256, 384, 512, 768, 1024, 1536, 2048, 3072, 4096,
    6144, 8192, 12288, 16384, 24576, 32768, 49152, 65536,
    98304, 131072, 196608, 262144, 393216, 524288, 786432,
    1048576, 1572864, 2097152, 3145728, 4194304,
};
#define ARENA_NCLASS ((int)(sizeof(g_class_size) / sizeof(g_class_size[0])))

static ArenaBlock g_arena[ARENA_MAX_BLOCKS];
static int g_arena_count = 0;
static uint32_t g_arena_type = 0xFFFFFFFFu;  /* memory type of block 0 */
static ArenaNode *g_class_free[ARENA_NCLASS];

/* ---- VKE_ARENA_STATS=1 diagnostics (freeze hunt) ---------------- */
static long g_arena_allocs = 0, g_arena_frees = 0;
static long g_arena_nodes_peak = 0;
static void arena_stats_note(void)
{
    static double t0 = 0.0;
    if (!getenv("VKE_ARENA_STATS")) return;
    if (t0 == 0.0) { t0 = vke_sdl_perf_secs(); return; }
    double now = vke_sdl_perf_secs();
    if (now - t0 < 2.0) return;
    t0 = now;
    long nodes = 0;
    for (int c = 0; c < ARENA_NCLASS; c++)
        for (ArenaNode *n = g_class_free[c]; n; n = n->next) nodes++;
    if (nodes > g_arena_nodes_peak) g_arena_nodes_peak = nodes;
    fprintf(stderr,
            "[arena] free_nodes=%ld peak=%ld allocs=%ld frees=%ld "
            "blocks=%d\n",
            nodes, g_arena_nodes_peak, g_arena_allocs, g_arena_frees,
            g_arena_count);
}

static ArenaBlock *arena_new_block(size_t bytes, uint32_t type_bits)
{
    if (g_arena_count >= ARENA_MAX_BLOCKS) return NULL;
    ArenaBlock *b = &g_arena[g_arena_count];
    uint32_t type = find_memory_type(type_bits,
                                     VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                                     VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
    if (type == 0xFFFFFFFFu) return NULL;
    VkMemoryAllocateInfo ai = {0};
    ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    ai.allocationSize = (VkDeviceSize)bytes;
    ai.memoryTypeIndex = type;
    if (vkAllocateMemory(dev, &ai, NULL, &b->mem) != VK_SUCCESS)
        return NULL;
    if (vkMapMemory(dev, b->mem, 0, bytes, 0, (void **)&b->mapped) != VK_SUCCESS) {
        vkFreeMemory(dev, b->mem, NULL);
        b->mem = VK_NULL_HANDLE;
        return NULL;
    }
    b->size = bytes;
    b->bump = 0;
    if (g_arena_type == 0xFFFFFFFFu) g_arena_type = type;
    g_arena_count++;
    return b;
}

static int arena_class_for(size_t bytes)
{
    /* smallest class whose fixed size covers the request; -1 = too big */
    for (int i = 0; i < ARENA_NCLASS; i++)
        if (g_class_size[i] >= bytes) return i;
    return -1;
}

/* O(1): pop a free region of the request's class, else bump a fresh
 * class-sized region from an existing block (or a new 64 MiB block). */
static int arena_alloc(size_t bytes, size_t align, int *out_block,
                       size_t *out_off)
{
    g_arena_allocs++;
    if (align > 256) return -1;      /* exotic alignment: dedicated path */
    int c = arena_class_for(bytes);
    if (c < 0) return -1;            /* larger than the top class */
    size_t sz = g_class_size[c];

    ArenaNode *n = g_class_free[c];
    if (n) {
        g_class_free[c] = n->next;
        *out_block = n->block;
        *out_off = n->off;
        free(n);
        return 0;
    }
    for (int i = 0; i < g_arena_count; i++) {
        ArenaBlock *b = &g_arena[i];
        if (b->bump + sz <= b->size) {
            *out_block = i;
            *out_off = b->bump;      /* class sizes keep the bump 256-aligned */
            b->bump += sz;
            return 0;
        }
    }
    if (!arena_new_block(ARENA_BLOCK_BYTES, 0xFFu)) return -1;
    ArenaBlock *b = &g_arena[g_arena_count - 1];
    *out_block = g_arena_count - 1;
    *out_off = 0;
    b->bump += sz;
    return 0;
}

static void arena_free_region(int block, size_t off, int cls)
{
    if (block < 0 || cls < 0 || cls >= ARENA_NCLASS) return;
    g_arena_frees++;
    ArenaNode *n = (ArenaNode *)malloc(sizeof(ArenaNode));
    if (!n) return;                  /* leak the region rather than crash */
    n->block = block;
    n->off = off;
    n->next = g_class_free[cls];
    g_class_free[cls] = n;
    arena_stats_note();
}

static void arena_destroy(void)
{
    for (int c = 0; c < ARENA_NCLASS; c++) {
        while (g_class_free[c]) {
            ArenaNode *n = g_class_free[c];
            g_class_free[c] = n->next;
            free(n);
        }
    }
    for (int i = 0; i < g_arena_count; i++) {
        if (g_arena[i].mem != VK_NULL_HANDLE) {
            vkUnmapMemory(dev, g_arena[i].mem);
            vkFreeMemory(dev, g_arena[i].mem, NULL);
            g_arena[i].mem = VK_NULL_HANDLE;
        }
    }
    g_arena_count = 0;
    g_arena_type = 0xFFFFFFFFu;
}

/* ------------------------------------------------------------------ */
/* meshes (host-visible vertex buffers)                               */
/* ------------------------------------------------------------------ */

static int mesh_alloc_buffer(MeshSlot *m, size_t bytes)
{
    if (bytes < 4) bytes = 4;
    VkBufferCreateInfo ci = {0};
    ci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
    ci.size = (VkDeviceSize)bytes;
    ci.usage = VK_BUFFER_USAGE_VERTEX_BUFFER_BIT;
    ci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    if (vkCreateBuffer(dev, &ci, NULL, &m->buf) != VK_SUCCESS)
        return -1;

    VkMemoryRequirements req;
    vkGetBufferMemoryRequirements(dev, m->buf, &req);
    size_t align = (size_t)req.alignment;
    size_t rbytes = (size_t)req.size;
    if (rbytes < bytes) rbytes = bytes;
    m->aclass = -1;

    /* primary path: sub-allocate a size-class region from the arena
     * (few vkAllocateMemory calls total, regardless of mesh count) */
    int cls = arena_class_for(rbytes);
    if (g_arena_count == 0 ||
        (cls >= 0 && (g_arena_type != 0xFFFFFFFFu) &&
         ((req.memoryTypeBits >> g_arena_type) & 1u))) {
        int blk; size_t off;
        if (arena_alloc(rbytes, align, &blk, &off) == 0) {
            if (vkBindBufferMemory(dev, m->buf, g_arena[blk].mem,
                                   (VkDeviceSize)off) == VK_SUCCESS) {
                m->arena_block = blk;
                m->arena_off = off;
                m->aclass = cls;
                m->acap = g_class_size[cls];   /* full class capacity */
                m->mapped = g_arena[blk].mapped + off;
                m->mem = VK_NULL_HANDLE;
                m->cap = bytes;
                return 0;
            }
            arena_free_region(blk, off, cls);
        }
    }

    /* fallback: one dedicated allocation (the original behavior) */
    VkMemoryAllocateInfo ai = {0};
    ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    ai.allocationSize = req.size;
    ai.memoryTypeIndex = find_memory_type(req.memoryTypeBits,
        VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
        VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
    if (ai.memoryTypeIndex == 0xFFFFFFFFu) return -1;
    if (vkAllocateMemory(dev, &ai, NULL, &m->mem) != VK_SUCCESS) return -1;
    vkBindBufferMemory(dev, m->buf, m->mem, 0);
    if (vkMapMemory(dev, m->mem, 0, req.size, 0, &m->mapped) != VK_SUCCESS)
        return -1;
    m->arena_block = -1;
    m->aclass = -1;
    m->acap = (size_t)req.size;
    m->cap = bytes;
    return 0;
}

static void mesh_release_memory(MeshSlot *m)
{
    if (m->arena_block >= 0) {
        arena_free_region(m->arena_block, m->arena_off, m->aclass);
        m->arena_block = -1;
        m->arena_off = 0;
        m->acap = 0;
        m->aclass = -1;
    } else if (m->mem != VK_NULL_HANDLE) {
        vkUnmapMemory(dev, m->mem);
        vkFreeMemory(dev, m->mem, NULL);
        m->mem = VK_NULL_HANDLE;
    }
    m->mapped = NULL;
}

int64_t vke_mesh_create(const void *data, size_t bytes, uint32_t vertex_count)
{
    (void)vertex_count; /* count is tracked on the Mojo side */
    for (int k = 0; k < MAX_MESHES; k++) {
        int i = (g_mesh_next + k) % MAX_MESHES;
        if (!g_meshes[i].used) {
            MeshSlot *m = &g_meshes[i];
            m->used = 1;
            m->buf = VK_NULL_HANDLE;
            m->mem = VK_NULL_HANDLE;
            m->arena_block = -1;
            m->arena_off = 0;
            m->acap = 0;
            m->aclass = -1;
            if (mesh_alloc_buffer(m, bytes) != 0) {
                m->used = 0;
                return 0;
            }
            g_mesh_next = (i + 1) % MAX_MESHES;
            if (data && bytes)
                memcpy(m->mapped, data, bytes);
            return i + 1;
        }
    }
    static int warned_full = 0;
    if (!warned_full) {
        warned_full = 1;
        fprintf(stderr, "[vke] mesh table full (%d slots); new meshes "
                        "are dropped until slots free up\n", MAX_MESHES);
    }
    return 0;
}

/* FENCE DISCIPLINE (FREEZE FIX). The frame fence is only ever waited on
 * while a submitted frame is provably in flight (g_gpu_busy == 1). It
 * must NEVER be waited on while it is merely RESET -- i.e. between
 * vkResetFences and the matching vkQueueSubmit: no other thread will
 * signal it, so the wait would block forever. That exact bug froze the
 * game whenever (a) vke_begin_frame returned early after resetting the
 * fence (swapchain out-of-date), or (b) a mesh GROW path ran while a
 * frame was being recorded (the HUD dig-progress bar appearing while
 * LMB is held -- i.e. trying to break a block!). */
static void wait_frame_if_in_flight(void)
{
    if (g_gpu_busy) {
        vkWaitForFences(dev, 1, &frame_fence, VK_TRUE, UINT64_MAX);
        g_gpu_busy = 0;
    }
}

void vke_mesh_replace(int64_t handle, const void *data, size_t bytes,
                      uint32_t vertex_count)
{
    (void)vertex_count;
    if (handle <= 0 || handle > MAX_MESHES) return;
    MeshSlot *m = &g_meshes[handle - 1];
    if (!m->used) return;
    if (bytes == 0) return;
    /* live vertex memory: if the previous frame is still executing it
     * would read a half-updated mesh (torn chunk for one frame). Wait
     * for it first -- a no-op once the GPU is idle, and skipped when
     * nothing is in flight (see wait_frame_if_in_flight). */
    wait_frame_if_in_flight();
    if (bytes <= m->acap) {
        /* fits the current region (also covers same-size rebuilds:
         * voxel edits change the mesh by a few faces at most) */
        memcpy(m->mapped, data, bytes);
        return;
    }
    /* grow: swap in a fresh buffer/region (nothing is executing: the
     * in-flight frame was waited for above) */
    VkBuffer old_buf = m->buf;
    int old_blk = m->arena_block;
    size_t old_off = m->arena_off;
    int old_cls = m->aclass;
    VkDeviceMemory old_mem = m->mem;
    int old_was_arena = (m->arena_block >= 0);
    m->buf = VK_NULL_HANDLE;
    m->mem = VK_NULL_HANDLE;
    m->arena_block = -1;
    m->aclass = -1;
    if (mesh_alloc_buffer(m, bytes) != 0)
        fatal("mesh realloc");
    if (old_buf != VK_NULL_HANDLE)
        vkDestroyBuffer(dev, old_buf, NULL);
    if (old_was_arena)
        arena_free_region(old_blk, old_off, old_cls);
    else if (old_mem != VK_NULL_HANDLE) {
        vkUnmapMemory(dev, old_mem);
        vkFreeMemory(dev, old_mem, NULL);
    }
    memcpy(m->mapped, data, bytes);
}

void vke_mesh_draw(int64_t handle, uint32_t vertex_count)
{
    /* skip draws with no pipeline bound (defensive: drivers differ in
     * whether an unbound vkCmdDraw is ignored or undefined behavior) */
    if (!g_pass_open || !g_pipe_bound || handle <= 0 || handle > MAX_MESHES) {
        if (getenv("VKE_DEBUG_DRAW"))
            fprintf(stderr, "[vke] draw skipped: pass=%d bound=%d handle=%lld\n",
                    g_pass_open, g_pipe_bound, (long long)handle);
        return;
    }
    if (vertex_count == 0) {
        if (getenv("VKE_DEBUG_DRAW"))
            fprintf(stderr, "[vke] draw skipped: 0 verts\n");
        return;
    }
    MeshSlot *m = &g_meshes[handle - 1];
    if (!m->used) {
        if (getenv("VKE_DEBUG_DRAW"))
            fprintf(stderr, "[vke] draw skipped: unused slot %lld\n",
                    (long long)handle);
        return;
    }
    VkDeviceSize offset = 0;
    vkCmdBindVertexBuffers(cmd, 0, 1, &m->buf, &offset);
    vkCmdDraw(cmd, vertex_count, 1, 0, 0);
    g_frame_draws++;
    if (getenv("VKE_DEBUG_DRAW"))
        fprintf(stderr, "[vke] draw %lld x%u\n", (long long)handle,
                vertex_count);
}

void vke_mesh_free(int64_t handle)
{
    if (handle <= 0 || handle > MAX_MESHES) return;
    MeshSlot *m = &g_meshes[handle - 1];
    if (!m->used) return;
    /* only wait when a frame is actually in flight: waiting on a merely
     * reset fence (a skipped frame) used to deadlock here (FREEZE FIX) */
    wait_frame_if_in_flight();
    if (m->buf != VK_NULL_HANDLE)
        vkDestroyBuffer(dev, m->buf, NULL);
    mesh_release_memory(m);
    m->used = 0;
    m->buf = VK_NULL_HANDLE;
    m->mem = VK_NULL_HANDLE;
    m->mapped = NULL;
    m->cap = 0;
    m->aclass = -1;
    int idx = (int)(handle - 1);
    if (idx < g_mesh_next) g_mesh_next = idx;
}

void vke_mesh_replace_unsync(int64_t handle, const void *data, size_t bytes,
                             uint32_t vertex_count)
{
    /* like vke_mesh_replace, but without the unconditional fence wait:
     * used by the settings-menu and HUD meshes, which are rebuilt during
     * command recording while the previous frame may still be executing
     * (a concurrent write can only tear ONE presented frame -- benign
     * flicker). The GROW path used to vkWaitForFences unconditionally,
     * which DEADLOCKED whenever it ran while the fence was reset but not
     * yet submitted -- exactly the situation during command recording
     * (the HUD dig-progress bar appearing when LMB is held). Now it only
     * waits when a frame is genuinely in flight (FREEZE FIX). */
    (void)vertex_count;
    if (handle <= 0 || handle > MAX_MESHES) return;
    MeshSlot *m = &g_meshes[handle - 1];
    if (!m->used) return;
    if (bytes == 0) return;
    if (bytes <= m->acap) {
        memcpy(m->mapped, data, bytes);
        return;
    }
    /* grow: swap in a fresh buffer/region (waits only if a frame is
     * in flight; during recording nothing is) */
    wait_frame_if_in_flight();
    VkBuffer old_buf = m->buf;
    int old_blk = m->arena_block;
    size_t old_off = m->arena_off;
    int old_cls = m->aclass;
    VkDeviceMemory old_mem = m->mem;
    int old_was_arena = (m->arena_block >= 0);
    m->buf = VK_NULL_HANDLE;
    m->mem = VK_NULL_HANDLE;
    m->arena_block = -1;
    m->aclass = -1;
    if (mesh_alloc_buffer(m, bytes) != 0)
        fatal("mesh realloc");
    if (old_buf != VK_NULL_HANDLE)
        vkDestroyBuffer(dev, old_buf, NULL);
    if (old_was_arena)
        arena_free_region(old_blk, old_off, old_cls);
    else if (old_mem != VK_NULL_HANDLE) {
        vkUnmapMemory(dev, old_mem);
        vkFreeMemory(dev, old_mem, NULL);
    }
    memcpy(m->mapped, data, bytes);
}

/* ------------------------------------------------------------------ */
/* textures                                                           */
/* ------------------------------------------------------------------ */

/* replicate pg.transform.flip(texture, flip_x=True, flip_y=False) */
static void h_flip_rgba(stbi_uc *data, int w, int h)
{
    for (int y = 0; y < h; y++) {
        stbi_uc *row = data + (size_t)y * w * 4;
        for (int x = 0; x < w / 2; x++) {
            for (int c = 0; c < 4; c++) {
                stbi_uc t = row[x * 4 + c];
                row[x * 4 + c] = row[(size_t)(w - 1 - x) * 4 + c];
                row[(size_t)(w - 1 - x) * 4 + c] = t;
            }
        }
    }
}

static int alloc_texture_slot(TexSlot **out, int *index)
{
    for (int i = 0; i < MAX_TEXTURES; i++) {
        if (!g_textures[i].used) {
            g_textures[i].used = 1;
            *out = &g_textures[i];
            *index = i;
            return 0;
        }
    }
    return -1;
}

/* upload + mipmap chain via blits; layers>1 handles the texture array */
static int upload_texture(stbi_uc *data, int w, int h, int layers,
                          int layer_h, int binding)
{
    uint32_t mips = 1;
    {
        uint32_t min_dim = (uint32_t)(w < layer_h ? w : layer_h);
        while (min_dim > 1) { min_dim >>= 1; mips++; }
    }

    TexSlot *slot;
    int idx;
    if (alloc_texture_slot(&slot, &idx) != 0) return 0;

    if (create_image_2d((uint32_t)w, (uint32_t)layer_h, (uint32_t)layers, mips,
                        VK_FORMAT_R8G8B8A8_UNORM,
                        VK_IMAGE_USAGE_TRANSFER_SRC_BIT |
                        VK_IMAGE_USAGE_TRANSFER_DST_BIT |
                        VK_IMAGE_USAGE_SAMPLED_BIT,
                        VK_IMAGE_ASPECT_COLOR_BIT,
                        layers > 1 ? VK_IMAGE_VIEW_TYPE_2D_ARRAY
                                   : VK_IMAGE_VIEW_TYPE_2D,
                        &slot->img, &slot->mem, &slot->view) != 0)
        return 0;

    /* staging buffer with the flipped RGBA data */
    size_t data_size = (size_t)w * (size_t)h * 4;
    VkBuffer staging;
    VkDeviceMemory staging_mem;
    void *staging_map;
    if (create_buffer((VkDeviceSize)data_size,
                      VK_BUFFER_USAGE_TRANSFER_SRC_BIT,
                      VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                      VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                      &staging, &staging_mem, &staging_map) != 0)
        return 0;
    memcpy(staging_map, data, data_size);

    VkCommandBuffer cb = begin_one_shot();

    /* whole image -> transfer dst (all mips, all layers) */
    image_barrier(cb, slot->img, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                  VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
                  VK_ACCESS_TRANSFER_WRITE_BIT, VK_IMAGE_ASPECT_COLOR_BIT,
                  VK_IMAGE_LAYOUT_UNDEFINED,
                  VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 0, mips, layers);

    /* copy base level of every layer */
    for (int l = 0; l < layers; l++) {
        VkBufferImageCopy region = {0};
        region.bufferOffset = (VkDeviceSize)((size_t)l * w * layer_h * 4);
        region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        region.imageSubresource.mipLevel = 0;
        region.imageSubresource.baseArrayLayer = (uint32_t)l;
        region.imageSubresource.layerCount = 1;
        region.imageExtent.width = (uint32_t)w;
        region.imageExtent.height = (uint32_t)layer_h;
        region.imageExtent.depth = 1;
        vkCmdCopyBufferToImage(cb, staging, slot->img,
                               VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &region);
    }

    /* generate mipmaps with blits (dst mip -> SRC, blit, restore DST) */
    for (uint32_t mip = 1; mip < mips; mip++) {
        image_barrier(cb, slot->img, VK_PIPELINE_STAGE_TRANSFER_BIT,
                      VK_PIPELINE_STAGE_TRANSFER_BIT,
                      VK_ACCESS_TRANSFER_WRITE_BIT,
                      VK_ACCESS_TRANSFER_READ_BIT,
                      VK_IMAGE_ASPECT_COLOR_BIT,
                      VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                      VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, mip - 1, 1, layers);
        for (int l = 0; l < layers; l++) {
            VkImageBlit blit;
            memset(&blit, 0, sizeof(blit));
            int32_t sw = w >> (mip - 1);
            int32_t sh = layer_h >> (mip - 1);
            int32_t dw = w >> mip;
            int32_t dh = layer_h >> mip;
            blit.srcSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
            blit.srcSubresource.mipLevel = mip - 1;
            blit.srcSubresource.baseArrayLayer = (uint32_t)l;
            blit.srcSubresource.layerCount = 1;
            blit.srcOffsets[1].x = sw > 1 ? sw : 1;
            blit.srcOffsets[1].y = sh > 1 ? sh : 1;
            blit.srcOffsets[1].z = 1;
            blit.dstSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
            blit.dstSubresource.mipLevel = mip;
            blit.dstSubresource.baseArrayLayer = (uint32_t)l;
            blit.dstSubresource.layerCount = 1;
            blit.dstOffsets[1].x = dw > 1 ? dw : 1;
            blit.dstOffsets[1].y = dh > 1 ? dh : 1;
            blit.dstOffsets[1].z = 1;
            vkCmdBlitImage(cb, slot->img,
                           VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                           slot->img,
                           VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                           1, &blit, VK_FILTER_NEAREST);
        }
        image_barrier(cb, slot->img, VK_PIPELINE_STAGE_TRANSFER_BIT,
                      VK_PIPELINE_STAGE_TRANSFER_BIT,
                      VK_ACCESS_TRANSFER_READ_BIT,
                      VK_ACCESS_TRANSFER_WRITE_BIT,
                      VK_IMAGE_ASPECT_COLOR_BIT,
                      VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                      VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, mip - 1, 1,
                      layers);
    }

    /* whole image -> shader read */
    image_barrier(cb, slot->img, VK_PIPELINE_STAGE_TRANSFER_BIT,
                  VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT,
                  VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT,
                  VK_IMAGE_ASPECT_COLOR_BIT,
                  VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                  VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, 0, mips, layers);

    submit_one_shot(cb);
    vkDestroyBuffer(dev, staging, NULL);
    vkFreeMemory(dev, staging_mem, NULL);

    write_texture_descriptor(binding, slot->view);
    return idx + 1;
}

int64_t vke_texture_create(const char *path, int binding)
{
    char resolved[600];
    path = resolve_path(path, resolved, sizeof(resolved));
    int w, h, n;
    stbi_uc *data = stbi_load(path, &w, &h, &n, 4);
    if (!data) {
        fatal_resource("cannot load texture", path);
        return 0;
    }
    h_flip_rgba(data, w, h);
    int64_t handle = upload_texture(data, w, h, 1, h, binding);
    stbi_image_free(data);
    return handle;
}

int64_t vke_texture_array_create(const char *path, int binding)
{
    char resolved[600];
    path = resolve_path(path, resolved, sizeof(resolved));
    int w, h, n;
    stbi_uc *data = stbi_load(path, &w, &h, &n, 4);
    if (!data) {
        fatal_resource("cannot load texture array", path);
        return 0;
    }
    /* original: num_layers = 3 * h // w  (3 tiles per layer) */
    int num_layers = 3 * h / w;
    if (num_layers < 1 || h % num_layers != 0) {
        fatal_resource("bad texture array aspect", path);
        stbi_image_free(data);
        return 0;
    }
    int layer_h = h / num_layers;
    h_flip_rgba(data, w, h);
#ifdef VKE_DEBUG_TEXTURE
    { /* debug: average color of layer 2 (GRASS) tile 0 after the flip */
        long r = 0, g = 0, b = 0;
        stbi_uc *layer = data + (size_t)2 * w * layer_h * 4;
        for (int y = 0; y < layer_h; y++)
            for (int x = 0; x < w / 3; x++) {
                stbi_uc *p = layer + ((size_t)y * w + x) * 4;
                r += p[0]; g += p[1]; b += p[2];
            }
        long cnt = (long)(w / 3) * layer_h;
        fprintf(stderr, "[vke] after flip: layer2 tile0 avg=(%ld,%ld,%ld)\n",
                r / cnt, g / cnt, b / cnt);
    }
#endif
    int64_t handle = upload_texture(data, w, h, num_layers, layer_h, binding);
    stbi_image_free(data);
    return handle;
}

/* ------------------------------------------------------------------ */
/* memory helpers for Mojo                                            */
/* ------------------------------------------------------------------ */

static void *xmalloc(size_t bytes)
{
    void *p = malloc(bytes ? bytes : 1);
    if (!p) fatal("out of memory");
    return p;
}

uint8_t  *vke_malloc_u8(size_t count)  { return (uint8_t *)xmalloc(count); }
uint32_t *vke_malloc_u32(size_t count) { return (uint32_t *)xmalloc(count * 4); }
int32_t  *vke_malloc_i32(size_t count) { return (int32_t *)xmalloc(count * 4); }
float    *vke_malloc_f32(size_t count) { return (float *)xmalloc(count * 4); }

/* free a vke_malloc_* block (used for per-build scratch like the mesh
 * builder's padded neighborhood array) */
void vke_free(void *p) { free(p); }

static void *scratch_ensure(size_t bytes)
{
    if (bytes > g_scratch_cap) {
        free(g_scratch);
        g_scratch_cap = bytes + bytes / 2 + 64;
        g_scratch = malloc(g_scratch_cap);
        if (!g_scratch) fatal("scratch alloc");
    }
    return g_scratch;
}

uint32_t *vke_scratch_u32(size_t bytes) { return (uint32_t *)scratch_ensure(bytes); }
float    *vke_scratch_f32(size_t bytes) { return (float *)scratch_ensure(bytes); }
