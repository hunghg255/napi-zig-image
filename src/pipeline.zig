//! The work behind a `Transformer`: the shared, lazily decoded source
//! image, the staged transform arguments, and the metadata / encode steps
//! that run (on the JS thread for `*Sync`, on the thread pool otherwise).
//! Ordering, caching and error messages follow upstream's `transformer.rs`.

const std = @import("std");
const image = @import("image.zig");
const codecs = @import("codecs.zig");
const png = @import("png.zig");
const exif = @import("exif.zig");
const ops = @import("ops.zig");
const resize = @import("resize.zig");
const avif = @import("avif.zig");
const formats = @import("formats.zig");
const jxl = @import("jxl.zig");
const heic = @import("heic.zig");

const Image = image.Image;
const ColorType = image.ColorType;
const Format = codecs.Format;
const Allocator = std.mem.Allocator;
const gpa = codecs.malloc_allocator;
const io = std.Io.Threaded.global_single_threaded.io();

// --- errors ---------------------------------------------------------------------

/// napi-rs `Status` names, which upstream's errors carry as `err.code`.
pub const Code = enum { InvalidArg, GenericFailure };

pub const Failure = struct {
    code: Code = .GenericFailure,
    buf: [320]u8 = undefined,
    len: usize = 0,

    pub fn init(code: Code, comptime fmt: []const u8, args: anytype) Failure {
        var f: Failure = .{ .code = code };
        // Keep one byte for the terminating zero napi wants.
        const written: []const u8 = std.fmt.bufPrint(f.buf[0 .. f.buf.len - 1], fmt, args) catch f.buf[0 .. f.buf.len - 1];
        f.len = written.len;
        return f;
    }

    pub fn message(self: *Failure) [:0]const u8 {
        self.buf[self.len] = 0;
        return self.buf[0..self.len :0];
    }

    pub fn outOfMemory() Failure {
        return init(.GenericFailure, "Out of memory", .{});
    }
};

fn notImplemented(comptime what: []const u8) Failure {
    return Failure.init(.GenericFailure, what ++ " is not implemented yet in napi-zig-image", .{});
}

// --- the source image -----------------------------------------------------------

/// image-rs `ImageFormat` Debug names, as in upstream's error messages.
fn debugName(f: Format) []const u8 {
    return switch (f) {
        .png => "Png",
        .jpeg => "Jpeg",
        .gif => "Gif",
        .webp => "WebP",
        .pnm => "Pnm",
        .tiff => "Tiff",
        .tga => "Tga",
        .dds => "Dds",
        .bmp => "Bmp",
        .ico => "Ico",
        .hdr => "Hdr",
        .openexr => "OpenExr",
        .farbfeld => "Farbfeld",
        .avif => "Avif",
        .qoi => "Qoi",
        .heic => "Heic",
        .jxl => "Jxl",
        .svg => "Svg",
    };
}

/// What a decode produced, as upstream's `ImageMetaData`.
pub const Meta = struct {
    image: *const Image,
    format: Format,
    exif: []const exif.Entry,
    orientation: ?u16,
};

/// The input bytes and their decode, shared (reference counted) by a
/// `Transformer` and every task started from it. Decoded once, on first
/// use; the decoded pixels are never modified afterwards.
pub const Source = struct {
    refs: std.atomic.Value(u32) = .init(1),
    bytes: []u8,
    mutex: std.Io.Mutex = .init,
    decoded: ?Image = null,
    format: Format = .png,
    failure: ?Failure = null,
    exif_parsed: bool = false,
    exif_arena: std.heap.ArenaAllocator = .init(gpa),
    exif: []const exif.Entry = &.{},
    orientation: ?u16 = null,
    /// The EXIF of a JPEG or TIFF, parsed with the decode (the input bytes
    /// are freed then) and reported once `with_exif` is asked for.
    pending_exif: []const exif.Entry = &.{},
    pending_orientation: ?u16 = null,
    /// The memory it holds (input and decoded pixels, as
    /// `codecs.heapCost`), for the engine's accounting (extmem.zig); kept
    /// up to date by whichever thread changes them.
    footprint: std.atomic.Value(usize) = .init(0),
    /// JS thread only: how many bytes the engine was told the
    /// `Transformer` whose source this is holds (its overlays included),
    /// and whether that `Transformer` is still alive (see extmem.zig).
    reported: usize = 0,
    tracked: bool = false,

    /// Copies `bytes`: the JS buffer may change or go away.
    pub fn fromBytes(bytes: []const u8) !*Source {
        const self = try gpa.create(Source);
        errdefer gpa.destroy(self);
        self.* = .{ .bytes = try gpa.dupe(u8, bytes), .footprint = .init(codecs.heapCost(bytes.len)) };
        return self;
    }

    /// An already decoded RGBA8 image (`fromRgbaPixels`): format "png",
    /// EXIF considered parsed.
    pub fn fromImage(img: Image) !*Source {
        return fromImageAs(img, .png);
    }

    /// An already decoded image reported as `format` (`fromSvg`: "svg").
    pub fn fromImageAs(img: Image, format: Format) !*Source {
        const self = try gpa.create(Source);
        self.* = .{ .bytes = &.{}, .decoded = img, .format = format, .exif_parsed = true, .footprint = .init(codecs.heapCost(img.data.len)) };
        return self;
    }

    pub fn retain(self: *Source) *Source {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *Source) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.decoded) |*d| d.deinit();
        if (self.bytes.len > 0) gpa.free(self.bytes);
        self.exif_arena.deinit();
        gpa.destroy(self);
    }

    /// Upstream `ThreadsafeDynamicImage::get`: decodes on first use, and
    /// parses EXIF the first time `with_exif` is asked for.
    pub fn get(self: *Source, with_exif: bool, failure: *Failure) error{Failed}!Meta {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.decoded == null) {
            if (self.failure) |f| {
                failure.* = f;
                return error.Failed;
            }
            self.decode() catch |err| {
                if (err == error.OutOfMemory) self.failure = Failure.outOfMemory();
                // (Upstream retries on the next call; the result is the same.)
                failure.* = self.failure.?;
                return error.Failed;
            };
        }
        if (with_exif and !self.exif_parsed) {
            if (self.format == .jpeg or self.format == .tiff) {
                self.exif = self.pending_exif;
                self.orientation = self.pending_orientation;
            }
            self.exif_parsed = true;
        }
        return .{ .image = &self.decoded.?, .format = self.format, .exif = self.exif, .orientation = self.orientation };
    }

    fn fail(self: *Source, f: Failure) error{Failed} {
        self.failure = f;
        return error.Failed;
    }

    fn decode(self: *Source) error{ Failed, OutOfMemory }!void {
        const fmt = codecs.guessFormat(self.bytes) orelse
            return self.fail(.init(.InvalidArg, "Guess format from input image failed The image format could not be determined", .{}));
        self.format = fmt;
        var msg: codecs.Message = .{};
        const img: Image = switch (fmt) {
            .png => png.decode(self.bytes, &msg) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ImageTooLarge => return self.fail(.init(.InvalidArg, "Decode image failed The image is too large", .{})),
                error.DecodeFailed => return self.fail(.init(.InvalidArg, "Decode image failed {s}", .{msg.slice()})),
            },
            .jpeg => codecs.jpegDecode(self.bytes, &msg) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.DecodeFailed => return self.fail(.init(.InvalidArg, "Decode image failed Format error decoding Jpeg: {s}", .{msg.slice()})),
            },
            .webp => codecs.webpDecode(self.bytes) catch
                return self.fail(.init(.InvalidArg, "Decode image failed Format error decoding WebP: invalid or unsupported WebP data", .{})),
            .avif => blk: {
                var code: c_int = 0;
                break :blk avif.decode(self.bytes, &code) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Avif => return self.fail(.init(.InvalidArg, "Decode avif image failed libavif error: {d}", .{code})),
                };
            },
            .heic => blk: {
                var hf: heic.Failure = .{};
                const d = heic.decode(self.bytes, &hf) catch
                    return self.fail(.init(if (hf.invalid_arg) .InvalidArg else .GenericFailure, "{s}", .{hf.slice()}));
                // ImageIO's orientation (not applied), kept whatever `with_exif` is.
                self.orientation = d.orientation;
                break :blk d.image;
            },
            .jxl => jxl.decode(self.bytes, &msg) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.DecodeFailed => return self.fail(.init(.InvalidArg, "Decode jxl image failed: {s}", .{msg.slice()})),
            },
            // Not among upstream's image-rs features (nor ported here).
            .gif, .openexr, .farbfeld, .qoi, .svg, .tga => return self.fail(.init(.InvalidArg, "Decode image failed The image format {s} is not supported", .{debugName(fmt)})),
            .tiff, .bmp, .ico, .pnm, .dds, .hdr => formats.decode(fmt, self.bytes, &msg) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.DecodeFailed => return self.fail(.init(.InvalidArg, "Decode image failed {s}", .{msg.slice()})),
            },
        };
        self.decoded = img;
        if (!self.exif_parsed and (fmt == .jpeg or fmt == .tiff)) {
            if (exif.parse(self.exif_arena.allocator(), self.bytes) catch null) |e| {
                self.pending_exif = e.entries;
                self.pending_orientation = e.orientation;
            }
        }
        // Nothing reads the input after this. Freeing it now, rather than
        // with the Transformer (whose finalizer can run much later), lets
        // the next allocations reuse its pages instead of faulting in new
        // ones: for a large uncompressed file that is a good part of the
        // decode time.
        gpa.free(self.bytes);
        self.bytes = &.{};
        self.footprint.store(codecs.heapCost(img.data.len), .release);
    }

    /// The memory held, as of the last decode.
    pub fn held(self: *const Source) usize {
        return self.footprint.load(.acquire);
    }
};

// --- staged transforms ------------------------------------------------------------

pub const ResizeOptions = struct {
    width: u32,
    height: ?u32 = null,
    filter: resize.Filter = .Lanczos3,
    fit: resize.Fit = .Cover,
};

/// One `overlay()` / `composite()` call (upstream `CompositeItem`).
pub const Item = struct {
    source: *Source,
    left: i64,
    top: i64,
    has_offset: bool,
    gravity: ops.Gravity,
    blend: ops.BlendMode,
    tile: bool,
    opacity: f32,
    simple_overlay: bool,
};

/// Upstream `ImageTransformArgs`. Owns references to the overlay sources.
pub const Args = struct {
    grayscale: bool = false,
    invert: bool = false,
    rotate: bool = false,
    resize: ?ResizeOptions = null,
    fast_resize: ?resize.FastOptions = null,
    contrast: ?f32 = null,
    blur: ?f32 = null,
    unsharpen: ?struct { sigma: f32, threshold: i32 } = null,
    filter3x3: ?[9]f32 = null,
    brightness: ?i32 = null,
    huerotate: ?i32 = null,
    orientation: ?u16 = null,
    crop: ?[4]u32 = null,
    opacity: ?f32 = null,
    overlay: std.ArrayList(Item) = .empty,

    pub fn clone(self: *const Args) !Args {
        var out = self.*;
        out.overlay = .empty;
        try out.overlay.ensureTotalCapacityPrecise(gpa, self.overlay.items.len);
        for (self.overlay.items) |item| {
            var copy = item;
            copy.source = item.source.retain();
            out.overlay.appendAssumeCapacity(copy);
        }
        return out;
    }

    pub fn deinit(self: *Args) void {
        for (self.overlay.items) |item| item.source.release();
        self.overlay.deinit(gpa);
    }

    /// The memory the overlay sources hold.
    pub fn overlayBytes(self: *const Args) usize {
        var n: usize = 0;
        for (self.overlay.items) |item| n +|= item.source.held();
        return n;
    }

    pub fn pushOverlay(self: *Args, item: Item) !void {
        try self.overlay.append(gpa, item);
    }

    fn changesDimensionsOrColor(self: *const Args) bool {
        return self.rotate or self.orientation != null or self.resize != null or self.fast_resize != null or
            self.grayscale or self.crop != null or self.opacity != null;
    }

    fn isNoop(self: *const Args) bool {
        return !self.changesDimensionsOrColor() and !self.invert and self.contrast == null and self.blur == null and
            self.unsharpen == null and self.filter3x3 == null and self.brightness == null and
            self.huerotate == null and self.overlay.items.len == 0;
    }
};

const ApplyError = error{ OutOfMemory, ImageTooLarge, Failed };

/// The image the transforms work on: the decoded source itself until a
/// transform makes a new image (most do) or one that works in place asks
/// for a copy, so that the source is not copied for nothing.
const Work = struct {
    img: Image,
    owned: bool = false,

    /// Replaces the image with `new` (a fresh one), freeing an owned one.
    fn set(self: *Work, new: Image) void {
        if (self.owned) self.img.deinit();
        self.img = new;
        self.owned = true;
    }

    /// The image, to modify in place: copied first if it is the source.
    fn mut(self: *Work) error{ OutOfMemory, ImageTooLarge }!*Image {
        if (!self.owned) {
            self.img = try self.img.clone();
            self.owned = true;
        }
        return &self.img;
    }

    fn deinit(self: *Work) void {
        if (self.owned) self.img.deinit();
    }
};

/// Upstream `apply_transforms` (everything but the overlays).
fn applyTransforms(w: *Work, args: *const Args, base_orientation: ?u16, for_encode: bool, failure: *Failure) ApplyError!void {
    if (args.rotate or args.orientation != null) {
        if (args.orientation orelse base_orientation) |o| {
            switch (o) {
                1 => {},
                2 => w.set(try ops.transform(w.img, .flip_h)),
                3 => w.set(try ops.transform(w.img, .rotate180)),
                4 => w.set(try ops.transform(w.img, .flip_v)),
                5 => {
                    w.set(try ops.transform(w.img, .flip_h));
                    w.set(try ops.transform(w.img, .rotate270));
                },
                6 => w.set(try ops.transform(w.img, .rotate90)),
                7 => {
                    w.set(try ops.transform(w.img, .flip_v));
                    w.set(try ops.transform(w.img, .rotate270));
                },
                8 => w.set(try ops.transform(w.img, .rotate270)),
                else => {
                    failure.* = .init(.InvalidArg, "Invalid orientation {d}", .{o});
                    return error.Failed;
                },
            }
        }
    }
    const raw_w = w.img.width;
    const raw_h = w.img.height;
    if (args.resize) |r| {
        const h = r.height orelse resize.defaultHeight(r.width, raw_w, raw_h);
        w.set(try resize.resize(gpa, w.img, r.width, h, r.filter, r.fit));
    }
    if (args.fast_resize) |r| w.set(try resize.fastResize(gpa, w.img, r));
    if (args.grayscale) w.set(try ops.grayscale(w.img));
    if (for_encode) {
        if (args.invert) ops.invert(try w.mut());
        if (args.contrast) |c| ops.contrast(try w.mut(), c);
        if (args.blur) |s| w.set(ops.blur(gpa, w.img, s) catch |err| switch (err) {
            // image-rs panics on a non-finite or negative sigma; report it.
            error.InvalidSigma => {
                failure.* = .init(.InvalidArg, "blur: sigma must be a finite number >= 0, got {d}", .{s});
                return error.Failed;
            },
            else => |e| return e,
        });
        if (args.unsharpen) |u| w.set(ops.unsharpen(gpa, w.img, u.sigma, u.threshold) catch |err| switch (err) {
            error.InvalidSigma => {
                failure.* = .init(.InvalidArg, "unsharpen: sigma must be a finite number > 0, got {d}", .{u.sigma});
                return error.Failed;
            },
            else => |e| return e,
        });
        if (args.filter3x3) |k| w.set(try ops.filter3x3(w.img, k));
        if (args.brightness) |b| ops.brighten(try w.mut(), b);
        if (args.huerotate) |h| ops.huerotate(try w.mut(), h);
    }
    if (args.opacity) |f| w.set(try ops.opacity(w.img, f));
    if (args.crop) |c| w.set(try ops.crop(w.img, c[0], c[1], c[2], c[3]));
}

/// The overlay / composite chain (upstream `EncodeTask::compute`).
fn applyOverlays(img: *Image, args: *const Args, failure: *Failure) ApplyError!void {
    const items = args.overlay.items;
    if (items.len == 0) return;
    const pre_composite = img.color;
    var has_composite = false;
    for (items) |item| has_composite = has_composite or !item.simple_overlay;
    for (items) |item| {
        const top = try item.source.get(true, failure);
        const t = top.image.*;
        if (!item.simple_overlay and (t.width > img.width or t.height > img.height)) {
            failure.* = .init(.InvalidArg, "Image to composite must have same dimensions or smaller", .{});
            return error.Failed;
        }
        const pos = ops.resolvePosition(item.has_offset, item.left, item.top, item.gravity, img.width, img.height, t.width, t.height);
        if (item.simple_overlay and !has_composite) {
            try ops.overlay(img, t, pos[0], pos[1]);
        } else {
            const work_color = ops.workingColor(img.color);
            if (img.color != work_color) img.replace(try image.convert(img.*, work_color));
            var t2 = try image.convert(t, work_color);
            defer t2.deinit();
            ops.compositeInto(img, t2, pos[0], pos[1], item.blend, item.opacity, item.tile);
        }
    }
    if (has_composite) try ops.finalizeComposite(img, pre_composite);
}

// --- metadata ---------------------------------------------------------------------

pub const MetadataOut = struct {
    width: u32,
    height: u32,
    /// Allocated from the caller's arena; empty means none.
    exif: []const exif.Entry,
    orientation: ?u16,
    format: Format,
    color: ColorType,
};

/// Upstream `MetadataTask::compute`. Strings come from `arena`.
pub fn metadata(arena: Allocator, source: *Source, args: *const Args, with_exif: bool, failure: *Failure) error{Failed}!MetadataOut {
    const meta = try source.get(with_exif or args.rotate, failure);
    var width = meta.image.width;
    var height = meta.image.height;
    var color = meta.image.color;
    if (args.changesDimensionsOrColor()) {
        var w: Work = .{ .img = meta.image.* };
        defer w.deinit();
        applyTransforms(&w, args, meta.orientation, false, failure) catch |err| return mapErr(err, failure);
        width = w.img.width;
        height = w.img.height;
        color = w.img.color;
    }
    const rotation_applied = args.rotate or args.orientation != null;
    var out: MetadataOut = .{ .width = width, .height = height, .exif = &.{}, .orientation = null, .format = meta.format, .color = color };
    if (with_exif) {
        out.exif = uniqueEntries(arena, meta.exif, if (rotation_applied) "Orientation" else null) catch return oom(failure);
        if (!rotation_applied) out.orientation = meta.orientation;
    } else if (!rotation_applied and meta.format == .heic) {
        // The decoder's orientation, not EXIF: upstream always reports it.
        out.orientation = meta.orientation;
    }
    return out;
}

/// The entries as upstream's `HashMap` holds them: one per name (the last
/// one wins), minus `drop`.
fn uniqueEntries(arena: Allocator, entries: []const exif.Entry, drop: ?[]const u8) ![]const exif.Entry {
    var out: std.ArrayList(exif.Entry) = .empty;
    outer: for (entries, 0..) |e, i| {
        if (drop) |d| if (std.mem.eql(u8, e.name, d)) continue;
        for (entries[i + 1 ..]) |later| if (std.mem.eql(u8, later.name, e.name)) continue :outer;
        try out.append(arena, .{ .name = try arena.dupe(u8, e.name), .value = try arena.dupe(u8, e.value) });
    }
    return out.items;
}

// --- encode -----------------------------------------------------------------------

pub const EncodeOptions = union(enum) {
    png: struct { compression: png.Compression = .default, filter: png.Filter = .none },
    jpeg: u32,
    webp: u32,
    webp_lossless,
    avif: avif.Config,
    heic: heic.Config,
    /// The formats image-rs' `DynamicImage::write_to` encodes upstream.
    image_rs: formats.Encoder,
    raw,
};

/// Upstream `EncodeTask::compute`: transforms (on a copy of the cached
/// decode), overlays, then the encoder. The result is malloc'd.
pub fn encode(source: *Source, args: *const Args, options: EncodeOptions, failure: *Failure) error{Failed}![]u8 {
    const meta = try source.get(args.rotate, failure);
    var w: Work = .{ .img = meta.image.* };
    defer w.deinit();
    if (!args.isNoop()) {
        applyTransforms(&w, args, meta.orientation, true, failure) catch |err| return mapErr(err, failure);
        if (args.overlay.items.len > 0) {
            const img = w.mut() catch |err| return mapErr(err, failure);
            applyOverlays(img, args, failure) catch |err| return mapErr(err, failure);
        }
    }
    if (options == .raw and w.owned) {
        // The pixels of a transformed image are the result as they are
        // (malloc'd, as the result must be).
        w.owned = false;
        return w.img.data;
    }
    return encodeImage(w.img, options, failure);
}

fn oom(failure: *Failure) error{Failed} {
    failure.* = Failure.outOfMemory();
    return error.Failed;
}

fn fail(failure: *Failure, code: Code, comptime fmt: []const u8, args: anytype) error{Failed} {
    failure.* = Failure.init(code, fmt, args);
    return error.Failed;
}

fn mapErr(err: ApplyError, failure: *Failure) error{Failed} {
    return switch (err) {
        error.Failed => error.Failed,
        error.OutOfMemory => oom(failure),
        error.ImageTooLarge => fail(failure, .GenericFailure, "The image is too large", .{}),
    };
}

fn encodeImage(img: Image, options: EncodeOptions, failure: *Failure) error{Failed}![]u8 {
    switch (options) {
        .raw => return gpa.dupe(u8, img.data) catch oom(failure),
        .png => |o| {
            var msg: codecs.Message = .{};
            return png.encode(img, o.compression, o.filter, &msg) catch |err| switch (err) {
                error.OutOfMemory => oom(failure),
                error.EncodeFailed => fail(failure, .GenericFailure, "Encode output png failed {s}", .{msg.slice()}),
            };
        },
        .jpeg => |quality| {
            // image-rs' JPEG encoder takes 8-bit gray or RGB: alpha dropped,
            // deeper samples narrowed.
            const target: ColorType = if (img.color.isGray()) .L8 else .Rgb8;
            var conv: ?Image = null;
            defer if (conv) |*c| c.deinit();
            if (img.color != target) conv = image.convert(img, target) catch return oom(failure);
            var msg: codecs.Message = .{};
            // Upstream: `quality as u8`, which image-rs then clamps to 1..=100.
            const q: u8 = std.math.clamp(@as(u8, @truncate(quality)), 1, 100);
            return codecs.jpegEncode(conv orelse img, q, &msg) catch |err| switch (err) {
                error.OutOfMemory => oom(failure),
                error.EncodeFailed => fail(failure, .GenericFailure, "Encode output jpeg failed {s}", .{msg.slice()}),
            };
        },
        .webp, .webp_lossless => {
            const lossless = options == .webp_lossless;
            const target: ColorType = switch (img.color) {
                .Rgb8, .Rgba8 => img.color,
                .L8 => if (lossless) .Rgba8 else .Rgb8,
                else => .Rgba8,
            };
            var conv: ?Image = null;
            defer if (conv) |*c| c.deinit();
            if (img.color != target) conv = image.convert(img, target) catch return oom(failure);
            const quality: f32 = if (options == .webp) @floatFromInt(options.webp) else 100;
            if (codecs.webpEncode(conv orelse img, quality, lossless)) |out| return out;
            if (lossless) return fail(failure, .GenericFailure, "Encode lossless webp failed, {d}", .{img.data.len});
            // Upstream hands libwebp's null result over as an empty buffer.
            return gpa.alloc(u8, 0) catch oom(failure);
        },
        .avif => |config| {
            // Upstream `encode_avif_inner`: RGBA8 when the source has alpha
            // in 16 or 32 bits, RGB8 otherwise (La8 / La16 lose their alpha).
            const target: ColorType = switch (img.color) {
                .Rgb8, .Rgba8 => img.color,
                .Rgba16, .Rgba32F => .Rgba8,
                else => .Rgb8,
            };
            var conv: ?Image = null;
            defer if (conv) |*c| c.deinit();
            if (img.color != target) conv = image.convert(img, target) catch return oom(failure);
            var code: c_int = 0;
            return avif.encode(conv orelse img, config, &code) catch |err| switch (err) {
                error.OutOfMemory => oom(failure),
                error.Avif => fail(failure, .InvalidArg, "libavif error: {d}", .{code}),
            };
        },
        .heic => |config| {
            var hf: heic.Failure = .{};
            return heic.encode(img, config, &hf) catch
                fail(failure, if (hf.invalid_arg) .InvalidArg else .GenericFailure, "{s}", .{hf.slice()});
        },
        .image_rs => |enc| {
            var msg: codecs.Message = .{};
            return formats.encode(enc, img, &msg) catch |err| switch (err) {
                error.OutOfMemory => oom(failure),
                error.EncodeFailed => fail(failure, .InvalidArg, "Encode to [{s}] error {s}", .{ enc.debugName(), msg.slice() }),
            };
        },
    }
}

/// The encoders upstream has and this port does not yet.
pub fn unsupported(comptime what: []const u8) Failure {
    return notImplemented(what);
}

test "decode failure messages" {
    var src = try Source.fromBytes("not an image");
    defer src.release();
    var f: Failure = .{};
    try std.testing.expectError(error.Failed, src.get(false, &f));
    try std.testing.expectEqualStrings("Guess format from input image failed The image format could not be determined", f.message());
    try std.testing.expectEqual(Code.InvalidArg, f.code);
}
