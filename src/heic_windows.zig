//! HEIC on Windows through the Windows Imaging Component, a port of
//! upstream's `cfg(target_os = "windows")` `decode_heic` / `encode_heic`
//! (which use the `windows` crate). The COM interfaces are called through
//! their vtables; ole32 / kernel32 come from Zig's MinGW import libraries,
//! so no Windows SDK is needed. The HEVC codec itself is the OS's
//! ("HEIF Image Extensions" + "HEVC Video Extensions").

const std = @import("std");
const heic = @import("heic.zig");
const image = @import("image.zig");
const Image = image.Image;
const Failure = heic.Failure;
const Decoded = heic.Decoded;

const HRESULT = i32;
const GUID = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
const WINAPI = std.builtin.CallingConvention.winapi;

fn guid(comptime s: []const u8) GUID {
    @setEvalBranchQuota(10000);
    const hex = struct {
        fn n(comptime T: type, comptime str: []const u8) T {
            return std.fmt.parseInt(T, str, 16) catch unreachable;
        }
    };
    var d: [8]u8 = undefined;
    d[0] = hex.n(u8, s[19..21]);
    d[1] = hex.n(u8, s[21..23]);
    for (0..6) |i| d[2 + i] = hex.n(u8, s[24 + 2 * i ..][0..2]);
    return .{ .a = hex.n(u32, s[0..8]), .b = hex.n(u16, s[9..13]), .c = hex.n(u16, s[14..18]), .d = d };
}

const CLSID_WICImagingFactory = guid("cacaf262-9370-4615-a13b-9f5539da4c0a");
const IID_IWICImagingFactory = guid("ec5ec8a9-c395-4314-9c77-54d7a935ff70");
const GUID_WICPixelFormat32bppRGBA = guid("f5c7ad2d-6a8d-43dd-a7a8-a29935261ae9");
const GUID_ContainerFormatHeif = guid("e1e62521-6787-405b-a339-500715b5763f");

const WINCODEC_ERR_COMPONENTNOTFOUND: u32 = 0x88982F50;
const WINCODEC_ERR_COMPONENTINITIALIZEFAILURE: u32 = 0x88982F8B;
const E_POINTER: u32 = 0x80004003;
const CLSCTX_INPROC_SERVER: u32 = 1;
const COINIT_MULTITHREADED: u32 = 0;
const WICDecodeMetadataCacheOnDemand: u32 = 0;
const WICBitmapEncoderNoCache: u32 = 2;
const WICBitmapDitherTypeNone: u32 = 0;
const WICBitmapPaletteTypeCustom: u32 = 0;
const WICColorContextExifColorSpace: u32 = 2;
const STREAM_SEEK_SET: u32 = 0;
const STATFLAG_NONAME: u32 = 1;
const VT_R4: u16 = 4;

const PROPBAG2 = extern struct {
    dwType: u32 = 0,
    vt: u16 = 0,
    cfType: u16 = 0,
    dwHint: u32 = 0,
    pstrName: ?[*:0]const u16 = null,
    clsid: GUID = std.mem.zeroes(GUID),
};

const VARIANT = extern struct {
    vt: u16,
    reserved: [3]u16 = .{ 0, 0, 0 },
    value: extern union { flt: f32, ptrs: [2]usize },
};

const FILETIME = extern struct { low: u32, high: u32 };
const STATSTG = extern struct {
    pwcsName: ?[*:0]u16,
    type: u32,
    cbSize: u64,
    mtime: FILETIME,
    ctime: FILETIME,
    atime: FILETIME,
    grfMode: u32,
    grfLocksSupported: u32,
    clsid: GUID,
    grfStateBits: u32,
    reserved: u32,
};

extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, coinit: u32) callconv(WINAPI) HRESULT;
extern "ole32" fn CoCreateInstance(clsid: *const GUID, outer: ?*anyopaque, ctx: u32, iid: *const GUID, out: *?*anyopaque) callconv(WINAPI) HRESULT;
extern "ole32" fn CreateStreamOnHGlobal(hglobal: ?*anyopaque, delete_on_release: i32, out: *?*anyopaque) callconv(WINAPI) HRESULT;
extern "ole32" fn GetHGlobalFromStream(stream: *anyopaque, out: *?*anyopaque) callconv(WINAPI) HRESULT;
extern "kernel32" fn GlobalLock(h: *anyopaque) callconv(WINAPI) ?[*]u8;
extern "kernel32" fn GlobalUnlock(h: *anyopaque) callconv(WINAPI) i32;
extern "kernel32" fn GlobalSize(h: *anyopaque) callconv(WINAPI) usize;
extern "kernel32" fn FormatMessageW(flags: u32, source: ?*const anyopaque, id: u32, lang: u32, buf: [*]u16, size: u32, args: ?*anyopaque) callconv(WINAPI) u32;

// --- COM through vtables -------------------------------------------------------

/// A COM interface pointer: its first word points at the vtable.
const Com = *anyopaque;

fn vtable(obj: Com) [*]const *const anyopaque {
    return @as(*const [*]const *const anyopaque, @ptrCast(@alignCast(obj))).*;
}

/// Calls method `index` of `obj` (`this` first, then `args`).
fn call(obj: Com, comptime index: usize, args: anytype) HRESULT {
    const types = @typeInfo(@TypeOf(args)).@"struct".field_types;
    const params = [_]type{Com} ++ types[0..types.len].*;
    const F = @Fn(&params, &@splat(.{}), HRESULT, .{ .@"callconv" = WINAPI });
    const f: *const F = @ptrCast(@alignCast(vtable(obj)[index]));
    return @call(.auto, f, .{obj} ++ args);
}

fn release(obj: ?Com) void {
    const o = obj orelse return;
    const f: *const fn (Com) callconv(WINAPI) u32 = @ptrCast(@alignCast(vtable(o)[2]));
    _ = f(o);
}

// Vtable slots (IUnknown takes 0-2).
const IStream_Write = 4;
const IStream_Seek = 5;
const IStream_Stat = 12;
const Factory_CreateDecoderFromStream = 4;
const Factory_CreateEncoder = 8;
const Factory_CreateFormatConverter = 10;
const Factory_CreateColorContext = 15;
const Factory_CreateColorTransformer = 16;
const Factory_CreateBitmapFromMemory = 20;
const Decoder_GetFrame = 13;
const Source_GetSize = 3; // IWICBitmapSource
const Source_CopyPixels = 7;
const Frame_GetColorContexts = 9; // IWICBitmapFrameDecode
const Transform_Initialize = 8; // IWICFormatConverter, IWICColorTransform
const Context_InitializeFromExifColorSpace = 5;
const Context_GetType = 6;
const Context_GetExifColorSpace = 8;
const Encoder_Initialize = 3;
const Encoder_CreateNewFrame = 10;
const Encoder_Commit = 11;
const FrameEncode_Initialize = 3;
const FrameEncode_SetSize = 4;
const FrameEncode_SetPixelFormat = 6;
const FrameEncode_WriteSource = 11;
const FrameEncode_Commit = 12;
const PropertyBag_Write = 4;

fn failed(hr: HRESULT) bool {
    return hr < 0;
}

/// Upstream `wic_error`: a missing or half-installed OS codec gets one
/// actionable message, anything else "HEIC (context): message (0xCODE)".
fn wicError(failure: *Failure, comptime context: []const u8, hr: HRESULT) error{Failed} {
    const code: u32 = @bitCast(hr);
    if (code == WINCODEC_ERR_COMPONENTNOTFOUND or code == WINCODEC_ERR_COMPONENTINITIALIZEFAILURE) {
        return failure.set(false, "HEIC: the OS HEVC/HEIF codec is not installed. Install 'HEIF Image Extensions' and " ++
            "'HEVC Video Extensions' from the Microsoft Store.", .{});
    }
    var wide: [256]u16 = undefined;
    // FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS, as windows-rs.
    const n = FormatMessageW(0x1000 | 0x200, null, code, 0, &wide, wide.len, null);
    var utf8: [512]u8 = undefined;
    var len: usize = 0;
    var it = std.unicode.Utf16LeIterator.init(wide[0..n]);
    while (it.nextCodepoint() catch null) |cp| {
        const cp_len = std.unicode.utf8CodepointSequenceLength(cp) catch break;
        if (len + cp_len > utf8.len) break;
        len += std.unicode.utf8Encode(cp, utf8[len..]) catch break;
    }
    const message = std.mem.trimEnd(u8, utf8[0..len], " \t\r\n");
    return failure.set(false, "HEIC (" ++ context ++ "): {s} (0x{X:0>8})", .{ message, code });
}

/// Checks an HRESULT and a returned interface pointer.
fn check(failure: *Failure, comptime context: []const u8, hr: HRESULT, out: ?Com) error{Failed}!Com {
    if (failed(hr)) return wicError(failure, context, hr);
    return out orelse wicError(failure, context, @bitCast(E_POINTER));
}

/// COM is initialized once per thread (MTA); never uninitialized, as the
/// worker threads are shared.
threadlocal var com_initialized = false;

fn factory(failure: *Failure) error{Failed}!Com {
    if (!com_initialized) {
        // S_FALSE / RPC_E_CHANGED_MODE are fine: WIC works in any apartment.
        _ = CoInitializeEx(null, COINIT_MULTITHREADED);
        com_initialized = true;
    }
    var out: ?*anyopaque = null;
    const hr = CoCreateInstance(&CLSID_WICImagingFactory, null, CLSCTX_INPROC_SERVER, &IID_IWICImagingFactory, &out);
    return check(failure, "factory", hr, out);
}

/// Upstream `copy_color_managed_pixels`: a frame tagged with a non-sRGB
/// colour context is transformed to sRGB; false (the caller converts) for an
/// untagged or sRGB frame and on any failure.
fn copyColorManaged(f: Com, frame: Com, stride: u32, pixels: []u8) bool {
    var probe: ?*anyopaque = null;
    if (failed(call(f, Factory_CreateColorContext, .{&probe})) or probe == null) return false;
    defer release(probe);
    // The HEIF decoder answers a zero-count query with 0 even when tagged,
    // so ask with a pre-created one-slot array.
    var contexts = [1]?*anyopaque{probe};
    var actual: u32 = 0;
    if (failed(call(frame, Frame_GetColorContexts, .{ @as(u32, 1), &contexts, &actual }))) return false;
    if (actual == 0) return false;
    const source = probe.?;
    var kind: u32 = 0;
    if (failed(call(source, Context_GetType, .{&kind}))) return false;
    var exif: u32 = 0;
    if (failed(call(source, Context_GetExifColorSpace, .{&exif}))) return false;
    if (kind == WICColorContextExifColorSpace and exif == 1) return false;
    var dest: ?*anyopaque = null;
    if (failed(call(f, Factory_CreateColorContext, .{&dest})) or dest == null) return false;
    defer release(dest);
    if (failed(call(dest.?, Context_InitializeFromExifColorSpace, .{@as(u32, 1)}))) return false;
    var transformer: ?*anyopaque = null;
    if (failed(call(f, Factory_CreateColorTransformer, .{&transformer})) or transformer == null) return false;
    defer release(transformer);
    if (failed(call(transformer.?, Transform_Initialize, .{ frame, source, dest.?, &GUID_WICPixelFormat32bppRGBA }))) return false;
    if (failed(call(transformer.?, Source_CopyPixels, .{ @as(?*const anyopaque, null), stride, @as(u32, @intCast(pixels.len)), pixels.ptr }))) return false;
    return true;
}

pub fn decode(data: []const u8, failure: *Failure) error{Failed}!Decoded {
    const f = try factory(failure);
    defer release(f);

    var stream_out: ?*anyopaque = null;
    const stream = try check(failure, "stream", CreateStreamOnHGlobal(null, 1, &stream_out), stream_out);
    defer release(stream);
    if (data.len > std.math.maxInt(u32)) return failure.set(true, "HEIC: input too large (exceeds 4 GiB)", .{});
    var written: u32 = 0;
    var hr = call(stream, IStream_Write, .{ data.ptr, @as(u32, @intCast(data.len)), &written });
    if (failed(hr)) return wicError(failure, "stream write", hr);
    hr = call(stream, IStream_Seek, .{ @as(i64, 0), STREAM_SEEK_SET, @as(?*u64, null) });
    if (failed(hr)) return wicError(failure, "stream seek", hr);

    var decoder_out: ?*anyopaque = null;
    hr = call(f, Factory_CreateDecoderFromStream, .{ stream, @as(?*const GUID, null), WICDecodeMetadataCacheOnDemand, &decoder_out });
    const decoder = try check(failure, "decode", hr, decoder_out);
    defer release(decoder);
    var frame_out: ?*anyopaque = null;
    const frame = try check(failure, "frame", call(decoder, Decoder_GetFrame, .{ @as(u32, 0), &frame_out }), frame_out);
    defer release(frame);

    var width: u32 = 0;
    var height: u32 = 0;
    hr = call(frame, Source_GetSize, .{ &width, &height });
    if (failed(hr)) return wicError(failure, "size", hr);
    if (width == 0 or height == 0) return failure.set(true, "HEIC: decoded image has zero dimensions", .{});
    // WIC applies the container orientation (irot / imir) itself, so the
    // pixels are upright and no orientation is returned.
    const stride = std.math.mul(u32, width, 4) catch return failure.set(true, "HEIC: stride overflow", .{});
    _ = std.math.mul(u32, stride, height) catch return failure.set(true, "HEIC: buffer size overflow", .{});

    var img = Image.initZeroed(width, height, .Rgba8) catch
        return failure.set(false, "HEIC: cannot allocate decode buffer", .{});
    errdefer img.deinit();
    if (!copyColorManaged(f, frame, stride, img.data)) {
        var conv_out: ?*anyopaque = null;
        const converter = try check(failure, "converter", call(f, Factory_CreateFormatConverter, .{&conv_out}), conv_out);
        defer release(converter);
        hr = call(converter, Transform_Initialize, .{ frame, &GUID_WICPixelFormat32bppRGBA, WICBitmapDitherTypeNone, @as(?*anyopaque, null), @as(f64, 0), WICBitmapPaletteTypeCustom });
        if (failed(hr)) return wicError(failure, "convert", hr);
        hr = call(converter, Source_CopyPixels, .{ @as(?*const anyopaque, null), stride, @as(u32, @intCast(img.data.len)), img.data.ptr });
        if (failed(hr)) return wicError(failure, "copy pixels", hr);
    }
    return .{ .image = img, .orientation = null };
}

pub fn encode(src: Image, config: heic.Config, failure: *Failure) error{Failed}![]u8 {
    if (config.bit_depth == 10)
        return failure.set(true, "HEIC: 10-bit output is not supported on Windows (the OS WIC HEVC encoder emits 8-bit only)", .{});
    if (src.width == 0 or src.height == 0) return failure.set(true, "HEIC: image has zero dimensions", .{});
    const rgba_len = @as(u64, src.width) * src.height * 4;
    if (rgba_len > std.math.maxInt(u32)) return failure.set(true, "HEIC: image too large for the WIC HEVC encoder", .{});
    const stride = src.width * 4;
    var conv: ?Image = null;
    defer if (conv) |*c| c.deinit();
    if (src.color != .Rgba8) conv = image.convert(src, .Rgba8) catch return failure.set(false, "Out of memory", .{});
    const rgba = conv orelse src;
    // No 0.9 clamp: WIC encodes 1.0 fine.
    const quality: f32 = @as(f32, @floatFromInt(@min(config.quality orelse 80, 100))) / 100.0;

    const f = try factory(failure);
    defer release(f);
    var out_stream: ?*anyopaque = null;
    const out = try check(failure, "out stream", CreateStreamOnHGlobal(null, 1, &out_stream), out_stream);
    defer release(out);
    var enc_out: ?*anyopaque = null;
    const encoder = try check(failure, "encoder", call(f, Factory_CreateEncoder, .{ &GUID_ContainerFormatHeif, @as(?*const GUID, null), &enc_out }), enc_out);
    defer release(encoder);
    var hr = call(encoder, Encoder_Initialize, .{ out, WICBitmapEncoderNoCache });
    if (failed(hr)) return wicError(failure, "encoder init", hr);

    var frame_out: ?*anyopaque = null;
    var bag_out: ?*anyopaque = null;
    hr = call(encoder, Encoder_CreateNewFrame, .{ &frame_out, &bag_out });
    defer release(frame_out);
    defer release(bag_out);
    if (failed(hr)) return wicError(failure, "new frame", hr);
    const frame = frame_out orelse return failure.set(false, "HEIC: null frame encoder", .{});
    const bag = bag_out orelse return failure.set(false, "HEIC: null options bag", .{});

    const name = std.unicode.utf8ToUtf16LeStringLiteral("ImageQuality");
    const prop: PROPBAG2 = .{ .pstrName = name };
    const value: VARIANT = .{ .vt = VT_R4, .value = .{ .ptrs = .{ 0, 0 } } };
    var v = value;
    v.value.flt = quality;
    hr = call(bag, PropertyBag_Write, .{ @as(u32, 1), &prop, &v });
    if (failed(hr)) return wicError(failure, "set quality", hr);

    hr = call(frame, FrameEncode_Initialize, .{bag});
    if (failed(hr)) return wicError(failure, "frame init", hr);
    hr = call(frame, FrameEncode_SetSize, .{ src.width, src.height });
    if (failed(hr)) return wicError(failure, "set size", hr);
    // The encoder negotiates its own format; WriteSource converts to it.
    var pixel_format = GUID_WICPixelFormat32bppRGBA;
    hr = call(frame, FrameEncode_SetPixelFormat, .{&pixel_format});
    if (failed(hr)) return wicError(failure, "set pixel format", hr);

    var bitmap_out: ?*anyopaque = null;
    hr = call(f, Factory_CreateBitmapFromMemory, .{ src.width, src.height, &GUID_WICPixelFormat32bppRGBA, stride, @as(u32, @intCast(rgba.data.len)), rgba.data.ptr, &bitmap_out });
    const bitmap = try check(failure, "source bitmap", hr, bitmap_out);
    defer release(bitmap);
    hr = call(frame, FrameEncode_WriteSource, .{ bitmap, @as(?*const anyopaque, null) });
    if (failed(hr)) return wicError(failure, "write source", hr);
    hr = call(frame, FrameEncode_Commit, .{});
    if (failed(hr)) return wicError(failure, "frame commit", hr);
    hr = call(encoder, Encoder_Commit, .{});
    if (failed(hr)) return wicError(failure, "encoder commit", hr);

    var hglobal_out: ?*anyopaque = null;
    hr = GetHGlobalFromStream(out, &hglobal_out);
    if (failed(hr)) return wicError(failure, "get hglobal", hr);
    const hglobal = hglobal_out orelse return wicError(failure, "get hglobal", @bitCast(E_POINTER));
    var stat: STATSTG = std.mem.zeroes(STATSTG);
    hr = call(out, IStream_Stat, .{ &stat, STATFLAG_NONAME });
    if (failed(hr)) return wicError(failure, "stat", hr);
    // The stream's logical length, never the allocation's slack.
    if (stat.cbSize > std.math.maxInt(isize)) return failure.set(false, "HEIC: encoded size too large", .{});
    const size: usize = @intCast(stat.cbSize);
    if (size > GlobalSize(hglobal)) return failure.set(false, "HEIC: encoded size exceeds buffer", .{});
    const ptr = GlobalLock(hglobal) orelse return failure.set(false, "HEIC: failed to lock output buffer", .{});
    defer _ = GlobalUnlock(hglobal);
    const bytes = image.allocator.alloc(u8, size) catch return failure.set(false, "HEIC: cannot allocate output buffer", .{});
    @memcpy(bytes, ptr[0..size]);
    return bytes;
}

test "guid parsing" {
    const g = guid("cacaf262-9370-4615-a13b-9f5539da4c0a");
    try std.testing.expectEqual(@as(u32, 0xcacaf262), g.a);
    try std.testing.expectEqual(@as(u16, 0x9370), g.b);
    try std.testing.expectEqual(@as(u16, 0x4615), g.c);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x3b, 0x9f, 0x55, 0x39, 0xda, 0x4c, 0x0a }, &g.d);
}
