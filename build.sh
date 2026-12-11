#!/usr/bin/env bash
# Build the Mojo + Vulkan Minecraft port (translation of
# https://github.com/StanislavPetrovV/Minecraft).
#
# The script first bootstraps any missing *build* dependency on Linux:
#   - a C compiler               (gcc / clang)
#   - Vulkan headers             (Debian/Ubuntu: libvulkan-dev)
#   - SDL2 headers               (Debian/Ubuntu: libsdl2-dev)
#   - a GLSL -> SPIR-V compiler  (glslc / glslangValidator, glslang-tools)
#   - the Mojo compiler 1.0+     (PyPI wheel: mojo-compiler)
#
# Missing pieces are installed, in order, by:
#   1. the native package manager (apt-get / dnf / pacman / zypper / apk)
#      when the script runs as root or passwordless sudo is available;
#   2. a *root-less* install under ./deps (no privileges needed):
#      - Debian/Ubuntu: `apt-get download` + `dpkg-deb -x` the dev
#        packages into deps/sysroot (headers passed via -I flags, the
#        extracted glslangValidator put on PATH);
#      - Mojo: `pip install mojo-compiler` (active environment first,
#        then --user, then --break-system-packages, then a private venv
#        in deps/venv).
#   All downloads are cached under deps/ and re-used, so re-running the
#   script only redoes the compiles. SKIP_DEPS=1 disables the install
#   attempts (offline machines).
#
# You can still point the build at custom headers yourself:
#   EXTRA_CFLAGS="-I /path/include -I /path/include/SDL2" ./build.sh
#
# Runtime requirements (NOT installed here): a Vulkan driver (a GPU, or
# mesa-vulkan-drivers/lavapipe for software rendering), libvulkan.so.1 and
# libSDL2-2.0.so.0 (dlopen'ed at runtime, no link needed). See README.md
# for the headless recipe.
set -e
cd "$(dirname "$0")"
mkdir -p build shaders/spv

DEPS="$PWD/deps"                # cached downloads + local sysroot
SYSROOT="$DEPS/sysroot"
SKIP_DEPS="${SKIP_DEPS:-0}"
mkdir -p "$DEPS"

have() { command -v "$1" >/dev/null 2>&1; }
die()  { echo "error: $*" >&2; exit 1; }
say()  { echo "  $*"; }

# ---------------------------------------------------------------------------
# [0/5] build dependencies
# ---------------------------------------------------------------------------
echo "[0/5] checking build dependencies (SKIP_DEPS=1 to disable installs)"

# a C compiler
CC_BIN=""
for t in gcc clang cc; do
  if have "$t"; then CC_BIN="$t"; break; fi
done

# privileges: run as root, via passwordless sudo, or not at all
if [ "$(id -u)" = 0 ]; then
  root_run() { "$@"; }
elif have sudo && sudo -n true >/dev/null 2>&1; then
  root_run() { sudo -n "$@"; }
else
  root_run() { return 127; }
fi

# distro package manager + dev package names (probes below verify the result)
PM=""; DEV_PKGS=""
if have apt-get; then
  PM=apt; DEV_PKGS="libvulkan-dev libsdl2-dev glslang-tools"
  if apt-cache show glslc >/dev/null 2>&1; then DEV_PKGS="$DEV_PKGS glslc"; fi
elif have dnf; then
  PM=dnf; DEV_PKGS="vulkan-loader-devel SDL2-devel glslang"
elif have pacman; then
  PM=pacman; DEV_PKGS="vulkan-headers sdl2 glslang"
elif have zypper; then
  PM=zypper; DEV_PKGS="vulkan-devel libSDL2-devel glslang-devel"
elif have apk; then
  PM=apk; DEV_PKGS="vulkan-loader-dev sdl2-dev glslang"
fi

# install with the native package manager (root/sudo only; apt retries once
# after an apt-get update in case the package lists are missing)
pm_install() {  # $@ = package names
  case $PM in
    apt)
      if root_run apt-get install -y "$@"; then return 0; fi
      root_run apt-get update || true
      root_run apt-get install -y "$@"
      ;;
    dnf)    root_run dnf install -y "$@" ;;
    pacman) root_run pacman -S --noconfirm "$@" ;;
    zypper) root_run zypper -n install -y "$@" ;;
    apk)    root_run apk add "$@" ;;
    *)      return 1 ;;
  esac
}

# SDL2 cflags: only a native pkg-config is trusted (an extracted sysroot's
# sdl2-config / sdl2.pc would still point at /usr paths that are not there)
compute_sdl_cflags() {
  SDL_CFLAGS=""
  if have pkg-config && pkg-config --exists sdl2 >/dev/null 2>&1; then
    SDL_CFLAGS="$(pkg-config --cflags sdl2)"
  fi
}
compute_sdl_cflags

# a sysroot left by a previous run *is* the deps/ cache: restore its flags
use_sysroot() {
  [ -d "$SYSROOT/usr/include" ] || return 0
  for d in "$SYSROOT/usr/include" "$SYSROOT/usr/include/SDL2" \
           "$SYSROOT/usr/include/x86_64-linux-gnu" \
           "$SYSROOT/usr/include/aarch64-linux-gnu"; do
    if [ -d "$d" ]; then EXTRA_CFLAGS="$EXTRA_CFLAGS -I $d"; fi
  done
  if [ -d "$SYSROOT/usr/bin" ]; then
    PATH="$SYSROOT/usr/bin:$PATH"; export PATH
  fi
}
use_sysroot

# probes: can the C compiler actually see the header with the current flags?
probe() {  # $1 = header name, e.g. vulkan/vulkan.h
  printf '#include <%s>\nint probe;\n' "$1" > "$DEPS/probe.c"
  $CC_BIN $SDL_CFLAGS $EXTRA_CFLAGS -fsyntax-only "$DEPS/probe.c" \
    >/dev/null 2>&1
}
check_headers() {
  VK_OK=0; SDL_OK=0
  if [ -n "$CC_BIN" ]; then
    if probe vulkan/vulkan.h; then VK_OK=1; fi
    if probe SDL.h;           then SDL_OK=1; fi
  fi
}
check_headers

detect_spv_tool() {
  SPV_TOOL=""
  if have glslc; then SPV_TOOL="glslc"; return 0; fi
  if have glslangValidator; then SPV_TOOL="glslangValidator -V"; return 0; fi
  return 1
}
detect_spv_tool || true

MOJO_OK=0
if have mojo; then MOJO_OK=1; fi

if [ "$SKIP_DEPS" != 1 ]; then

  # --- a C compiler (only installable with privileges; a root-less gcc
  #     bootstrap is out of scope -- some C compiler is assumed present)
  if [ -z "$CC_BIN" ] && [ -n "$PM" ]; then
    if root_run true >/dev/null 2>&1; then
      say "no C compiler found: installing gcc via $PM"
      pm_install gcc || true
      for t in gcc clang cc; do
        if have "$t"; then CC_BIN="$t"; break; fi
      done
    fi
  fi

  # --- Vulkan/SDL2 headers + GLSL -> SPIR-V compiler
  if [ "$VK_OK" != 1 ] || [ "$SDL_OK" != 1 ] || [ -z "$SPV_TOOL" ]; then
    if [ -n "$PM" ] && root_run true >/dev/null 2>&1; then
      say "missing Vulkan/SDL2 headers or shader compiler: installing via $PM"
      pm_install $DEV_PKGS || true
      compute_sdl_cflags
      check_headers
      detect_spv_tool || true
    fi
    # root-less Debian/Ubuntu: download the .debs, extract them locally
    if { [ "$VK_OK" != 1 ] || [ "$SDL_OK" != 1 ] || [ -z "$SPV_TOOL" ]; } \
       && [ "$PM" = apt ] && have dpkg-deb; then
      say "no root privileges: downloading dev packages into deps/debs"
      mkdir -p "$DEPS/debs" "$SYSROOT"
      if ( cd "$DEPS/debs" && apt-get download libvulkan-dev libsdl2-dev glslang-tools ); then
        for d in "$DEPS"/debs/*.deb; do
          [ -e "$d" ] || continue
          say "extracting $(basename "$d") -> deps/sysroot/"
          dpkg-deb -x "$d" "$SYSROOT"
        done
        use_sysroot
        check_headers
        detect_spv_tool || true
      else
        say "apt-get download failed (stale apt lists? try: sudo apt-get update)"
      fi
    fi
  fi

  # --- the Mojo compiler (PyPI wheel, ~80 MB)
  if [ "$MOJO_OK" != 1 ]; then
    say "Mojo compiler not found: installing it from PyPI (mojo-compiler)"
    PYBIN=""
    if have python3; then PYBIN=python3; elif have python; then PYBIN=python; fi
    ok=""
    if [ -n "$PYBIN" ]; then
      pip_cmd() { "$PYBIN" -m pip install "$@"; }
      if   pip_cmd mojo-compiler; then ok=1
      elif pip_cmd --user mojo-compiler; then ok=1
      elif pip_cmd --user --break-system-packages mojo-compiler; then ok=1
      elif "$PYBIN" -m venv "$DEPS/venv" && "$DEPS/venv/bin/pip" install mojo-compiler; then ok=1
      fi
    fi
    if [ -n "$ok" ]; then
      if have mojo; then :
      elif [ -x "$HOME/.local/bin/mojo" ]; then
        PATH="$HOME/.local/bin:$PATH"; export PATH
      elif [ -x "$DEPS/venv/bin/mojo" ]; then
        PATH="$DEPS/venv/bin:$PATH"; export PATH
      fi
      if have mojo; then MOJO_OK=1; fi
    fi
    if [ "$MOJO_OK" != 1 ]; then
      die "Mojo compiler not found and pip install failed; install it manually (pip install mojo-compiler, or see https://mojolang.org) and re-run ./build.sh"
    fi
  fi

fi  # SKIP_DEPS

# final verification (also catches SKIP_DEPS=1 runs with missing pieces)
if [ -z "$CC_BIN" ]; then
  die "no C compiler found (install gcc/clang, e.g. sudo apt-get install gcc)"
fi
if [ "$VK_OK" != 1 ]; then
  die "Vulkan headers not found (need vulkan/vulkan.h; Debian/Ubuntu: libvulkan-dev, Fedora: vulkan-loader-devel, Arch: vulkan-headers)"
fi
if [ "$SDL_OK" != 1 ]; then
  die "SDL2 headers not found (need SDL.h; Debian/Ubuntu: libsdl2-dev, Fedora: SDL2-devel, Arch: sdl2)"
fi
if [ -z "$SPV_TOOL" ]; then
  die "no GLSL->SPIR-V compiler found (glslc or glslangValidator; Debian/Ubuntu: glslang-tools)"
fi
if [ "$MOJO_OK" != 1 ]; then
  die "the Mojo compiler was not found (pip install mojo-compiler or see https://mojolang.org)"
fi
say "ready: C=$CC_BIN  Vulkan headers: ok  SDL2 headers: ok  shaders: ${SPV_TOOL%% *}  Mojo: $(mojo --version 2>/dev/null || echo present)"

# ---------------------------------------------------------------------------
# [1/5] GLSL -> SPIR-V
# ---------------------------------------------------------------------------
echo "[1/5] compiling GLSL -> SPIR-V"
for f in shaders/*.vert shaders/*.frag; do
  out="shaders/spv/$(basename "$f").spv"
  echo "  $f -> $out"
  $SPV_TOOL "$f" -o "$out"
done

# ---------------------------------------------------------------------------
# [2/5] the C backend (Vulkan + SDL2 shim)
# ---------------------------------------------------------------------------
echo "[2/5] compiling the C backend (Vulkan + SDL2 shim)"
CFLAGS="-O2 -fPIC -Wall $SDL_CFLAGS $EXTRA_CFLAGS"
$CC_BIN $CFLAGS -c shim/vk_shim.c   -o build/vk_shim.o
$CC_BIN $CFLAGS -c shim/vk_loader.c -o build/vk_loader.o
$CC_BIN $CFLAGS -c shim/sdl_shim.c  -o build/sdl_shim.o

# ---------------------------------------------------------------------------
# [3/5] Mojo sources
# ---------------------------------------------------------------------------
echo "[3/5] compiling Mojo sources"
mojo build src/main.mojo -I src \
  -Xlinker build/vk_shim.o \
  -Xlinker build/vk_loader.o \
  -Xlinker build/sdl_shim.o \
  -Xlinker -lm \
  -o build/minecraft

# ---------------------------------------------------------------------------
# [4/5] done
# ---------------------------------------------------------------------------
echo "[4/5] done. The game finds its data (assets/ + shaders/spv) relative to"
echo "the executable and the current directory, so it can be launched from any"
echo "directory, e.g. from the project root:"
echo "  ./build/minecraft"
