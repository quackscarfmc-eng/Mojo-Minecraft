# textures.mojo -- translated from textures.py
#
# pygame.image.load + pg.transform.flip(flip_x=True) + moderngl
# texture_array(...) all happen inside the C shim (stb_image + Vulkan):
# vke_texture_array_create replicates the layer math
# (num_layers = 3 * height // width; 3 tiles per layer).
#
# Texture unit assignment (texture_0.use(location=N)) becomes fixed
# descriptor set bindings: 1 = array, 2 = frame, 3 = water,
# 4 = settings-menu font atlas (assets/font_atlas.png, monospace grid).

from vk import vke_texture_create, vke_texture_array_create

def textures_load() raises:
    # load textures
    var texture_0 = vke_texture_create("assets/frame.png", 2)      # unit 0
    var texture_array_0 = vke_texture_array_create(
        "assets/tex_array_0.png", 1
    )                                                              # unit 1
    var texture_1 = vke_texture_create("assets/water.png", 3)      # unit 2
    var font_atlas = vke_texture_create("assets/font_atlas.png", 4)

    if texture_0 == 0 or texture_1 == 0 or texture_array_0 == 0 \
        or font_atlas == 0:
        print("vke: texture loading failed (missing assets/ directory?)")
