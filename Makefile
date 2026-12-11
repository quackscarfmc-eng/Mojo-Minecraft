# Makefile for the Mojo + Vulkan Minecraft port
# (same steps as build.sh; `make` / `make run` / `make clean`)
#
# Tip: run ./build.sh once first — it auto-installs any missing build
# dependency (Vulkan/SDL2 headers, glslang, the Mojo compiler) into deps/
# or via the package manager; this Makefile assumes they are present.

CC      := gcc
MOJO    := mojo
SDL_CFLAGS := $(shell pkg-config --cflags sdl2 2>/dev/null || sdl2-config --cflags 2>/dev/null || echo "")
CFLAGS  := -O2 -fPIC -Wall $(SDL_CFLAGS) $(EXTRA_CFLAGS)

# pick a GLSL -> SPIR-V compiler
GLSLC   := $(shell command -v glslc 2>/dev/null)
GLSLANG := $(shell command -v glslangValidator 2>/dev/null)
ifeq ($(GLSLC),)
  ifeq ($(GLSLANG),)
    $(error no GLSL->SPIR-V compiler found: install glslc or glslang-tools)
  endif
  SPVCMD = glslangValidator -V
else
  SPVCMD = glslc
endif

SHADERS := $(wildcard shaders/*.vert shaders/*.frag)
SPV     := $(patsubst shaders/%,shaders/spv/%.spv,$(SHADERS))
OBJS    := build/vk_shim.o build/vk_loader.o build/sdl_shim.o

.PHONY: all run clean

all: build/minecraft

build shaders/spv:
	mkdir -p build shaders/spv

shaders/spv/%.spv: shaders/% | shaders/spv
	$(SPVCMD) $< -o $@

build/vk_shim.o: shim/vk_shim.c shim/shim.h shim/sdl_shim.h shim/vk_loader.h | build
	$(CC) $(CFLAGS) -c $< -o $@

build/vk_loader.o: shim/vk_loader.c shim/vk_loader.h | build
	$(CC) $(CFLAGS) -c $< -o $@

build/sdl_shim.o: shim/sdl_shim.c shim/sdl_shim.h shim/shim.h | build
	$(CC) $(CFLAGS) -c $< -o $@

build/minecraft: $(SPV) $(OBJS) $(wildcard src/*.mojo src/*/*.mojo) | build
	$(MOJO) build src/main.mojo -I src \
                -Xlinker build/vk_shim.o \
                -Xlinker build/vk_loader.o \
                -Xlinker build/sdl_shim.o \
                -Xlinker -lm \
                -o $@

run: all
	./build/minecraft

clean:
	rm -rf build shaders/spv
