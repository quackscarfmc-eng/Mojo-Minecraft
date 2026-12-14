# Minecraft (Mojo + Vulkan)

A 1:1 translation of [StanislavPetrovV/Minecraft](https://github.com/StanislavPetrovV/Minecraft)
("Voxel Engine (like Minecraft) in Python and OpenGL") into the
[Mojo](https://mojolang.org) language, with the OpenGL rendering backend
(moderngl) replaced by a Vulkan backend — **now an infinite, streamed,
procedurally generated world** (see the next section).

Controls: **WASD + mouse + SPACE (jump)** in the default walk mode,
which now runs **Minecraft's actual Java Edition player physics 1:1**:
fixed 20 TPS ticks with the vanilla constants — walk 4.317 blocks/s,
sprint 5.612, sneak 1.295, jump apex 1.2522 blocks over 12 ticks — with
the camera interpolated between ticks for smooth rendering at any
frame rate. **Hold Left Ctrl (or double-tap W) to SPRINT**: +30%
speed, a forward boost on sprint-jumps and a 10% wider FOV; cancelled
by releasing W, sneaking, hitting a wall or entering water. **Hold
Left/Right Shift to SNEAK**: 30% input, a 1.5-block hitbox with a
crouched camera (1.27 eye height), and edge protection so you cannot
walk off block edges while crouching. Bodies of water are now
**swimmable** (Java water physics: sink slowly, hold SPACE to swim up,
push against a shore to hop out). **F** toggles the original free-fly
camera (**WASDQE** + mouse). Block interaction works like Minecraft:
**hold the LEFT mouse button to dig** the targeted block (each block
type has its own break time and grows a crack overlay), **press/hold
the RIGHT mouse button to place** the selected block against the face
you are looking at (holding auto-places at Minecraft's 4 blocks/s),
and **keys 1-7 pick the block in hand** (the hotbar at the bottom of
the screen shows the selection). **F11 toggles fullscreen** (borderless
desktop) at any time, like Minecraft. **ESC opens the settings menu**
(render-distance slider **2..64 chunks**, GUI-scale slider, a Window
row with WINDOWED / MAXIMIZED / FULLSCREEN buttons, RESUME and EXIT
GAME) and pauses the player; quitting happens through the menu's EXIT
GAME button or the window close button — ESC no longer quits the game.

```
Python + moderngl + pygame + numba + PyGLM + opensimplex
                        |
                  (this port)
                        v
Mojo + Vulkan + SDL2  (all game logic in Mojo; a thin C shim performs the
                       raw Vulkan/SDL calls via dlopen, driven from Mojo
                       through Mojo 1.0's std.ffi external_call FFI)
```


## Credits

* Original project: https://github.com/StanislavPetrovV/Minecraft (MIT,
  Copyright (c) 2023 StanislavPetrovV) — the `assets/*.png` files are
  copied unmodified from that repository.
* OpenSimplex noise: ported from the `opensimplex` 0.4.4 internals
  (https://github.com/lmas/opensimplex), which derive from KdotJPG's
  OpenSimplex.
* `shim/stb_image.h`: public-domain image loading
  (https://github.com/nothings/stb).
* The LICENSE file is the original project's MIT license; this
  translation inherits it.
