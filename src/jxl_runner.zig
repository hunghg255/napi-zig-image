//! A `JxlParallelRunner` for the libjxl decoder (`src/c/jxl.c`): a pool of
//! worker threads, started on first use and kept for the life of the
//! process, that the decoder hands its per-group work to.
//!
//! upstream's jxl-rs decodes on one thread; libjxl's output does not depend
//! on the number of threads, so this only makes a decode faster. One decode
//! uses the pool at a time: a decode that finds it busy (several decodes in
//! flight on Node's thread pool, which keep the cores busy anyway) runs its
//! work on its own thread, as without a runner. WebAssembly builds (no
//! threads of their own here) always run the work in place.

const std = @import("std");
const builtin = @import("builtin");

const io = std.Io.Threaded.global_single_threaded.io();

const InitFn = *const fn (opaque_: ?*anyopaque, num_threads: usize) callconv(.c) c_int;
const RunFn = *const fn (opaque_: ?*anyopaque, value: u32, thread_id: usize) callconv(.c) void;

const has_threads = !builtin.cpu.arch.isWasm() and !builtin.single_threaded;
/// Threads besides the caller's.
const max_workers = 7;

/// The job being run: written while `busy` is held and no worker is in it.
var job_opaque: ?*anyopaque = null;
var job_func: RunFn = undefined;
var job_end: u32 = 0;
/// The thread ids of the job are 0 (the caller) to `job_workers`.
var job_workers: usize = 0;
var job_next: std.atomic.Value(u32) = .init(0);
/// Bumped for every job: the workers wait on it.
var generation: std.atomic.Value(u32) = .init(0);
/// Workers still in the current job: the caller waits on it.
var pending: std.atomic.Value(u32) = .init(0);
/// Held by the decode using the pool.
var busy: std.atomic.Value(bool) = .init(false);
/// Workers started (once, by the first decode that gets the pool).
var workers: u32 = 0;
var started = false;

fn work(thread_id: usize) void {
    while (true) {
        const v = job_next.fetchAdd(1, .monotonic);
        if (v >= job_end) return;
        job_func(job_opaque, v, thread_id);
    }
}

fn worker(id: usize) void {
    var seen: u32 = 0;
    while (true) {
        var g = generation.load(.acquire);
        while (g == seen) {
            io.futexWaitUncancelable(u32, &generation.raw, seen);
            g = generation.load(.acquire);
        }
        seen = g;
        if (id <= job_workers) work(id);
        if (pending.fetchSub(1, .acq_rel) == 1) io.futexWake(u32, &pending.raw, 1);
    }
}

fn startWorkers() void {
    started = true;
    const cpus = std.Thread.getCpuCount() catch 1;
    const want: u32 = @intCast(@min(max_workers, cpus -| 1));
    var n: u32 = 0;
    while (n < want) : (n += 1) {
        const t = std.Thread.spawn(.{ .stack_size = 1 << 20 }, worker, .{@as(usize, n + 1)}) catch break;
        t.detach();
    }
    workers = n;
}

fn serial(opaque_: ?*anyopaque, init: InitFn, func: RunFn, start: u32, end: u32) c_int {
    const rc = init(opaque_, 1);
    if (rc != 0) return rc;
    var v = start;
    while (v < end) : (v += 1) func(opaque_, v, 0);
    return 0;
}

export fn nzi_jxl_parallel_runner(_: ?*anyopaque, opaque_: ?*anyopaque, init: InitFn, func: RunFn, start: u32, end: u32) callconv(.c) c_int {
    if (!has_threads or end -| start < 2) return serial(opaque_, init, func, start, end);
    if (busy.cmpxchgStrong(false, true, .acquire, .monotonic) != null) return serial(opaque_, init, func, start, end);
    defer busy.store(false, .release);
    if (!started) startWorkers();
    if (workers == 0) return serial(opaque_, init, func, start, end);
    // (More threads than items would find nothing to do.)
    const n: usize = @min(workers, end - start - 1);
    const rc = init(opaque_, n + 1);
    if (rc != 0) return rc;
    job_opaque = opaque_;
    job_func = func;
    job_end = end;
    job_workers = n;
    job_next.store(start, .monotonic);
    // Every worker wakes up (those past `n` only to report back), so every
    // one is waited for.
    pending.store(workers, .monotonic);
    _ = generation.fetchAdd(1, .release);
    io.futexWake(u32, &generation.raw, workers);
    work(0);
    var p = pending.load(.acquire);
    while (p != 0) {
        io.futexWaitUncancelable(u32, &pending.raw, p);
        p = pending.load(.acquire);
    }
    return 0;
}
