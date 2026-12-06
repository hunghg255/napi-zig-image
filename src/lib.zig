//! The Node-API surface: `Transformer`, the enums (as plain objects of
//! numbers, like napi-rs exports them) and the top-level functions of
//! `@napi-rs/image`, with the same names, defaults and error messages.
//! The hand-written `index.d.ts` holds the TypeScript declarations;
//! napi-zig's generated ones go to `binding.d.ts` (they type the enums as
//! plain numbers).

const std = @import("std");
const napi = @import("napi");
const image = @import("image.zig");
const codecs = @import("codecs.zig");
const pipeline = @import("pipeline.zig");
const resize_mod = @import("resize.zig");
const ops = @import("ops.zig");
const oxipng = @import("oxipng.zig");
const optimize = @import("optimize.zig");
const avif_mod = @import("avif.zig");
const svg = @import("svg.zig");
const extmem = @import("extmem.zig");

const Allocator = std.mem.Allocator;
const Failure = pipeline.Failure;
const gpa = codecs.malloc_allocator;

comptime {
    napi.module(@This());
    // Threaded WebAssembly: the C library's allocator (see wasm_libc.zig).
    if (wasm_threads) _ = @import("wasm_libc.zig");
    // WebAssembly: libdeflate's Adler-32 (see adler32.zig).
    if (@import("builtin").cpu.arch.isWasm()) _ = @import("adler32.zig");
}

const is_wasm = @import("builtin").cpu.arch.isWasm();
const wasm_threads = is_wasm and !@import("builtin").single_threaded;

/// napi-zig's allocator: its default, but on threaded WebAssembly one that
/// also releases the over-aligned blocks of the C libraries (wasm_libc.zig).
pub const napi_allocator: std.mem.Allocator = if (wasm_threads)
    @import("wasm_libc.zig").allocator
else if (@import("builtin").cpu.arch.isWasm())
    std.heap.wasm_allocator
else
    std.heap.smp_allocator;

// --- enums ------------------------------------------------------------------------

const ResizeFilterTypeObject = struct { Nearest: u32 = 0, Triangle: u32 = 1, CatmullRom: u32 = 2, Gaussian: u32 = 3, Lanczos3: u32 = 4 };
const ResizeFitObject = struct { Cover: u32 = 0, Fill: u32 = 1, Inside: u32 = 2 };
const FastResizeFilterObject = struct { Box: u32 = 0, Bilinear: u32 = 1, Hamming: u32 = 2, CatmullRom: u32 = 3, Mitchell: u32 = 4, Lanczos3: u32 = 5 };
const JsColorTypeObject = struct { L8: u32 = 0, La8: u32 = 1, Rgb8: u32 = 2, Rgba8: u32 = 3, L16: u32 = 4, La16: u32 = 5, Rgb16: u32 = 6, Rgba16: u32 = 7, Rgb32F: u32 = 8, Rgba32F: u32 = 9 };
const OrientationObject = struct { Horizontal: u32 = 1, MirrorHorizontal: u32 = 2, Rotate180: u32 = 3, MirrorVertical: u32 = 4, MirrorHorizontalAndRotate270Cw: u32 = 5, Rotate90Cw: u32 = 6, MirrorHorizontalAndRotate90Cw: u32 = 7, Rotate270Cw: u32 = 8 };
const BlendModeObject = struct { Over: u32 = 0, Clear: u32 = 1, Source: u32 = 2, In: u32 = 3, Out: u32 = 4, Atop: u32 = 5, Dest: u32 = 6, DestOver: u32 = 7, DestIn: u32 = 8, DestOut: u32 = 9, DestAtop: u32 = 10, Xor: u32 = 11, Add: u32 = 12, Saturate: u32 = 13, Multiply: u32 = 14, Screen: u32 = 15, Overlay: u32 = 16, Darken: u32 = 17, Lighten: u32 = 18, ColorDodge: u32 = 19, ColorBurn: u32 = 20, HardLight: u32 = 21, SoftLight: u32 = 22, Difference: u32 = 23, Exclusion: u32 = 24 };
const GravityObject = struct { Center: u32 = 0, North: u32 = 1, NorthEast: u32 = 2, East: u32 = 3, SouthEast: u32 = 4, South: u32 = 5, SouthWest: u32 = 6, West: u32 = 7, NorthWest: u32 = 8 };
const CompressionTypeObject = struct { Default: u32 = 0, Fast: u32 = 1, Best: u32 = 2 };
const FilterTypeObject = struct { NoFilter: u32 = 0, Sub: u32 = 1, Up: u32 = 2, Avg: u32 = 3, Paeth: u32 = 4, Adaptive: u32 = 5 };
const ChromaSubsamplingObject = struct { Yuv444: u32 = 0, Yuv422: u32 = 1, Yuv420: u32 = 2, Yuv400: u32 = 3 };
const PngRowFilterObject = struct { None: u32 = 0, Sub: u32 = 1, Up: u32 = 2, Average: u32 = 3, Paeth: u32 = 4 };

pub const ResizeFilterType: ResizeFilterTypeObject = .{};
pub const ResizeFit: ResizeFitObject = .{};
pub const FastResizeFilter: FastResizeFilterObject = .{};
pub const JsColorType: JsColorTypeObject = .{};
pub const Orientation: OrientationObject = .{};
pub const BlendMode: BlendModeObject = .{};
pub const Gravity: GravityObject = .{};
pub const CompressionType: CompressionTypeObject = .{};
pub const FilterType: FilterTypeObject = .{};
pub const ChromaSubsampling: ChromaSubsamplingObject = .{};
pub const PngRowFilter: PngRowFilterObject = .{};

/// A napi-rs numeric enum argument: an unknown value is an `InvalidArg`.
fn enumArg(comptime E: type, env: napi.Env, comptime name: []const u8, value: ?u32) napi.Error!?E {
    const v = value orelse return null;
    inline for (@typeInfo(E).@"enum".field_values) |fv| {
        if (v == fv) return @as(E, @enumFromInt(fv));
    }
    return throwFormatted(env, "value `{d}` does not match any variant of enum `" ++ name ++ "`", .{v});
}

/// Throws an `Error` with code `InvalidArg`.
fn throwFormatted(env: napi.Env, comptime fmt: []const u8, args: anytype) error{PendingException} {
    var f = Failure.init(.InvalidArg, fmt, args);
    return throwFailure(env, &f);
}

fn throwFailure(env: napi.Env, failure: *Failure) error{PendingException} {
    return env.throwMessage(.@"error", @tagName(failure.code), failure.message().ptr);
}

/// `fromSvg`'s input: napi-rs `Either<String, &[u8]>` (a string, or a
/// `Uint8Array` / `Buffer`; the bytes are borrowed for the call).
fn svgInput(env: napi.Env, arena: Allocator, input: napi.Value) napi.Error![]const u8 {
    if (try input.typeOf() == .string) return input.as([]const u8, arena);
    var is_typed = false;
    try env.check(napi.c.napi_is_typedarray(env.raw, input.raw, &is_typed));
    if (is_typed) {
        var kind: napi.c.napi_typedarray_type = undefined;
        var len: usize = 0;
        var ptr: ?*anyopaque = null;
        try env.check(napi.c.napi_get_typedarray_info(env.raw, input.raw, &kind, &len, &ptr, null, null));
        if (kind == .uint8_array) return if (len == 0 or ptr == null) &.{} else @as([*]const u8, @ptrCast(ptr.?))[0..len];
    }
    return env.throwMessage(.@"error", "InvalidArg", "Value is none of these types `String`, `TypedArray<u8>`, ");
}

/// napi-rs' error for an argument that should be a string
/// (`check_status_and_type!`): code `StringExpected`, and the value
/// described as napi-rs does.
fn throwStringExpected(env: napi.Env, arena: Allocator, value: napi.Value) napi.Error {
    const t = try value.typeOf();
    const desc: []const u8 = switch (t) {
        .boolean, .number => blk: {
            var str: napi.c.napi_value = null;
            try env.check(napi.c.napi_coerce_to_string(env.raw, value.raw, &str));
            const text = try (napi.Value{ .env = env, .raw = str }).as([]const u8, arena);
            break :blk try std.fmt.allocPrint(arena, "{s} {s} ", .{ if (t == .boolean) "Boolean" else "Number", text });
        },
        .object => blk: {
            const json = try (napi.Value{ .env = env, .raw = try env.getGlobal() }).get("JSON");
            const text = try (try json.get("stringify")).call(json, .{value});
            break :blk try std.fmt.allocPrint(arena, "Object {s}", .{try text.as([]const u8, arena)});
        },
        .function => blk: {
            const name = try (try value.get("name")).as([]const u8, arena);
            break :blk try std.fmt.allocPrint(arena, "function {s}(..) ", .{if (name.len == 0) "anonymous" else name});
        },
        .symbol => "Symbol",
        .external => "External",
        // (napi-rs is built without `napi6` upstream: a BigInt is `Unknown`.)
        else => "Unknown",
    };
    const msg = try std.fmt.allocPrintSentinel(arena, "Failed to convert JavaScript value `{s}` into rust type `String`", .{desc}, 0);
    return env.throwMessage(.@"error", "StringExpected", msg.ptr);
}

fn notImplemented(env: napi.Env, comptime what: []const u8) error{PendingException} {
    var f = pipeline.unsupported(what);
    return throwFailure(env, &f);
}

// --- results ------------------------------------------------------------------------

/// What a `Transformer`'s result reports to the engine (extmem.zig) once
/// back on the JS thread: the bytes the `Transformer` held when the work
/// was done, a decode in the work having made them grow. (Only growth:
/// the `Transformer` itself reports the rest, see `Transformer.account`.)
const Ledger = struct {
    source: *pipeline.Source,
    bytes: usize,

    fn of(source: *pipeline.Source, args: *const pipeline.Args) Ledger {
        return .{ .source = source.retain(), .bytes = source.held() +| args.overlayBytes() };
    }

    fn settle(self: Ledger, env: napi.Env) void {
        const s = self.source;
        if (s.tracked and self.bytes > s.reported) {
            extmem.grow(env, self.bytes - s.reported);
            s.reported = self.bytes;
        }
        s.release();
    }
};

/// A `Buffer`, or the error upstream would throw / reject with.
pub const EncodeResult = struct {
    data: ?[]u8 = null,
    failure: Failure = .{},
    ledger: ?Ledger = null,

    pub const napi_ts = .{ .literal = "Buffer" };

    fn fail(f: Failure) EncodeResult {
        return .{ .failure = f };
    }

    pub fn toNapi(self: EncodeResult, env: napi.Env) napi.Error!napi.c.napi_value {
        if (self.ledger) |l| l.settle(env);
        if (self.data) |data| {
            if (is_wasm and data.len > 0) return wasmBuffer(env, data);
            return napi.toJs(env, napi.OwnedBuffer{ .data = data, .allocator = gpa });
        }
        var f = self.failure;
        return throwFailure(env, &f);
    }

    pub fn napiAbandon(self: EncodeResult, env: napi.Env) void {
        if (self.ledger) |l| l.settle(env);
        if (self.data) |data| gpa.free(data);
    }
};

/// WebAssembly: `data` as a `Buffer` without a copy, which emnapi makes a
/// view of the addon's memory - memory the engine does not count, so it
/// is reported (extmem.zig) until the `Buffer` is collected. (Natively,
/// V8 counts the memory behind every `Buffer`: `napi.OwnedBuffer`.)
fn wasmBuffer(env: napi.Env, data: []u8) napi.Error!napi.c.napi_value {
    var result: napi.c.napi_value = null;
    const status = napi.c.napi_create_external_buffer(env.raw, data.len, data.ptr, &freeWasmBuffer, @ptrFromInt(data.len), &result);
    if (status == .ok) {
        extmem.grow(env, codecs.heapCost(data.len));
        return result;
    }
    defer gpa.free(data);
    if (status != .no_external_buffers_allowed) try env.check(status);
    try env.check(napi.c.napi_create_buffer_copy(env.raw, data.len, data.ptr, null, &result));
    return result;
}

fn freeWasmBuffer(raw_env: napi.c.napi_env, data: ?*anyopaque, hint: ?*anyopaque) callconv(.c) void {
    const len = @intFromPtr(hint);
    gpa.free(@as([*]u8, @ptrCast(data.?))[0..len]);
    extmem.shrink(.{ .raw = raw_env }, codecs.heapCost(len));
}

/// Upstream's `Metadata` object (`exif` / `orientation` left out when
/// there are none).
pub const MetadataResult = struct {
    out: ?pipeline.MetadataOut = null,
    failure: Failure = .{},
    ledger: ?Ledger = null,

    pub const napi_ts = .{ .literal = "Metadata" };

    pub fn napiAbandon(self: MetadataResult, env: napi.Env) void {
        if (self.ledger) |l| l.settle(env);
    }

    pub fn toNapi(self: MetadataResult, env: napi.Env) napi.Error!napi.c.napi_value {
        if (self.ledger) |l| l.settle(env);
        const m = self.out orelse {
            var f = self.failure;
            return throwFailure(env, &f);
        };
        const obj = napi.Value{ .env = env, .raw = try env.createObject() };
        try obj.set("width", m.width);
        try obj.set("height", m.height);
        if (m.exif.len > 0) {
            const e = napi.Value{ .env = env, .raw = try env.createObject() };
            for (m.exif) |entry| try e.setProperty(entry.name, entry.value);
            try obj.set("exif", e);
        }
        if (m.orientation) |o| try obj.set("orientation", @as(u32, o));
        try obj.set("format", m.format.name());
        try obj.set("colorType", @as(u32, @intFromEnum(m.color)));
        return obj.raw;
    }
};

// --- tasks --------------------------------------------------------------------------

/// What a task needs from its `Transformer`: a reference to the source and
/// a copy of the staged arguments. Owned by the task.
const Job = struct {
    source: *pipeline.Source,
    args: pipeline.Args,

    pub const napi_task_owned = true;

    fn init(t: *const Transformer) !Job {
        return .{ .source = t._source.retain(), .args = t._args.clone() catch |err| {
            t._source.release();
            return err;
        } };
    }

    pub fn deinit(self: *Job) void {
        self.args.deinit();
        self.source.release();
    }
};

fn metadataWork(arena: Allocator, job: Job, with_exif: bool) MetadataResult {
    var failure: Failure = .{};
    const out = pipeline.metadata(arena, job.source, &job.args, with_exif, &failure) catch
        return .{ .failure = failure, .ledger = .of(job.source, &job.args) };
    return .{ .out = out, .ledger = .of(job.source, &job.args) };
}

fn encodeWork(job: Job, options: pipeline.EncodeOptions) EncodeResult {
    var failure: Failure = .{};
    const data = pipeline.encode(job.source, &job.args, options, &failure) catch
        return .{ .failure = failure, .ledger = .of(job.source, &job.args) };
    return .{ .data = data, .ledger = .of(job.source, &job.args) };
}

fn failedWork(failure: Failure) EncodeResult {
    return .fail(failure);
}

fn failedMetadataWork(failure: Failure) MetadataResult {
    return .{ .failure = failure };
}

fn spawnEncode(t: *const Transformer, options: pipeline.EncodeOptions, signal: ?napi.AbortSignal) napi.Async(EncodeResult) {
    const job = Job.init(t) catch return spawnFailure(Failure.outOfMemory(), signal);
    return napi.Async(EncodeResult).spawn(encodeWork, .{ job, options }).cancelOn(signal);
}

fn runEncode(t: *const Transformer, options: pipeline.EncodeOptions) EncodeResult {
    var failure: Failure = .{};
    const data = pipeline.encode(t._source, &t._args, options, &failure) catch
        return .{ .failure = failure, .ledger = .of(t._source, &t._args) };
    return .{ .data = data, .ledger = .of(t._source, &t._args) };
}

fn spawnFailure(failure: Failure, signal: ?napi.AbortSignal) napi.Async(EncodeResult) {
    return napi.Async(EncodeResult).spawn(failedWork, .{failure}).cancelOn(signal);
}

// --- options objects ------------------------------------------------------------------

pub const ResizeOptions = struct {
    width: u32,
    height: ?u32 = null,
    filter: ?u32 = null,
    fit: ?u32 = null,
};

pub const FastResizeOptions = struct {
    width: u32,
    height: ?u32 = null,
    filter: ?u32 = null,
    fit: ?u32 = null,
};

pub const CompositeOptions = struct {
    top: ?i64 = null,
    left: ?i64 = null,
    gravity: ?u32 = null,
    blend: ?u32 = null,
    tile: ?bool = null,
    opacity: ?f64 = null,
};

pub const PngEncodeOptions = struct {
    compression_type: ?u32 = null,
    filter_type: ?u32 = null,
};

// --- Transformer ----------------------------------------------------------------------

pub const Transformer = struct {
    _source: *pipeline.Source,
    _args: pipeline.Args,

    pub fn init(env: napi.Env, input: napi.TypedArray(u8)) !Transformer {
        return tracked(env, try pipeline.Source.fromBytes(input.data));
    }

    pub fn deinit(self: *Transformer, env: napi.Env) void {
        const s = self._source;
        if (s.tracked) {
            extmem.shrink(env, s.reported);
            s.reported = 0;
            s.tracked = false;
        }
        self._args.deinit();
        s.release();
    }

    /// A new `Transformer` of `source`, whose bytes it reports.
    fn tracked(env: napi.Env, source: *pipeline.Source) Transformer {
        var t: Transformer = .{ ._source = source, ._args = .{} };
        source.tracked = true;
        t.account(env);
        return t;
    }

    /// Reports the bytes it holds now (extmem.zig): its source, decoded or
    /// not, and its overlays. Results report what their work decoded.
    fn account(self: *Transformer, env: napi.Env) void {
        const s = self._source;
        const now = s.held() +| self._args.overlayBytes();
        if (now > s.reported) extmem.grow(env, now - s.reported) else extmem.shrink(env, s.reported - now);
        s.reported = now;
    }

    /// Support CSS3 color, e.g. rgba(255, 255, 255, .8)
    pub fn from_svg(env: napi.Env, arena: Allocator, input: napi.Value, background: ?napi.Value) napi.Error!Transformer {
        const data = try svgInput(env, arena, input);
        var bg: ?[]const u8 = null;
        if (background) |b| switch (try b.typeOf()) {
            .undefined, .null => {},
            .string => bg = try b.as([]const u8, arena),
            else => return throwStringExpected(env, arena, b),
        };
        var failure: Failure = .{};
        var img = svg.render(data, bg, &failure) catch return throwFailure(env, &failure);
        const source = pipeline.Source.fromImageAs(img, .svg) catch {
            img.deinit();
            return error.OutOfMemory;
        };
        return tracked(env, source);
    }

    pub fn from_rgba_pixels(env: napi.Env, input: napi.TypedArray(u8), width: u32, height: u32) napi.Error!Transformer {
        const expected = @as(u64, width) * height * 4;
        if (expected != input.data.len) return throwFormatted(env, "Input buffer is not matched the width and height", .{});
        var img = image.Image.init(width, height, .Rgba8) catch return error.OutOfMemory;
        @memcpy(img.data, input.data);
        const source = pipeline.Source.fromImage(img) catch {
            img.deinit();
            return error.OutOfMemory;
        };
        return tracked(env, source);
    }

    pub fn metadata(self: *Transformer, with_exif: ?bool, signal: ?napi.AbortSignal) napi.Async(MetadataResult) {
        const job = Job.init(self) catch return napi.Async(MetadataResult).spawn(failedMetadataWork, .{Failure.outOfMemory()});
        return napi.Async(MetadataResult).spawn(metadataWork, .{ job, with_exif orelse false }).cancelOn(signal);
    }

    pub fn metadata_sync(self: *Transformer, arena: Allocator, with_exif: ?bool) MetadataResult {
        var failure: Failure = .{};
        const out = pipeline.metadata(arena, self._source, &self._args, with_exif orelse false, &failure) catch
            return .{ .failure = failure, .ledger = .of(self._source, &self._args) };
        return .{ .out = out, .ledger = .of(self._source, &self._args) };
    }

    /// Rotate with exif orientation
    /// If the orientation param is not null,
    /// the new orientation value will override the exif orientation value
    pub fn rotate(self: *Transformer, env: napi.Env, orientation: ?u32) napi.Error!*Transformer {
        if (orientation) |o| if (o < 1 or o > 8) return throwFormatted(env, "value `{d}` does not match any variant of enum `Orientation`", .{o});
        self._args.rotate = true;
        self._args.orientation = if (orientation) |o| @intCast(o) else null;
        return self;
    }

    /// Return a grayscale version of this image.
    /// Returns `Luma` images in most cases. However, for `f32` images,
    /// this will return a greyscale `Rgb/Rgba` image instead.
    pub fn grayscale(self: *Transformer) *Transformer {
        self._args.grayscale = true;
        return self;
    }

    /// Invert the colors of this image.
    pub fn invert(self: *Transformer) *Transformer {
        self._args.invert = true;
        return self;
    }

    /// Resize this image using the specified filter algorithm.
    /// The image is scaled to the maximum possible size that fits
    /// within the bounds specified by `width` and `height`.
    pub fn resize(self: *Transformer, env: napi.Env, arena: Allocator, width_or_options: napi.Value, height: ?u32, filter: ?u32, fit: ?u32) napi.Error!*Transformer {
        var o: ResizeOptions = undefined;
        if (try width_or_options.typeOf() == .number) {
            o = .{ .width = try width_or_options.as(u32, arena), .height = height, .filter = filter, .fit = fit };
        } else {
            o = try width_or_options.as(ResizeOptions, arena);
        }
        self._args.resize = .{
            .width = o.width,
            .height = o.height,
            .filter = try enumArg(resize_mod.Filter, env, "ResizeFilterType", o.filter) orelse .Lanczos3,
            .fit = try enumArg(resize_mod.Fit, env, "ResizeFit", o.fit) orelse .Cover,
        };
        return self;
    }

    /// Resize this image using the specified filter algorithm.
    /// The image is scaled to the maximum possible size that fits
    /// within the bounds specified by `width` and `height`.
    ///
    /// This is using faster SIMD based resize implementation
    /// the resize filter is different from `resize` method
    pub fn fast_resize(self: *Transformer, env: napi.Env, options: FastResizeOptions) napi.Error!*Transformer {
        self._args.fast_resize = .{
            .width = options.width,
            .height = options.height,
            .filter = try enumArg(resize_mod.FastFilter, env, "FastResizeFilter", options.filter) orelse .Lanczos3,
            .fit = try enumArg(resize_mod.Fit, env, "ResizeFit", options.fit) orelse .Cover,
        };
        return self;
    }

    /// Performs a Gaussian blur on this image.
    /// `sigma` is a measure of how much to blur by.
    pub fn blur(self: *Transformer, sigma: f64) *Transformer {
        self._args.blur = @floatCast(sigma);
        return self;
    }

    /// Performs an unsharpen mask on this image.
    /// `sigma` is the amount to blur the image by.
    /// `threshold` is a control of how much to sharpen.
    pub fn unsharpen(self: *Transformer, sigma: f64, threshold: i32) *Transformer {
        self._args.unsharpen = .{ .sigma = @floatCast(sigma), .threshold = threshold };
        return self;
    }

    /// Filters this image with the specified 3x3 kernel. Error will thrown if the kernel length is not 9.
    pub fn filter3x3(self: *Transformer, env: napi.Env, kernel: []const f64) napi.Error!*Transformer {
        if (kernel.len != 9) return throwFormatted(env, "filter must be 3 x 3", .{});
        var k: [9]f32 = undefined;
        for (kernel, &k) |s, *d| d.* = @floatCast(s);
        self._args.filter3x3 = k;
        return self;
    }

    /// Adjust the contrast of this image.
    /// `contrast` is the amount to adjust the contrast by.
    /// Negative values decrease the contrast and positive values increase the contrast.
    pub fn adjust_contrast(self: *Transformer, contrast: f64) *Transformer {
        self._args.contrast = @floatCast(contrast);
        return self;
    }

    /// Brighten the pixels of this image.
    /// `brightness` is the amount to brighten each pixel by.
    /// Negative values decrease the brightness and positive values increase it.
    pub fn brighten(self: *Transformer, brightness: i32) *Transformer {
        self._args.brightness = brightness;
        return self;
    }

    /// Hue rotate the supplied image.
    /// `value` is the degrees to rotate each pixel by.
    /// 0 and 360 do nothing, the rest rotates by the given degree value.
    /// just like the css webkit filter hue-rotate(180)
    pub fn huerotate(self: *Transformer, hue: i32) *Transformer {
        self._args.huerotate = hue;
        return self;
    }

    /// Multiply the image's alpha channel by `factor` (0.0..=1.0).
    pub fn opacity(self: *Transformer, factor: f64) *Transformer {
        self._args.opacity = @floatCast(factor);
        return self;
    }

    /// Crop a cut-out of this image delimited by the bounding rectangle.
    pub fn crop(self: *Transformer, x: u32, y: u32, width: u32, height: u32) *Transformer {
        self._args.crop = .{ x, y, width, height };
        return self;
    }

    /// Overlay an image at a given coordinate (x, y)
    pub fn overlay(self: *Transformer, env: napi.Env, on_top: napi.TypedArray(u8), x: i64, y: i64) !*Transformer {
        const source = try pipeline.Source.fromBytes(on_top.data);
        errdefer source.release();
        try self._args.pushOverlay(.{ .source = source, .left = x, .top = y, .has_offset = true, .gravity = .Center, .blend = .Over, .tile = false, .opacity = 1, .simple_overlay = true });
        self.account(env);
        return self;
    }

    /// Composite `onTop` over this image with a blend mode, gravity or
    /// offset, opacity and tiling (like sharp's `composite`).
    pub fn composite(self: *Transformer, env: napi.Env, on_top: napi.TypedArray(u8), options: ?CompositeOptions) napi.Error!*Transformer {
        const o = options orelse CompositeOptions{};
        const has_offset = if (o.left != null and o.top != null)
            true
        else if (o.left == null and o.top == null)
            false
        else
            return throwFormatted(env, "composite: `left` and `top` must be provided together", .{});
        const gravity = try enumArg(ops.Gravity, env, "Gravity", o.gravity) orelse .Center;
        const blend = try enumArg(ops.BlendMode, env, "BlendMode", o.blend) orelse .Over;
        const op: f32 = @floatCast(o.opacity orelse 1.0);
        const source = pipeline.Source.fromBytes(on_top.data) catch return error.OutOfMemory;
        errdefer source.release();
        self._args.pushOverlay(.{
            .source = source,
            .left = o.left orelse 0,
            .top = o.top orelse 0,
            .has_offset = has_offset,
            .gravity = gravity,
            .blend = blend,
            .tile = o.tile orelse false,
            .opacity = if (std.math.isFinite(op)) std.math.clamp(op, 0, 1) else 1,
            .simple_overlay = false,
        }) catch return error.OutOfMemory;
        self.account(env);
        return self;
    }

    /// Return this image's pixels as a native endian byte slice.
    pub fn raw_pixels(self: *Transformer, signal: ?napi.AbortSignal) napi.Async(EncodeResult) {
        return spawnEncode(self, .raw, signal);
    }

    /// Return this image's pixels as a native endian byte slice.
    pub fn raw_pixels_sync(self: *Transformer) EncodeResult {
        return runEncode(self, .raw);
    }

    /// The quality factor `quality_factor` ranges from 0 to 100 and controls the loss and quality during compression.
    /// The value 0 corresponds to low quality and small output sizes, whereas 100 is the highest quality and largest output size.
    /// https://developers.google.com/speed/webp/docs/api#simple_encoding_api
    /// Default is 90
    pub fn webp(self: *Transformer, quality_factor: ?u32, signal: ?napi.AbortSignal) napi.Async(EncodeResult) {
        return spawnEncode(self, .{ .webp = quality_factor orelse 90 }, signal);
    }

    pub fn webp_sync(self: *Transformer, quality_factor: ?u32) EncodeResult {
        return runEncode(self, .{ .webp = quality_factor orelse 90 });
    }

    pub fn webp_lossless(self: *Transformer, signal: ?napi.AbortSignal) napi.Async(EncodeResult) {
        return spawnEncode(self, .webp_lossless, signal);
    }

    pub fn webp_lossless_sync(self: *Transformer) EncodeResult {
        return runEncode(self, .webp_lossless);
    }

    pub fn avif(self: *Transformer, env: napi.Env, options: ?AvifConfig, signal: ?napi.AbortSignal) napi.Error!napi.Async(EncodeResult) {
        return spawnEncode(self, try avifOptions(env, options), signal);
    }

    pub fn avif_sync(self: *Transformer, env: napi.Env, options: ?AvifConfig) napi.Error!EncodeResult {
        return runEncode(self, try avifOptions(env, options));
    }

    /// Encode to HEIC via the OS-native HEVC encoder — Apple ImageIO on macOS, the Windows Imaging
    /// Component on Windows. Rejected on other platforms.
    pub fn heic(self: *Transformer, options: ?HeicConfig, signal: ?napi.AbortSignal) napi.Async(EncodeResult) {
        return spawnEncode(self, heicOptions(options), signal);
    }

    pub fn heic_sync(self: *Transformer, options: ?HeicConfig) EncodeResult {
        return runEncode(self, heicOptions(options));
    }

    pub fn png(self: *Transformer, env: napi.Env, options: ?PngEncodeOptions, signal: ?napi.AbortSignal) napi.Error!napi.Async(EncodeResult) {
        return spawnEncode(self, try pngOptions(env, options), signal);
    }

    pub fn png_sync(self: *Transformer, env: napi.Env, options: ?PngEncodeOptions) napi.Error!EncodeResult {
        return runEncode(self, try pngOptions(env, options));
    }

    /// default `quality` is 90
    pub fn jpeg(self: *Transformer, quality: ?u32, signal: ?napi.AbortSignal) napi.Async(EncodeResult) {
        return spawnEncode(self, .{ .jpeg = quality orelse 90 }, signal);
    }

    /// default `quality` is 90
    pub fn jpeg_sync(self: *Transformer, quality: ?u32) EncodeResult {
        return runEncode(self, .{ .jpeg = quality orelse 90 });
    }

    pub fn bmp(self: *Transformer, signal: ?napi.AbortSignal) napi.Async(EncodeResult) {
        return spawnEncode(self, .{ .image_rs = .bmp }, signal);
    }

    pub fn bmp_sync(self: *Transformer) EncodeResult {
        return runEncode(self, .{ .image_rs = .bmp });
    }

    pub fn ico(self: *Transformer, signal: ?napi.AbortSignal) napi.Async(EncodeResult) {
        return spawnEncode(self, .{ .image_rs = .ico }, signal);
    }

    pub fn ico_sync(self: *Transformer) EncodeResult {
        return runEncode(self, .{ .image_rs = .ico });
    }

    pub fn tiff(self: *Transformer, signal: ?napi.AbortSignal) napi.Async(EncodeResult) {
        return spawnEncode(self, .{ .image_rs = .tiff }, signal);
    }

    pub fn tiff_sync(self: *Transformer) EncodeResult {
        return runEncode(self, .{ .image_rs = .tiff });
    }

    pub fn pnm(self: *Transformer, signal: ?napi.AbortSignal) napi.Async(EncodeResult) {
        return spawnEncode(self, .{ .image_rs = .pnm }, signal);
    }

    pub fn pnm_sync(self: *Transformer) EncodeResult {
        return runEncode(self, .{ .image_rs = .pnm });
    }

    pub fn tga(self: *Transformer, signal: ?napi.AbortSignal) napi.Async(EncodeResult) {
        return spawnEncode(self, .{ .image_rs = .tga }, signal);
    }

    pub fn tga_sync(self: *Transformer) EncodeResult {
        return runEncode(self, .{ .image_rs = .tga });
    }

    pub fn farbfeld(self: *Transformer, signal: ?napi.AbortSignal) napi.Async(EncodeResult) {
        return spawnEncode(self, .{ .image_rs = .farbfeld }, signal);
    }

    pub fn farbfeld_sync(self: *Transformer) EncodeResult {
        return runEncode(self, .{ .image_rs = .farbfeld });
    }
};

/// Upstream `AvifConfig`.
pub const AvifConfig = struct {
    /// 0-100 scale, 100 is lossless
    quality: ?u32 = null,
    /// 0-100 scale
    alpha_quality: ?u32 = null,
    /// rav1e preset 1 (slow) 10 (fast but crappy), default is 4
    speed: ?u32 = null,
    /// How many threads should be used (0 = match core count)
    threads: ?u32 = null,
    /// set to '4:2:0' to use chroma subsampling, default '4:4:4'
    chroma_subsampling: ?u32 = null,
};

fn avifOptions(env: napi.Env, options: ?AvifConfig) napi.Error!pipeline.EncodeOptions {
    const o = options orelse AvifConfig{};
    return .{ .avif = .{
        .quality = o.quality orelse 80,
        .alpha_quality = o.alpha_quality orelse 90,
        .speed = o.speed orelse 5,
        .threads = o.threads,
        .subsampling = try enumArg(avif_mod.Subsampling, env, "ChromaSubsampling", o.chroma_subsampling) orelse .Yuv444,
    } };
}

/// Upstream `HeicConfig`.
pub const HeicConfig = struct {
    /// Lossy quality 0-100 (default 80).
    quality: ?u32 = null,
    /// Output bit depth, 8 or 10.
    bit_depth: ?u32 = null,
};

fn heicOptions(options: ?HeicConfig) pipeline.EncodeOptions {
    const o = options orelse HeicConfig{};
    // Upstream's `bit_depth` is an `Option<u8>`: napi-rs truncates.
    return .{ .heic = .{ .quality = o.quality, .bit_depth = if (o.bit_depth) |d| @as(u8, @truncate(d)) else null } };
}

const PngCompression = enum(u32) { Default = 0, Fast = 1, Best = 2 };
const PngFilter = enum(u32) { NoFilter = 0, Sub = 1, Up = 2, Avg = 3, Paeth = 4, Adaptive = 5 };

fn pngOptions(env: napi.Env, options: ?PngEncodeOptions) napi.Error!pipeline.EncodeOptions {
    const o = options orelse PngEncodeOptions{};
    const c = try enumArg(PngCompression, env, "CompressionType", o.compression_type) orelse .Default;
    const f = try enumArg(PngFilter, env, "FilterType", o.filter_type) orelse .NoFilter;
    return .{ .png = .{
        .compression = switch (c) {
            .Default => .default,
            .Fast => .fast,
            .Best => .best,
        },
        .filter = switch (f) {
            .NoFilter => .none,
            .Sub => .sub,
            .Up => .up,
            .Avg => .avg,
            .Paeth => .paeth,
            .Adaptive => .adaptive,
        },
    } };
}

// --- top-level functions --------------------------------------------

pub const PNGLosslessOptions = struct {
    fix_errors: ?bool = null,
    force: ?bool = null,
    filter: ?[]const u32 = null,
    bit_depth_reduction: ?bool = null,
    color_type_reduction: ?bool = null,
    palette_reduction: ?bool = null,
    grayscale_reduction: ?bool = null,
    idat_recoding: ?bool = null,
    strip: ?bool = null,
};

const RowFilter = enum(u32) { None = 0, Sub = 1, Up = 2, Average = 3, Paeth = 4 };

fn losslessOptions(env: napi.Env, options: ?PNGLosslessOptions) napi.Error!oxipng.Options {
    const o = options orelse PNGLosslessOptions{};
    var filters = oxipng.FilterSet.basic;
    if (o.filter) |list| {
        filters = .{};
        for (list) |v| filters = filters.with(@enumFromInt(@intFromEnum((try enumArg(RowFilter, env, "PngRowFilter", v)).?)));
    }
    return .{
        .fix_errors = o.fix_errors orelse false,
        .force = o.force orelse false,
        .filters = filters,
        .bit_depth_reduction = o.bit_depth_reduction orelse true,
        .color_type_reduction = o.color_type_reduction orelse true,
        .palette_reduction = o.palette_reduction orelse true,
        .grayscale_reduction = o.grayscale_reduction orelse true,
        .idat_recoding = o.idat_recoding orelse true,
        .strip = if (o.strip) |s| (if (s) .all else .none) else .safe,
    };
}

/// A copy of a top-level function's input, owned by its task.
const InputJob = struct {
    data: []u8,

    pub const napi_task_owned = true;

    fn init(input: []const u8) ?InputJob {
        return .{ .data = gpa.dupe(u8, input) catch return null };
    }

    pub fn deinit(self: *InputJob) void {
        gpa.free(self.data);
    }
};

fn losslessRun(input: []const u8, opts: oxipng.Options) EncodeResult {
    var msg: codecs.Message = .{};
    const out = oxipng.optimize(input, opts, &msg) catch |err| return .fail(switch (err) {
        error.OutOfMemory => Failure.outOfMemory(),
        error.OptimizeFailed => Failure.init(.InvalidArg, "Optimize failed {s}", .{msg.slice()}),
    });
    return .{ .data = out };
}

fn losslessWork(job: InputJob, opts: oxipng.Options) EncodeResult {
    return losslessRun(job.data, opts);
}

pub fn lossless_compress_png(env: napi.Env, input: napi.TypedArray(u8), options: ?PNGLosslessOptions, signal: ?napi.AbortSignal) napi.Error!napi.Async(EncodeResult) {
    const opts = try losslessOptions(env, options);
    const job = InputJob.init(input.data) orelse return spawnFailure(Failure.outOfMemory(), signal);
    return napi.Async(EncodeResult).spawn(losslessWork, .{ job, opts }).cancelOn(signal);
}

pub fn lossless_compress_png_sync(env: napi.Env, input: napi.TypedArray(u8), options: ?PNGLosslessOptions) napi.Error!EncodeResult {
    return losslessRun(input.data, try losslessOptions(env, options));
}

pub const JpegCompressOptions = struct {
    quality: ?u32 = null,
    optimize_scans: ?bool = null,
};

fn jpegCompressOptions(options: ?JpegCompressOptions) optimize.JpegOptions {
    const o = options orelse JpegCompressOptions{};
    return .{ .quality = o.quality orelse 100, .optimize_scans = o.optimize_scans orelse true };
}

fn compressJpegRun(input: []const u8, opts: optimize.JpegOptions) EncodeResult {
    var failure: Failure = .{};
    const out = optimize.compressJpeg(input, opts, &failure) catch return .fail(failure);
    return .{ .data = out };
}

fn compressJpegWork(job: InputJob, opts: optimize.JpegOptions) EncodeResult {
    return compressJpegRun(job.data, opts);
}

pub fn compress_jpeg(input: napi.TypedArray(u8), options: ?JpegCompressOptions, signal: ?napi.AbortSignal) napi.Async(EncodeResult) {
    const job = InputJob.init(input.data) orelse return spawnFailure(Failure.outOfMemory(), signal);
    return napi.Async(EncodeResult).spawn(compressJpegWork, .{ job, jpegCompressOptions(options) }).cancelOn(signal);
}

pub fn compress_jpeg_sync(input: napi.TypedArray(u8), options: ?JpegCompressOptions) EncodeResult {
    return compressJpegRun(input.data, jpegCompressOptions(options));
}

pub const PngQuantOptions = optimize.QuantOptions;

fn pngQuantizeRun(input: []const u8, opts: PngQuantOptions) EncodeResult {
    var failure: Failure = .{};
    const out = optimize.pngQuantize(input, opts, &failure) catch return .fail(failure);
    return .{ .data = out };
}

fn pngQuantizeWork(job: InputJob, opts: PngQuantOptions) EncodeResult {
    return pngQuantizeRun(job.data, opts);
}

pub fn png_quantize(input: napi.TypedArray(u8), options: ?PngQuantOptions, signal: ?napi.AbortSignal) napi.Async(EncodeResult) {
    const job = InputJob.init(input.data) orelse return spawnFailure(Failure.outOfMemory(), signal);
    return napi.Async(EncodeResult).spawn(pngQuantizeWork, .{ job, options orelse PngQuantOptions{} }).cancelOn(signal);
}

pub fn png_quantize_sync(input: napi.TypedArray(u8), options: ?PngQuantOptions) EncodeResult {
    return pngQuantizeRun(input.data, options orelse PngQuantOptions{});
}
