# mem.mojo -- the ONE canonical C-heap allocation layer for game data.
#
# Before this module existed the codebase had TWO parallel families of
# typed malloc wrappers around the same libc malloc (vk.vke_malloc_* --
# the C shim's version -- and worldgrid._malloc_* -- direct std.ffi
# external_call), plus direct external_call["malloc"/"free"] sprinkled
# through world.mojo. Pure algorithm modules (noise, worldgrid) also had
# to import the Vulkan engine-binding module just to allocate memory.
#
# Everything here is plain data over raw pointers (matching the rest of
# the engine's value-semantics style): typed element counts in, typed
# pointers out, frees through mem_free. It depends on nothing but
# std.ffi, so the pure modules (noise / worldgrid / terrain_gen) no
# longer depend on the engine layer.

from std.ffi import external_call, c_size_t


def mem_malloc_u8(n: Int) raises -> Pointer[UInt8, MutUntrackedOrigin]:
    return external_call["malloc", Pointer[UInt8, MutUntrackedOrigin]](
        c_size_t(n)
    )


def mem_malloc_u32(n: Int) raises -> Pointer[UInt32, MutUntrackedOrigin]:
    return external_call["malloc", Pointer[UInt32, MutUntrackedOrigin]](
        c_size_t(n * 4)
    )


def mem_malloc_i32(n: Int) raises -> Pointer[Int32, MutUntrackedOrigin]:
    return external_call["malloc", Pointer[Int32, MutUntrackedOrigin]](
        c_size_t(n * 4)
    )


def mem_malloc_i64(n: Int) raises -> Pointer[Int64, MutUntrackedOrigin]:
    return external_call["malloc", Pointer[Int64, MutUntrackedOrigin]](
        c_size_t(n * 8)
    )


def mem_malloc_f32(n: Int) raises -> Pointer[Float32, MutUntrackedOrigin]:
    return external_call["malloc", Pointer[Float32, MutUntrackedOrigin]](
        c_size_t(n * 4)
    )


def mem_malloc_ptrs(n: Int) raises -> Pointer[
    Pointer[UInt8, MutUntrackedOrigin], MutUntrackedOrigin
]:
    # array of byte pointers (mesh-neighborhood scratch)
    return external_call[
        "malloc", Pointer[Pointer[UInt8, MutUntrackedOrigin],
                          MutUntrackedOrigin]
    ](c_size_t(n * 8))


def mem_free[T: AnyType](p: Pointer[T, MutUntrackedOrigin]) raises:
    # free() takes the pointer as an opaque address, so one generic
    # wrapper covers every element type (bytes, ints, ChunkRecs, ...)
    external_call["free", NoneType](p)


def mem_zero_bytes(p: Pointer[UInt8, MutUntrackedOrigin], n: Int) raises:
    # freshly malloc'd buffers MUST be zeroed where the code relies on
    # implicit air/empty above a stored range (stale bytes would
    # otherwise surface as phantom blocks)
    _ = external_call["memset", c_size_t](p, 0, c_size_t(n))


def mem_copy_bytes(dst: Pointer[UInt8, MutUntrackedOrigin],
                   src: Pointer[UInt8, MutUntrackedOrigin],
                   n: Int) raises:
    _ = external_call["memcpy", c_size_t](dst, src, c_size_t(n))
