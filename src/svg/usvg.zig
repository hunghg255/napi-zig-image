//! The parts of usvg 0.50 that decide what `fromSvg` accepts and how big
//! the picture is, and a normalized copy of the document for lunasvg.
//!
//! usvg reads the XML tree roxmltree built (`xml.zig`): elements outside
//! the SVG namespace, unknown elements and their subtrees are ignored, `a`
//! is a group, `switch` renders its first child whose conditions pass,
//! elements whose `requiredExtensions` / `requiredFeatures` /
//! `systemLanguage` fail are not rendered, an unprefixed `href` wins over
//! `xlink:href`, and every `style` element of the document feeds one style
//! sheet. lunasvg has its own (lenient) parser, so the document it gets is
//! re-serialized from that tree with those rules applied, entities
//! expanded and namespaces resolved; it then sees plain SVG.

const std = @import("std");
const xml = @import("xml.zig");
const Allocator = std.mem.Allocator;

const svg_ns = "http://www.w3.org/2000/svg";
const xlink_ns = "http://www.w3.org/1999/xlink";

// --- svgtree checks -----------------------------------------------------------------

/// usvg's element names (`EId`).
const elements = [_][]const u8{
    "a",                 "circle",             "clipPath",          "defs",              "ellipse",
    "feBlend",           "feColorMatrix",      "feComponentTransfer", "feComposite",     "feConvolveMatrix",
    "feDiffuseLighting", "feDisplacementMap",  "feDistantLight",    "feDropShadow",      "feFlood",
    "feFuncA",           "feFuncB",            "feFuncG",           "feFuncR",           "feGaussianBlur",
    "feImage",           "feMerge",            "feMergeNode",       "feMorphology",      "feOffset",
    "fePointLight",      "feSpecularLighting", "feSpotLight",       "feTile",            "feTurbulence",
    "filter",            "g",                  "image",             "line",              "linearGradient",
    "marker",            "mask",               "path",              "pattern",           "polygon",
    "polyline",          "radialGradient",     "rect",              "stop",              "style",
    "svg",               "switch",             "symbol",            "text",              "textPath",
    "tref",              "tspan",              "use",
};

fn isSvgElement(doc: *const xml.Document, id: xml.NodeId) bool {
    const n = doc.node(id);
    if (n.kind != .element) return false;
    if (n.ns) |ns| if (!std.mem.eql(u8, ns, svg_ns)) return false;
    for (elements) |e| if (std.mem.eql(u8, e, n.name)) return true;
    return false;
}

fn isNamed(doc: *const xml.Document, id: xml.NodeId, name: []const u8) bool {
    return std.mem.eql(u8, doc.node(id).name, name);
}

/// Elements usvg converts as rendered content (`is_graphic`, `g`, `switch`,
/// `svg`): the ones its conditional processing applies to.
fn isRendered(name: []const u8) bool {
    const names = [_][]const u8{ "circle", "ellipse", "image", "line", "path", "polygon", "polyline", "rect", "text", "use", "g", "switch", "svg", "a" };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

pub const Check = enum { ok, no_root_node, nodes_limit_reached };

/// svgtree's checks: the first element it keeps must be an `svg`, and SVG
/// elements nest at most `DEFAULT_MAX_DEPTH` (1024) deep.
pub fn check(doc: *const xml.Document) Check {
    var first: ?xml.NodeId = null;
    var c = doc.node(0).first_child;
    while (c != xml.none) : (c = doc.node(c).next_sibling) {
        if (isSvgElement(doc, c) and !isNamed(doc, c, "style")) {
            first = c;
            break;
        }
    }
    const root = first orelse return .no_root_node;
    if (!isNamed(doc, root, "svg")) return .no_root_node;
    // Depth of nested SVG elements (an unknown element hides its subtree).
    var id = root;
    var depth: u32 = 0;
    while (true) {
        const n = doc.node(id);
        if (depth > 1024) return .nodes_limit_reached;
        // Descend into SVG children (`text` content is handled apart).
        var child = n.first_child;
        while (child != xml.none and !(isSvgElement(doc, child) and !isNamed(doc, child, "style"))) child = doc.node(child).next_sibling;
        if (child != xml.none and !isNamed(doc, id, "text")) {
            id = child;
            depth += 1;
            continue;
        }
        // Next SVG sibling, or an ancestor's.
        while (true) {
            if (id == root) return .ok;
            var sib = doc.node(id).next_sibling;
            while (sib != xml.none and !(isSvgElement(doc, sib) and !isNamed(doc, sib, "style"))) sib = doc.node(sib).next_sibling;
            if (sib != xml.none) {
                id = sib;
                break;
            }
            id = doc.node(id).parent;
            depth -= 1;
        }
    }
}

pub fn rootSvg(doc: *const xml.Document) xml.NodeId {
    var c = doc.node(0).first_child;
    while (c != xml.none) : (c = doc.node(c).next_sibling) {
        if (isSvgElement(doc, c) and !isNamed(doc, c, "style")) return c;
    }
    unreachable;
}

// --- svgtypes ---------------------------------------------------------------------

pub const Unit = enum { none, em, ex, px, in, cm, mm, pt, pc, percent };
pub const Length = struct { number: f64, unit: Unit };

const Stream = struct {
    s: []const u8,
    pos: usize = 0,

    fn atEnd(self: *const Stream) bool {
        return self.pos >= self.s.len;
    }

    fn skipSpaces(self: *Stream) void {
        while (!self.atEnd() and switch (self.s[self.pos]) {
            ' ', '\t', '\n', '\r' => true,
            else => false,
        }) self.pos += 1;
    }

    fn startsWith(self: *const Stream, p: []const u8) bool {
        return std.mem.startsWith(u8, self.s[self.pos..], p);
    }

    fn skipDigits(self: *Stream) void {
        while (!self.atEnd() and std.ascii.isDigit(self.s[self.pos])) self.pos += 1;
    }

    /// svgtypes' `parse_number`.
    fn number(self: *Stream) ?f64 {
        self.skipSpaces();
        if (self.atEnd()) return null;
        const start = self.pos;
        var c = self.s[self.pos];
        if (c == '+' or c == '-') {
            self.pos += 1;
            if (self.atEnd()) return null;
            c = self.s[self.pos];
        }
        switch (c) {
            '0'...'9' => self.skipDigits(),
            '.' => {},
            else => return null,
        }
        if (!self.atEnd() and self.s[self.pos] == '.') {
            self.pos += 1;
            self.skipDigits();
        }
        if (!self.atEnd() and (self.s[self.pos] == 'e' or self.s[self.pos] == 'E')) {
            if (self.pos + 1 >= self.s.len) return null;
            const c2 = self.s[self.pos + 1];
            if (c2 != 'm' and c2 != 'x') {
                self.pos += 1;
                switch (self.s[self.pos]) {
                    '+', '-' => {
                        self.pos += 1;
                        self.skipDigits();
                    },
                    '0'...'9' => self.skipDigits(),
                    else => return null,
                }
            }
        }
        const text = self.s[start..self.pos];
        var digits = false;
        for (text) |b| {
            if (b == 'e' or b == 'E') break;
            if (std.ascii.isDigit(b)) digits = true;
        }
        if (!digits) return null;
        const n = std.fmt.parseFloat(f64, text) catch return null;
        return if (std.math.isFinite(n)) n else null;
    }

    fn listNumber(self: *Stream) ?f64 {
        if (self.atEnd()) return null;
        const n = self.number() orelse return null;
        self.skipSpaces();
        if (!self.atEnd() and self.s[self.pos] == ',') self.pos += 1;
        return n;
    }
};

/// `svgtypes::Length::from_str`.
pub fn parseLength(text: []const u8) ?Length {
    var s: Stream = .{ .s = text };
    const n = s.number() orelse return null;
    var unit: Unit = .none;
    if (!s.atEnd()) {
        const units = [_]struct { []const u8, Unit }{
            .{ "%", .percent }, .{ "em", .em }, .{ "ex", .ex }, .{ "px", .px }, .{ "in", .in },
            .{ "cm", .cm },     .{ "mm", .mm }, .{ "pt", .pt }, .{ "pc", .pc },
        };
        for (units) |u| {
            if (s.startsWith(u[0])) {
                unit = u[1];
                s.pos += u[0].len;
                break;
            }
        }
    }
    if (!s.atEnd()) return null;
    return .{ .number = n, .unit = unit };
}

pub const ViewBox = struct { x: f32, y: f32, w: f32, h: f32 };

/// `svgtypes::ViewBox::from_str`, then usvg's `NonZeroRect::from_xywh`.
pub fn parseViewBox(text: []const u8) ?ViewBox {
    var s: Stream = .{ .s = text };
    var v: [4]f64 = undefined;
    for (&v) |*x| x.* = s.listNumber() orelse return null;
    if (v[2] <= 0 or v[3] <= 0) return null;
    const r: ViewBox = .{ .x = @floatCast(v[0]), .y = @floatCast(v[1]), .w = @floatCast(v[2]), .h = @floatCast(v[3]) };
    if (!(r.w > 0 and r.h > 0 and std.math.isFinite(r.x + r.w) and std.math.isFinite(r.y + r.h))) return null;
    return r;
}

// --- the size (converter.rs `resolve_svg_size`) ----------------------------------

pub const Size = struct {
    width: f32,
    height: f32,
    /// No `viewBox` and a percentage size: usvg makes the size the content's
    /// bounding box once it is converted (`calculate_svg_bbox`).
    from_bbox: bool,
};

const dpi: f32 = 96;
const default_font_size: f32 = 12;

/// The `font-size` of the root element (usvg `resolve_font_size`, for the
/// root only: its ancestors are the document).
fn rootFontSize(doc: *const xml.Document, root: xml.NodeId) f32 {
    const text = attr(doc, root, "font-size") orelse return default_font_size;
    if (parseLength(text)) |l| {
        const n: f32 = @floatCast(l.number);
        return switch (l.unit) {
            .none, .px => n,
            .em => n * default_font_size,
            .ex => n * default_font_size / 2,
            .in => n * dpi,
            .cm => n * dpi / 2.54,
            .mm => n * dpi / 25.4,
            .pt => n * dpi / 72,
            .pc => n * dpi / 6,
            .percent => n * default_font_size * 0.01,
        };
    }
    // Named sizes (`convert_named_font_size`).
    const named = [_]struct { []const u8, f32 }{
        .{ "xx-small", -3 }, .{ "x-small", -2 }, .{ "small", -1 }, .{ "medium", 0 },
        .{ "large", 1 },     .{ "x-large", 2 },  .{ "xx-large", 3 },
    };
    for (named) |e| if (std.mem.eql(u8, e[0], text)) return 12 * std.math.pow(f32, 1.2, e[1]);
    if (std.mem.eql(u8, text, "larger")) return default_font_size * 1.2;
    if (std.mem.eql(u8, text, "smaller")) return default_font_size / 1.2;
    return default_font_size;
}

fn convertLength(l: Length, font_size: f32, vb_len: f32) f32 {
    const n: f32 = @floatCast(l.number);
    return switch (l.unit) {
        .none, .px => n,
        .em => n * font_size,
        .ex => n * font_size / 2,
        .in => n * dpi,
        .cm => n * dpi / 2.54,
        .mm => n * dpi / 25.4,
        .pt => n * dpi / 72,
        .pc => n * dpi / 6,
        .percent => vb_len * n / 100,
    };
}

/// An attribute of an element as usvg sees it (no namespace or the SVG
/// one).
fn attr(doc: *const xml.Document, id: xml.NodeId, local: []const u8) ?[]const u8 {
    return doc.attribute(id, null, local) orelse doc.attribute(id, svg_ns, local);
}

/// The document size, or null for usvg's `InvalidSize`.
pub fn resolveSize(doc: *const xml.Document, root: xml.NodeId) ?Size {
    const def: Length = .{ .number = 100, .unit = .percent };
    const width_attr: ?Length = if (attr(doc, root, "width")) |t| parseLength(t) else null;
    const height_attr: ?Length = if (attr(doc, root, "height")) |t| parseLength(t) else null;
    var width = width_attr orelse def;
    var height = height_attr orelse def;
    const view_box: ?ViewBox = if (attr(doc, root, "viewBox")) |t| parseViewBox(t) else null;
    const font_size = rootFontSize(doc, root);

    var from_bbox = false;
    if ((width.unit == .percent or height.unit == .percent) and view_box == null) {
        // Percentages of the default size (100x100).
        if (width.unit == .percent) width = .{ .number = (width.number / 100) * 100, .unit = .none };
        if (height.unit == .percent) height = .{ .number = (height.number / 100) * 100, .unit = .none };
        from_bbox = true;
    }

    var w: f32 = undefined;
    var h: f32 = undefined;
    if (view_box) |vb| {
        w = if (width.unit == .percent) vb.w * (@as(f32, @floatCast(width.number)) / 100) else convertLength(width, font_size, vb.w);
        h = if (height.unit == .percent) vb.h * (@as(f32, @floatCast(height.number)) / 100) else convertLength(height, font_size, vb.h);
        if (width_attr != null and height_attr == null) {
            h = vb.h * w / vb.w;
        } else if (width_attr == null and height_attr != null) {
            w = vb.w * h / vb.h;
        }
    } else {
        // (The state's view box is the default 100x100 one here.)
        w = convertLength(width, font_size, 100);
        h = convertLength(height, font_size, 100);
    }
    if (!(w > 0 and h > 0 and std.math.isFinite(w) and std.math.isFinite(h))) return null;
    return .{ .width = w, .height = h, .from_bbox = from_bbox };
}

// --- conditional processing (switch.rs) -------------------------------------------

const features = [_][]const u8{
    "http://www.w3.org/TR/SVG11/feature#SVGDOM-static",
    "http://www.w3.org/TR/SVG11/feature#SVG-static",
    "http://www.w3.org/TR/SVG11/feature#CoreAttribute",
    "http://www.w3.org/TR/SVG11/feature#Structure",
    "http://www.w3.org/TR/SVG11/feature#BasicStructure",
    "http://www.w3.org/TR/SVG11/feature#ContainerAttribute",
    "http://www.w3.org/TR/SVG11/feature#ConditionalProcessing",
    "http://www.w3.org/TR/SVG11/feature#Image",
    "http://www.w3.org/TR/SVG11/feature#Style",
    "http://www.w3.org/TR/SVG11/feature#Shape",
    "http://www.w3.org/TR/SVG11/feature#Text",
    "http://www.w3.org/TR/SVG11/feature#BasicText",
    "http://www.w3.org/TR/SVG11/feature#PaintAttribute",
    "http://www.w3.org/TR/SVG11/feature#BasicPaintAttribute",
    "http://www.w3.org/TR/SVG11/feature#OpacityAttribute",
    "http://www.w3.org/TR/SVG11/feature#GraphicsAttribute",
    "http://www.w3.org/TR/SVG11/feature#BasicGraphicsAttribute",
    "http://www.w3.org/TR/SVG11/feature#Marker",
    "http://www.w3.org/TR/SVG11/feature#Gradient",
    "http://www.w3.org/TR/SVG11/feature#Pattern",
    "http://www.w3.org/TR/SVG11/feature#Clip",
    "http://www.w3.org/TR/SVG11/feature#BasicClip",
    "http://www.w3.org/TR/SVG11/feature#Mask",
    "http://www.w3.org/TR/SVG11/feature#Filter",
    "http://www.w3.org/TR/SVG11/feature#BasicFilter",
    "http://www.w3.org/TR/SVG11/feature#XlinkAttribute",
};

/// usvg's `is_condition_passed` (with its default language list, `["en"]`).
fn conditionPassed(doc: *const xml.Document, id: xml.NodeId) bool {
    if (attr(doc, id, "requiredExtensions") != null) return false;
    if (attr(doc, id, "requiredFeatures")) |list| {
        var it = std.mem.splitScalar(u8, list, ' ');
        while (it.next()) |f| {
            var known = false;
            for (features) |k| if (std.mem.eql(u8, k, f)) {
                known = true;
            };
            if (!known) return false;
        }
    }
    if (attr(doc, id, "systemLanguage")) |langs| {
        var it = std.mem.splitScalar(u8, langs, ',');
        while (it.next()) |raw| {
            const lang = std.mem.trim(u8, raw, &std.ascii.whitespace);
            if (std.mem.eql(u8, lang, "en")) return true;
            if (std.mem.indexOfScalar(u8, lang, '-')) |i| if (std.mem.eql(u8, lang[0..i], "en")) return true;
        }
        return false;
    }
    return true;
}

// --- the normalized document --------------------------------------------------------

pub const Options = struct {
    /// Replaces the root's `width` and `height` (and drops its `x` / `y`).
    size: ?Size = null,
    /// For the text content's scratch memory (freed before returning).
    allocator: Allocator = std.heap.page_allocator,
};

const Writer = std.Io.Writer;

/// Writes the document lunasvg renders.
pub fn serialize(doc: *const xml.Document, root: xml.NodeId, options: Options, w: *Writer) Writer.Error!void {
    var arena: std.heap.ArenaAllocator = .init(options.allocator);
    defer arena.deinit();
    try writeElement(doc, root, true, options, arena.allocator(), w);
}

fn writeEscaped(w: *Writer, text: []const u8, in_attr: bool) !void {
    var start: usize = 0;
    for (text, 0..) |c, i| {
        const rep: ?[]const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => if (in_attr) "&quot;" else null,
            else => null,
        };
        if (rep) |r| {
            try w.writeAll(text[start..i]);
            try w.writeAll(r);
            start = i + 1;
        }
    }
    try w.writeAll(text[start..]);
}

fn isAsciiName(name: []const u8) bool {
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.')) return false;
    return true;
}

fn writeRadii(doc: *const xml.Document, id: xml.NodeId, w: *Writer) Writer.Error!void {
    var values: [2]?[]const u8 = .{ null, null };
    var units: [2]Unit = .{ .none, .none };
    for ([_][]const u8{ "rx", "ry" }, 0..) |local, i| {
        const text = doc.attribute(id, null, local) orelse continue;
        const len = parseLength(text) orelse continue;
        if (std.math.signbit(len.number)) continue;
        values[i] = text;
        units[i] = len.unit;
    }
    // A percentage is relative to the width for rx and the height for ry,
    // so it cannot be copied to the other axis as text.
    if (values[0] == null and units[1] != .percent) values[0] = values[1];
    if (values[1] == null and units[0] != .percent) values[1] = values[0];
    for (values, [_][]const u8{ "rx", "ry" }) |v, local| if (v) |text| {
        try w.print(" {s}=\"", .{local});
        try writeEscaped(w, text, true);
        try w.writeByte('"');
    };
}

fn writeElement(doc: *const xml.Document, id: xml.NodeId, is_root: bool, options: Options, scratch: Allocator, w: *Writer) Writer.Error!void {
    const n = doc.node(id);
    const name = if (std.mem.eql(u8, n.name, "a")) "g" else if (std.mem.eql(u8, n.name, "switch")) "g" else n.name;
    if (std.mem.eql(u8, n.name, "text")) return writeText(doc, id, scratch, w);
    try writeStartTag(doc, id, name, is_root, options, w);

    if (is_root) try writeStyleSheet(doc, w);

    const is_switch = std.mem.eql(u8, n.name, "switch");
    var c = n.first_child;
    while (c != xml.none) : (c = doc.node(c).next_sibling) {
        const child = doc.node(c);
        if (child.kind == .text) continue;
        if (!isSvgElement(doc, c) or isNamed(doc, c, "style")) continue;
        if (isRendered(child.name) and !conditionPassed(doc, c)) continue;
        try writeElement(doc, c, false, options, scratch, w);
        // `switch` renders its first child that passes.
        if (is_switch) break;
    }
    try w.print("</{s}>", .{name});
}

fn writeStartTag(doc: *const xml.Document, id: xml.NodeId, name: []const u8, is_root: bool, options: Options, w: *Writer) Writer.Error!void {
    const n = doc.node(id);
    try w.print("<{s}", .{name});

    // An unprefixed `href` wins over `xlink:href`, whatever their order.
    var has_plain_href = false;
    for (doc.attributes(id)) |a| {
        if (a.ns == null and std.mem.eql(u8, a.local, "href")) has_plain_href = true;
    }
    // usvg's `resolve_rx_ry` for rect and ellipse: a negative or invalid
    // radius is dropped, and a missing one takes the other's value (SVG 2
    // `auto`).
    const radii = std.mem.eql(u8, n.name, "rect") or std.mem.eql(u8, n.name, "ellipse");
    if (radii) try writeRadii(doc, id, w);
    for (doc.attributes(id)) |a| {
        if (!isAsciiName(a.local)) continue;
        if (radii and a.ns == null and (std.mem.eql(u8, a.local, "rx") or std.mem.eql(u8, a.local, "ry"))) continue;
        var prefix: []const u8 = "";
        if (a.ns) |ns| {
            if (std.mem.eql(u8, ns, xlink_ns)) {
                prefix = "xlink:";
            } else if (std.mem.eql(u8, ns, xml.ns_xml_uri)) {
                prefix = "xml:";
            } else if (!std.mem.eql(u8, ns, svg_ns)) continue;
        }
        if (std.mem.eql(u8, a.local, "href")) {
            const is_plain = a.ns == null;
            const is_xlink = a.ns != null and std.mem.eql(u8, a.ns.?, xlink_ns);
            if (!is_plain and !is_xlink) continue;
            if (has_plain_href and !is_plain) continue;
        }
        if (is_root and options.size != null and prefix.len == 0) {
            if (std.mem.eql(u8, a.local, "width") or std.mem.eql(u8, a.local, "height") or
                std.mem.eql(u8, a.local, "x") or std.mem.eql(u8, a.local, "y")) continue;
        }
        try w.print(" {s}{s}=\"", .{ prefix, a.local });
        try writeEscaped(w, a.value, true);
        try w.writeByte('"');
    }
    if (is_root) if (options.size) |s| try w.print(" width=\"{d}\" height=\"{d}\"", .{ s.width, s.height });
    try w.writeByte('>');
}

// --- text content (svgtree's `text.rs`) -------------------------------------------------

const XmlSpace = enum { default, preserve };

fn xmlSpaceOf(doc: *const xml.Document, id: xml.NodeId, default: XmlSpace) XmlSpace {
    const v = doc.attribute(id, xml.ns_xml_uri, "space") orelse return default;
    return if (std.mem.eql(u8, v, "preserve")) .preserve else .default;
}

/// One node of a `text` element's content as svgtree keeps it, in document
/// order: `tspan` and `textPath` elements (`a` and `tref` become `tspan`)
/// and text.
const TextItem = struct {
    depth: u32,
    /// Element: its source node and the name written. Text: the parent's
    /// `xml:space` as `trim_text_nodes` reads it (the parent's own
    /// attribute, else the `text` element's).
    src: xml.NodeId = xml.none,
    tag: []const u8 = "",
    is_text: bool = false,
    space: XmlSpace = .default,
    text: std.ArrayList(u8) = .empty,
};

const TextBuilder = struct {
    doc: *const xml.Document,
    gpa: Allocator,
    items: std.ArrayList(TextItem) = .empty,
    text_space: XmlSpace,

    fn addText(self: *TextBuilder, depth: u32, raw: []const u8, space: XmlSpace, trim_space: XmlSpace) !void {
        var item: TextItem = .{ .depth = depth, .is_text = true, .space = trim_space };
        // `trim_text`: \r \n \t become spaces; runs of spaces collapse unless preserved.
        var prev: u8 = '0';
        for (raw) |c0| {
            const c = switch (c0) {
                '\r', '\n', '\t' => ' ',
                else => c0,
            };
            if (space == .default and c == ' ' and c == prev) continue;
            prev = c;
            try item.text.append(self.gpa, c);
        }
        try self.items.append(self.gpa, item);
    }

    fn collect(self: *TextBuilder, parent: xml.NodeId, depth: u32, space: XmlSpace) !void {
        const doc = self.doc;
        const parent_is_text = std.mem.eql(u8, doc.node(parent).name, "text");
        var c = doc.node(parent).first_child;
        while (c != xml.none) : (c = doc.node(c).next_sibling) {
            const n = doc.node(c);
            if (n.kind == .text) {
                const trim_space = if (depth == 0) self.text_space else xmlSpaceOf(doc, parent, self.text_space);
                try self.addText(depth + 1, n.name, space, trim_space);
                continue;
            }
            if (!isSvgElement(doc, c)) continue;
            var tag = n.name;
            if (std.mem.eql(u8, tag, "a")) tag = "tspan";
            const is_tref = std.mem.eql(u8, tag, "tref");
            if (!(std.mem.eql(u8, tag, "tspan") or is_tref or std.mem.eql(u8, tag, "textPath"))) continue;
            // `textPath` must be a direct `text` child.
            if (std.mem.eql(u8, tag, "textPath") and !parent_is_text) continue;
            if (is_tref) tag = "tspan";
            try self.items.append(self.gpa, .{ .depth = depth + 1, .src = c, .tag = tag });
            const child_space = xmlSpaceOf(doc, c, space);
            if (is_tref) {
                const href = doc.attribute(c, xlink_ns, "href") orelse doc.attribute(c, null, "href");
                if (href) |h| if (try self.trefText(h)) |text| {
                    try self.addText(depth + 2, text, child_space, xmlSpaceOf(doc, c, self.text_space));
                };
            } else {
                try self.collect(c, depth + 1, child_space);
            }
        }
    }

    /// All the character data of the element `href` names (`resolve_tref_text`).
    fn trefText(self: *TextBuilder, href: []const u8) !?[]const u8 {
        const doc = self.doc;
        const trimmed = std.mem.trim(u8, href, " \t\n\r");
        if (trimmed.len < 2 or trimmed[0] != '#') return null;
        const want = trimmed[1..];
        for (doc.nodes, 0..) |n, i| {
            if (n.kind != .element) continue;
            const v = doc.attribute(@intCast(i), null, "id") orelse continue;
            if (!std.mem.eql(u8, v, want)) continue;
            if (!isSvgElement(doc, @intCast(i))) return null;
            var out: std.ArrayList(u8) = .empty;
            try appendDescendantText(doc, @intCast(i), self.gpa, &out);
            return if (out.items.len == 0) null else out.items;
        }
        return null;
    }

    /// `trim_text_nodes`: removes the spaces left at the edges of the text
    /// nodes, as one run across the nodes.
    fn trimNodes(self: *TextBuilder) void {
        var nodes: std.ArrayList(*TextItem) = .empty;
        defer nodes.deinit(self.gpa);
        for (self.items.items) |*it| if (it.is_text) nodes.append(self.gpa, it) catch return;
        const list = nodes.items;
        if (list.len == 1) {
            if (self.text_space == .preserve) return;
            const t = &list[0].text;
            if (t.items.len == 1) {
                if (t.items[0] == ' ') t.clearRetainingCapacity();
            } else if (t.items.len > 1) {
                if (t.items[0] == ' ') _ = t.orderedRemove(0);
                if (t.items[t.items.len - 1] == ' ') _ = t.pop();
            }
            return;
        }
        if (list.len < 2) return;
        const len = list.len - 1;
        var last_non_empty: ?*TextItem = null;
        var i: usize = 0;
        while (i < len) : (i += 1) {
            var n1 = list[i];
            const n2 = list[i + 1];
            const depth1 = list[i].depth;
            const depth2 = n2.depth;
            if (n1.text.items.len == 0) if (last_non_empty) |n| {
                n1 = n;
            };
            const s1 = n1.space;
            const s2 = n2.space;
            const t1 = n1.text.items;
            const t2 = n2.text.items;
            const c1: ?u8 = if (t1.len > 0) t1[0] else null;
            const c2: ?u8 = if (t1.len > 0) t1[t1.len - 1] else null;
            const c3: ?u8 = if (t2.len > 0) t2[0] else null;
            const c4: ?u8 = if (t2.len > 0) t2[t2.len - 1] else null;

            if (depth1 < depth2) {
                if (c3 == ' ' and s2 == .default) _ = n2.text.orderedRemove(0);
            } else if (c2 == ' ' and c2 == c3) {
                if (s1 == .default and s2 == .default) {
                    _ = n1.text.pop();
                } else if (s1 == .preserve and s2 == .default) {
                    _ = n2.text.orderedRemove(0);
                }
            }

            const is_first = i == 0;
            const is_last = i == len - 1;
            if (is_first and c1 == ' ' and s1 == .default and n1.text.items.len != 0) {
                _ = n1.text.orderedRemove(0);
            } else if (is_last and c4 == ' ' and n2.text.items.len != 0 and s2 == .default) {
                _ = n2.text.pop();
            }

            if (is_last and c2 == ' ' and n1.text.items.len != 0 and n2.text.items.len == 0 and
                n1.text.items[n1.text.items.len - 1] == ' ')
            {
                _ = n1.text.pop();
            }

            if (std.mem.trim(u8, n1.text.items, &std.ascii.whitespace).len != 0) last_non_empty = n1;
        }
    }
};

fn appendDescendantText(doc: *const xml.Document, id: xml.NodeId, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    var c = doc.node(id).first_child;
    while (c != xml.none) : (c = doc.node(c).next_sibling) {
        const n = doc.node(c);
        if (n.kind == .text) try out.appendSlice(gpa, n.name) else if (n.kind == .element) try appendDescendantText(doc, c, gpa, out);
    }
}

/// A `text` element with its content as svgtree normalizes it: whitespace
/// processed (`xml:space`), `tref` replaced by a `tspan` holding the text it
/// references, `a` as `tspan`, and the elements that cannot be in text
/// left out. lunasvg takes the text as written.
fn writeText(doc: *const xml.Document, id: xml.NodeId, gpa: Allocator, w: *Writer) Writer.Error!void {
    var space: XmlSpace = .default;
    var a = id;
    while (a != xml.none and doc.node(a).kind == .element) : (a = doc.node(a).parent) {
        if (doc.attribute(a, xml.ns_xml_uri, "space") != null) {
            space = xmlSpaceOf(doc, a, .default);
            break;
        }
    }
    var b: TextBuilder = .{ .doc = doc, .gpa = gpa, .text_space = space };
    b.collect(id, 0, space) catch return error.WriteFailed;
    b.trimNodes();

    try writeStartTag(doc, id, "text", false, .{}, w);
    var open: std.ArrayList([]const u8) = .empty;
    for (b.items.items) |it| {
        while (open.items.len >= it.depth) try w.print("</{s}>", .{open.pop().?});
        if (it.is_text) {
            try writeEscaped(w, it.text.items, false);
            continue;
        }
        try writeStartTag(doc, it.src, it.tag, false, .{}, w);
        open.append(gpa, it.tag) catch return error.WriteFailed;
    }
    while (open.pop()) |tag| try w.print("</{s}>", .{tag});
    try w.writeAll("</text>");
}

/// Every `style` element of the document (`text/css` or no type), in
/// document order, as one style sheet (usvg's `style_texts`).
fn writeStyleSheet(doc: *const xml.Document, w: *Writer) !void {
    var opened = false;
    for (doc.nodes, 0..) |n, i| {
        if (n.kind != .element or !std.mem.eql(u8, n.name, "style")) continue;
        if (doc.attribute(@intCast(i), null, "type")) |t| {
            if (t.len != 0 and !std.ascii.eqlIgnoreCase(t, "text/css")) continue;
        }
        if (!opened) {
            try w.writeAll("<style>");
            opened = true;
        }
        var c = n.first_child;
        while (c != xml.none) : (c = doc.node(c).next_sibling) {
            if (doc.node(c).kind == .text) try writeEscaped(w, doc.node(c).name, false);
        }
        try w.writeByte('\n');
    }
    if (opened) try w.writeAll("</style>");
}

test "lengths and view boxes" {
    try std.testing.expectEqual(Length{ .number = 10, .unit = .px }, parseLength("10px").?);
    try std.testing.expectEqual(Length{ .number = 50, .unit = .percent }, parseLength(" 50%").?);
    try std.testing.expectEqual(@as(?Length, null), parseLength("10 "));
    try std.testing.expectEqual(@as(?Length, null), parseLength("10q"));
    try std.testing.expectEqual(Length{ .number = 1, .unit = .em }, parseLength("1em").?);
    try std.testing.expectEqual(ViewBox{ .x = 0, .y = 0, .w = 10, .h = 20 }, parseViewBox("0,0 10 20").?);
    try std.testing.expectEqual(@as(?ViewBox, null), parseViewBox("0 0 0 20"));
    try std.testing.expectEqual(@as(?ViewBox, null), parseViewBox("0 0 10"));
}

test "text content: whitespace, tref and a" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const src =
        \\<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"><text id="r">Ref
        \\ text</text><text>  a  <tspan> b </tspan> c <a>link</a><g>dropped</g><tref xlink:href="#r"/></text><text xml:space="preserve"> x  y </text></svg>
    ;
    var err: xml.Error = undefined;
    const doc = try xml.parse(arena.allocator(), src, &err);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try serialize(&doc, rootSvg(&doc), .{ .allocator = gpa }, &out.writer);
    try std.testing.expectEqualStrings(
        "<svg><text id=\"r\">Ref text</text>" ++
            "<text>a <tspan>b</tspan> c <tspan>link</tspan><tspan xlink:href=\"#r\">Ref text</tspan></text>" ++
            "<text xml:space=\"preserve\"> x  y </text></svg>",
        out.written(),
    );
}
