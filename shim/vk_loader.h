/*
 * vk_loader.h -- dlopen-based Vulkan function loader (VK_NO_PROTOTYPES).
 *
 * Including this header FIRST (before any SDL header) keeps VK_NO_PROTOTYPES
 * defined, so the Vulkan function *prototypes* are never declared and the
 * names below resolve to our function-pointer variables instead.
 */
#ifndef VKE_VK_LOADER_H
#define VKE_VK_LOADER_H

#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>

/* Loaded once with dlsym() from the Vulkan loader library. */
extern PFN_vkGetInstanceProcAddr pvkGetInstanceProcAddr;

/* Global-level functions (retrieved with a NULL instance). */
#define VKE_VK_GLOBAL(F) \
    F(vkCreateInstance) \
    F(vkEnumerateInstanceExtensionProperties)

/* Instance/device-level functions (retrieved with the live instance). */
#define VKE_VK_INSTANCE(F) \
    F(vkDestroyInstance) \
    F(vkEnumeratePhysicalDevices) \
    F(vkGetPhysicalDeviceProperties) \
    F(vkGetPhysicalDeviceMemoryProperties) \
    F(vkGetPhysicalDeviceFeatures) \
    F(vkGetPhysicalDeviceQueueFamilyProperties) \
    F(vkGetPhysicalDeviceSurfaceSupportKHR) \
    F(vkGetPhysicalDeviceSurfaceCapabilitiesKHR) \
    F(vkGetPhysicalDeviceSurfaceFormatsKHR) \
    F(vkGetPhysicalDeviceSurfacePresentModesKHR) \
    F(vkCreateDevice) \
    F(vkDestroyDevice) \
    F(vkGetDeviceQueue) \
    F(vkCreateDebugUtilsMessengerEXT) \
    F(vkDestroyDebugUtilsMessengerEXT) \
    F(vkCreateSwapchainKHR) \
    F(vkDestroySwapchainKHR) \
    F(vkGetSwapchainImagesKHR) \
    F(vkAcquireNextImageKHR) \
    F(vkQueuePresentKHR) \
    F(vkQueueSubmit) \
    F(vkQueueWaitIdle) \
    F(vkCreateSemaphore) \
    F(vkDestroySemaphore) \
    F(vkCreateFence) \
    F(vkDestroyFence) \
    F(vkWaitForFences) \
    F(vkResetFences) \
    F(vkCreateImageView) \
    F(vkDestroyImageView) \
    F(vkCreateRenderPass) \
    F(vkDestroyRenderPass) \
    F(vkCreateFramebuffer) \
    F(vkDestroyFramebuffer) \
    F(vkCreateCommandPool) \
    F(vkDestroyCommandPool) \
    F(vkAllocateCommandBuffers) \
    F(vkFreeCommandBuffers) \
    F(vkResetCommandBuffer) \
    F(vkBeginCommandBuffer) \
    F(vkEndCommandBuffer) \
    F(vkCreateShaderModule) \
    F(vkDestroyShaderModule) \
    F(vkCreatePipelineLayout) \
    F(vkDestroyPipelineLayout) \
    F(vkCreateGraphicsPipelines) \
    F(vkDestroyPipeline) \
    F(vkCreateDescriptorSetLayout) \
    F(vkDestroyDescriptorSetLayout) \
    F(vkCreateDescriptorPool) \
    F(vkDestroyDescriptorPool) \
    F(vkAllocateDescriptorSets) \
    F(vkUpdateDescriptorSets) \
    F(vkCreateBuffer) \
    F(vkDestroyBuffer) \
    F(vkGetBufferMemoryRequirements) \
    F(vkAllocateMemory) \
    F(vkFreeMemory) \
    F(vkMapMemory) \
    F(vkUnmapMemory) \
    F(vkBindBufferMemory) \
    F(vkCreateImage) \
    F(vkDestroyImage) \
    F(vkGetImageMemoryRequirements) \
    F(vkBindImageMemory) \
    F(vkCreateSampler) \
    F(vkDestroySampler) \
    F(vkCmdBeginRenderPass) \
    F(vkCmdEndRenderPass) \
    F(vkCmdBindPipeline) \
    F(vkCmdBindDescriptorSets) \
    F(vkCmdSetViewport) \
    F(vkCmdSetScissor) \
    F(vkCmdBindVertexBuffers) \
    F(vkCmdDraw) \
    F(vkCmdPushConstants) \
    F(vkCmdPipelineBarrier) \
    F(vkCmdCopyBuffer) \
    F(vkCmdCopyBufferToImage) \
    F(vkCmdCopyImageToBuffer) \
    F(vkCmdBlitImage)

#define VKE_DECLARE(fn) extern PFN_##fn fn;
VKE_VK_GLOBAL(VKE_DECLARE)
VKE_VK_INSTANCE(VKE_DECLARE)
#undef VKE_DECLARE

/* Load "libvulkan.so.1" (fallback "libvulkan.so") and resolve the entry
 * point. Returns 0 on success. */
int vk_loader_bootstrap(void);

/* Resolve global-level functions (NULL instance). */
void vk_loader_load_global(void);

/* Resolve instance/device functions for a created instance. */
void vk_loader_load_instance(VkInstance instance);

#endif /* VKE_VK_LOADER_H */
