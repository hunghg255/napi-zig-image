//! Telling the JS engine how much memory JS objects hold outside its heap.
//!
//! A `Transformer` is a few bytes of JS object in front of its input and
//! decoded pixels (megabytes), and the garbage collector only sees the
//! former: without being told, it has no reason to collect the objects of
//! a loop that makes one `Transformer` after another, and the pixels pile
//! up (to the 4 GiB of the WebAssembly build's memory, which then fails
//! with "Out of memory"; natively, to gigabytes of RSS).
//!
//! Natively, `napi_adjust_external_memory` is exactly that: V8 counts the
//! bytes in its external memory and schedules collections by it.
//!
//! On WebAssembly, emnapi's `napi_adjust_external_memory` only keeps a
//! count (a call into JS for nothing, so it is not made), and JS has no
//! API to give the engine one. What the engine does
//! count is the backing store of every `ArrayBuffer`, so the count here is
//! mirrored by ballast: one 32 MiB `ArrayBuffer` per 32 MiB held, kept in
//! an array the addon references. Nothing ever touches those buffers; at
//! 32 MiB the C allocators hand them out as fresh zero pages (glibc maps
//! every block of that size), so they take address space but no RSS. The
//! ballast is settled to the count whenever the count grows (finalizers,
//! which make it drop, may not call into JS), and returned Buffers are
//! counted too there: on WebAssembly they are views of the addon's memory.

const std = @import("std");
const builtin = @import("builtin");
const napi = @import("napi");
const c = napi.c;

const is_wasm = builtin.cpu.arch.isWasm();

/// Reports `bytes` more held for JS objects. On the JS thread, not in a
/// finalizer.
pub fn grow(env: napi.Env, bytes: usize) void {
    if (bytes == 0) return;
    if (is_wasm) {
        held +|= bytes;
        if (held / chunk != chunks) settle(env);
    } else {
        var total: i64 = 0;
        _ = c.napi_adjust_external_memory(env.raw, @intCast(bytes), &total);
    }
}

/// Reports `bytes` fewer held. Fine in a finalizer.
pub fn shrink(env: napi.Env, bytes: usize) void {
    if (bytes == 0) return;
    if (is_wasm) {
        held -|= bytes;
    } else {
        var total: i64 = 0;
        _ = c.napi_adjust_external_memory(env.raw, -@as(i64, @intCast(bytes)), &total);
    }
}

// --- WebAssembly: the ballast ------------------------------------------------------
// (Per instance, which is per env: every JS thread that loads the
// WebAssembly build instantiates it anew, and only the JS thread gets here.)

const chunk = 32 << 20;

/// The bytes reported and not yet released.
var held: usize = 0;
/// A JS array of `chunks` ArrayBuffers of `chunk` bytes.
var ballast: c.napi_ref = null;
var chunks: u32 = 0;

fn settle(env: napi.Env) void {
    settleTo(env, @intCast(held / chunk)) catch {
        // (Ballast is best effort: never let it fail the call.)
        var ignored: c.napi_value = null;
        _ = c.napi_get_and_clear_last_exception(env.raw, &ignored);
    };
}

fn settleTo(env: napi.Env, want: u32) napi.Error!void {
    var array: c.napi_value = null;
    if (ballast) |ref| {
        try env.check(c.napi_get_reference_value(env.raw, ref, &array));
    } else {
        try env.check(c.napi_create_array(env.raw, &array));
        try env.check(c.napi_create_reference(env.raw, array, 1, &ballast));
    }
    while (chunks < want) : (chunks += 1) {
        var buffer: c.napi_value = null;
        try env.check(c.napi_create_arraybuffer(env.raw, chunk, null, &buffer));
        try env.check(c.napi_set_element(env.raw, array, chunks, buffer));
    }
    while (chunks > want) {
        chunks -= 1;
        try env.check(c.napi_delete_element(env.raw, array, chunks, null));
    }
}
