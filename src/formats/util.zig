//! Shared helpers of the image-rs format ports: errors, a byte reader with
//! image-rs' end-of-data messages, and a malloc-backed output buffer.

const std = @import("std");
const image = @import("../image.zig");
const codecs = @import("../codecs.zig");
const Image = image.Image;
const ColorType = image.ColorType;
const Message = codecs.Message;

pub const DecodeError = error{ DecodeFailed, OutOfMemory };
pub const EncodeError = error{ EncodeFailed, OutOfMemory };

pub const alloc = codecs.malloc_allocator;

/// `io::ErrorKind::UnexpectedEof` from `read_exact`, as image-rs reports it.
pub const eof_msg = "failed to fill whole buffer";

pub fn fail(msg: *Message, comptime fmt: []const u8, args: anytype) error{DecodeFailed} {
    msg.set(fmt, args);
    return error.DecodeFailed;
}

pub fn failEnc(msg: *Message, comptime fmt: []const u8, args: anytype) error{EncodeFailed} {
    msg.set(fmt, args);
    return error.EncodeFailed;
}

/// `ImageError::Unsupported(Color)` Display.
pub fn unsupportedColor(msg: *Message, format: []const u8, color: []const u8) void {
    msg.set("The encoder or decoder for {s} does not support the color type `{s}`", .{ format, color });
}

/// image-rs' default `Limits::max_alloc` (512 MiB), which
/// `load_from_memory_with_format` applies to the decoded pixels.
pub const max_alloc: u64 = 512 * 1024 * 1024;

/// An image for a decoder, with the too-large case reported as image-rs'
/// `Limits` error.
pub fn newImage(width: u32, height: u32, color: ColorType, msg: *Message) DecodeError!Image {
    if (@as(u64, width) * height * color.bytesPerPixel() > max_alloc) return fail(msg, "Memory limit exceeded", .{});
    return Image.init(width, height, color) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ImageTooLarge => fail(msg, "Memory limit exceeded", .{}),
    };
}

pub fn newImageZeroed(width: u32, height: u32, color: ColorType, msg: *Message) DecodeError!Image {
    const img = try newImage(width, height, color, msg);
    @memset(img.data, 0);
    return img;
}

/// A cursor over the input; reads past the end fail with `eof` (by default
/// `read_exact`'s message).
pub const Reader = struct {
    data: []const u8,
    pos: usize = 0,
    msg: *Message,
    eof: []const u8 = eof_msg,

    pub fn remaining(self: *const Reader) []const u8 {
        return self.data[@min(self.pos, self.data.len)..];
    }

    pub fn fail(self: *Reader) error{DecodeFailed} {
        self.msg.set("{s}", .{self.eof});
        return error.DecodeFailed;
    }

    pub fn bytes(self: *Reader, n: usize) error{DecodeFailed}![]const u8 {
        if (self.pos > self.data.len or self.data.len - self.pos < n) return self.fail();
        defer self.pos += n;
        return self.data[self.pos..][0..n];
    }

    pub fn skip(self: *Reader, n: usize) error{DecodeFailed}!void {
        _ = try self.bytes(n);
    }

    pub fn int(self: *Reader, comptime T: type, endian: std.builtin.Endian) error{DecodeFailed}!T {
        const b = try self.bytes(@sizeOf(T));
        return std.mem.readInt(T, b[0..@sizeOf(T)], endian);
    }

    pub fn le(self: *Reader, comptime T: type) error{DecodeFailed}!T {
        return self.int(T, .little);
    }

    pub fn byte(self: *Reader) error{DecodeFailed}!u8 {
        return (try self.bytes(1))[0];
    }

    pub fn seek(self: *Reader, pos: usize) void {
        self.pos = pos;
    }
};

/// A growing malloc'd output buffer (the encoders' `Vec<u8>`).
pub const Writer = struct {
    list: std.ArrayList(u8) = .empty,

    pub fn initCapacity(n: usize) error{OutOfMemory}!Writer {
        return .{ .list = try .initCapacity(alloc, n) };
    }

    pub fn deinit(self: *Writer) void {
        self.list.deinit(alloc);
    }

    pub fn write(self: *Writer, b: []const u8) error{OutOfMemory}!void {
        try self.list.appendSlice(alloc, b);
    }

    pub fn byte(self: *Writer, b: u8) error{OutOfMemory}!void {
        try self.list.append(alloc, b);
    }

    pub fn int(self: *Writer, comptime T: type, v: T, endian: std.builtin.Endian) error{OutOfMemory}!void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, v, endian);
        try self.write(&buf);
    }

    pub fn le(self: *Writer, comptime T: type, v: T) error{OutOfMemory}!void {
        try self.int(T, v, .little);
    }

    pub fn print(self: *Writer, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try self.list.print(alloc, fmt, args);
    }

    pub fn len(self: *const Writer) usize {
        return self.list.items.len;
    }

    /// The malloc'd bytes. A block at most 4 KiB too large is handed over
    /// as it is (`free` does not need the length): shrinking it can mean
    /// copying the whole output (`realloc` on WebAssembly always copies).
    pub fn finish(self: *Writer) error{OutOfMemory}![]u8 {
        if (self.list.capacity - self.list.items.len <= 4096) {
            const out = self.list.items;
            self.list = .empty;
            return out;
        }
        return self.list.toOwnedSlice(alloc);
    }
};

/// `{:?}` of image-rs' `ExtendedColorType` for our color types.
pub fn colorDebug(c: ColorType) []const u8 {
    return @tagName(c);
}
