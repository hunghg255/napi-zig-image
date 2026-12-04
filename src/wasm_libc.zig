//! Threaded WebAssembly only: the rest of the C library's allocator.
//!
//! The threaded wasm build links Zig's wasi-libc, whose own `malloc`
//! (lib/c/malloc.zig) is single-threaded only. napi-zig exports `malloc`
//! and `free` for emnapi over its thread-safe heap (`napi.wasm_heap`), with
//! the block's length in a 16-byte header in front of it; those strong
//! symbols replace libc's weak ones. This file replaces the others (libc's
//! are weak too) with versions that share that header, so that every
//! block the C and C++ libraries get can be released by `free`.
//!
//! Blocks aligned to more than 16 bytes (`posix_memalign`, `aligned_alloc`,
//! C++'s aligned `new`) are cut out of a larger heap block. `free` hands
//! napi-zig's allocator the 16-byte header in front of the block, so
//! `allocator` below (napi-zig's allocator for this addon, `napi_allocator`
//! in the root) recognizes those headers and releases the whole block:
//! napi.wasm_heap returns every block longer than 16 bytes at an address
//! that is a multiple of 32 (power-of-two slots carved out of 64 KiB
//! pages), and the header of an over-aligned block sits 16 bytes past one
//! (its block starts at a multiple of the alignment, 32 or more).

const std = @import("std");
const napi = @import("napi");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const heap = napi.wasm_heap.allocator;
const header = 16;

extern fn malloc(size: usize) ?[*]u8;
extern fn free(ptr: ?[*]u8) void;

/// napi-zig's allocator for this addon: `napi.wasm_heap`, which also frees
/// the over-aligned blocks made below.
pub const allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = release },
};

fn alloc(_: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    return heap.rawAlloc(len, alignment, ra);
}

fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
    if (isAlignedHeader(memory)) return false;
    return heap.rawResize(memory, alignment, new_len, ra);
}

fn remap(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
    if (isAlignedHeader(memory)) return null;
    return heap.rawRemap(memory, alignment, new_len, ra);
}

fn release(_: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
    if (isAlignedHeader(memory)) {
        // The heap block it was cut out of, recorded in front of the header.
        const meta: [*]const usize = @ptrCast(@alignCast(memory.ptr - 2 * @sizeOf(usize)));
        const raw: [*]u8 = @ptrFromInt(meta[0]);
        heap.rawFree(raw[0..meta[1]], .@"16", ra);
        return;
    }
    heap.rawFree(memory, alignment, ra);
}

/// Whether `memory` is the header of an over-aligned block (see the top of
/// the file): never true of a block of napi.wasm_heap's own.
fn isAlignedHeader(memory: []u8) bool {
    return memory.len > header and @intFromPtr(memory.ptr) % 32 == 16;
}

fn alignedAlloc(alignment: usize, size: usize) ?[*]u8 {
    if (alignment <= header) return malloc(size);
    if (!std.math.isPowerOfTwo(alignment)) return null;
    const raw_len = std.math.add(usize, size, alignment + 2 * header) catch return null;
    const raw = heap.rawAlloc(raw_len, .@"16", @returnAddress()) orelse return null;
    const user = std.mem.alignForward(usize, @intFromPtr(raw) + 2 * header, alignment);
    const base: [*]usize = @ptrFromInt(user - header);
    // napi-zig's header: the length `free` passes to the allocator.
    base[0] = @max(size, 1) + header;
    const meta: [*]usize = @ptrFromInt(user - header - 2 * @sizeOf(usize));
    meta[0] = @intFromPtr(raw);
    meta[1] = raw_len;
    return @ptrFromInt(user);
}

fn usableSize(ptr: [*]u8) usize {
    return @as(*const usize, @ptrCast(@alignCast(ptr - header))).* - header;
}

fn calloc(count: usize, size: usize) callconv(.c) ?[*]u8 {
    const total = std.math.mul(usize, count, size) catch return null;
    const ptr = malloc(total) orelse return null;
    @memset(ptr[0..total], 0);
    return ptr;
}

fn realloc(old: ?[*]u8, size: usize) callconv(.c) ?[*]u8 {
    const ptr = old orelse return malloc(size);
    const old_size = usableSize(ptr);
    // In place when the heap's slot of the block holds the new length
    // (most shrinks: the slots are powers of two). `resize` refuses the
    // header of an over-aligned block.
    if (std.math.add(usize, size, header)) |new_len| {
        const base: [*]align(16) u8 = @alignCast(ptr - header);
        if (allocator.rawResize(base[0 .. old_size + header], .@"16", new_len, @returnAddress())) {
            @as(*usize, @ptrCast(base)).* = new_len;
            return ptr;
        }
    } else |_| return null;
    const new = malloc(size) orelse return null;
    @memcpy(new[0..@min(old_size, size)], ptr[0..@min(old_size, size)]);
    free(ptr);
    return new;
}

fn reallocarray(old: ?[*]u8, count: usize, size: usize) callconv(.c) ?[*]u8 {
    const total = std.math.mul(usize, count, size) catch return null;
    return realloc(old, total);
}

fn posix_memalign(out: *?[*]u8, alignment: usize, size: usize) callconv(.c) c_int {
    if (alignment < @sizeOf(usize) or !std.math.isPowerOfTwo(alignment)) return @intFromEnum(std.posix.E.INVAL);
    out.* = alignedAlloc(alignment, size) orelse return @intFromEnum(std.posix.E.NOMEM);
    return 0;
}

fn aligned_alloc(alignment: usize, size: usize) callconv(.c) ?[*]u8 {
    return alignedAlloc(alignment, size);
}

fn memalign(alignment: usize, size: usize) callconv(.c) ?[*]u8 {
    return alignedAlloc(alignment, size);
}

fn valloc(size: usize) callconv(.c) ?[*]u8 {
    return alignedAlloc(64 * 1024, size);
}

fn malloc_usable_size(ptr: ?[*]u8) callconv(.c) usize {
    return usableSize(ptr orelse return 0);
}

comptime {
    for (.{
        .{ &calloc, "calloc" },
        .{ &realloc, "realloc" },
        .{ &reallocarray, "reallocarray" },
        .{ &posix_memalign, "posix_memalign" },
        .{ &aligned_alloc, "aligned_alloc" },
        .{ &memalign, "memalign" },
        .{ &valloc, "valloc" },
        .{ &malloc_usable_size, "malloc_usable_size" },
    }) |entry| @export(entry[0], .{ .name = entry[1], .visibility = .hidden });
}

