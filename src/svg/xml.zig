//! A port of roxmltree 0.21 (the XML parser usvg uses), with `allow_dtd`:
//! the same well-formedness checks, entity expansion (internal DTD entities
//! with the same loop limits), namespace resolution, attribute value and
//! line-end normalization, and the same error messages and positions.
//!
//! The tree keeps elements and text (comments and processing instructions
//! are checked, then dropped: nothing downstream reads them).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const ns_xml_uri = "http://www.w3.org/XML/1998/namespace";
const ns_xmlns_uri = "http://www.w3.org/2000/xmlns/";

pub const NodeId = u32;
pub const none: NodeId = std.math.maxInt(NodeId);

pub const Node = struct {
    kind: Kind,
    parent: NodeId = none,
    first_child: NodeId = none,
    last_child: NodeId = none,
    next_sibling: NodeId = none,
    /// Element: the namespace URI (null: no namespace).
    ns: ?[]const u8 = null,
    /// Element: the local name. Text: the text.
    name: []const u8 = "",
    /// Element: its attributes, `attrs[attr_start..attr_end]`.
    attr_start: u32 = 0,
    attr_end: u32 = 0,

    pub const Kind = enum { root, element, text };
};

pub const Attr = struct {
    ns: ?[]const u8,
    local: []const u8,
    value: []const u8,
};

pub const Document = struct {
    nodes: []Node,
    attrs: []Attr,

    pub fn root(self: *const Document) NodeId {
        _ = self;
        return 0;
    }

    pub fn node(self: *const Document, id: NodeId) *const Node {
        return &self.nodes[id];
    }

    pub fn attributes(self: *const Document, id: NodeId) []const Attr {
        const n = self.nodes[id];
        return self.attrs[n.attr_start..n.attr_end];
    }

    /// The value of the attribute `local` with no namespace (or the one of
    /// `ns`).
    pub fn attribute(self: *const Document, id: NodeId, ns: ?[]const u8, local: []const u8) ?[]const u8 {
        for (self.attributes(id)) |a| {
            if (std.mem.eql(u8, a.local, local) and eqlOpt(a.ns, ns)) return a.value;
        }
        return null;
    }
};

fn eqlOpt(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

/// A row and column (1-based), as roxmltree's `TextPos`.
pub const TextPos = struct {
    row: u32,
    col: u32,

    pub fn format(self: TextPos, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}:{d}", .{ self.row, self.col });
    }
};

/// roxmltree's `Error`; `format` gives its `Display` text.
pub const Error = union(enum) {
    invalid_xml_prefix_uri: TextPos,
    unexpected_xml_uri: TextPos,
    unexpected_xmlns_uri: TextPos,
    invalid_element_name_prefix: TextPos,
    duplicated_namespace: Named,
    unknown_namespace: Named,
    unexpected_close_tag: struct { expected: []const u8, actual: []const u8, pos: TextPos },
    unexpected_entity_close_tag: TextPos,
    unknown_entity_reference: Named,
    malformed_entity_reference: TextPos,
    entity_reference_loop: TextPos,
    invalid_attribute_value: TextPos,
    duplicated_attribute: Named,
    no_root_node,
    unclosed_root_node,
    unexpected_declaration: TextPos,
    nodes_limit_reached,
    invalid_name: TextPos,
    non_xml_char: struct { c: u21, pos: TextPos },
    invalid_char: struct { expected: u8, actual: u8, pos: TextPos },
    invalid_char2: struct { expected: []const u8, actual: u8, pos: TextPos },
    invalid_string: struct { expected: []const u8, pos: TextPos },
    invalid_external_id: TextPos,
    invalid_comment: TextPos,
    invalid_character_data: TextPos,
    unknown_token: TextPos,
    unexpected_end_of_stream,

    pub const Named = struct { name: []const u8, pos: TextPos };

    pub fn format(self: Error, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .invalid_xml_prefix_uri => |p| try w.print("'xml' namespace prefix mapped to wrong URI at {f}", .{p}),
            .unexpected_xml_uri => |p| try w.print("the 'xml' namespace URI is used for not 'xml' prefix at {f}", .{p}),
            .unexpected_xmlns_uri => |p| try w.print("the 'xmlns' URI is used at {f}, but it must not be declared", .{p}),
            .invalid_element_name_prefix => |p| try w.print("the 'xmlns' prefix is used at {f}, but it must not be", .{p}),
            .duplicated_namespace => |n| try w.print("namespace '{s}' at {f} is already defined", .{ n.name, n.pos }),
            .unknown_namespace => |n| try w.print("an unknown namespace prefix '{s}' at {f}", .{ n.name, n.pos }),
            .unexpected_close_tag => |e| try w.print("expected '{s}' tag, not '{s}' at {f}", .{ e.expected, e.actual, e.pos }),
            .unexpected_entity_close_tag => |p| try w.print("unexpected close tag at {f}", .{p}),
            .malformed_entity_reference => |p| try w.print("malformed entity reference at {f}", .{p}),
            .unknown_entity_reference => |n| try w.print("unknown entity reference '{s}' at {f}", .{ n.name, n.pos }),
            .entity_reference_loop => |p| try w.print("a possible entity reference loop is detected at {f}", .{p}),
            .invalid_attribute_value => |p| try w.print("unescaped '<' found at {f}", .{p}),
            .duplicated_attribute => |n| try w.print("attribute '{s}' at {f} is already defined", .{ n.name, n.pos }),
            .no_root_node => try w.writeAll("the document does not have a root node"),
            .unclosed_root_node => try w.writeAll("the root node was opened but never closed"),
            .unexpected_declaration => |p| try w.print("unexpected XML declaration at {f}", .{p}),
            .nodes_limit_reached => try w.writeAll("nodes limit reached"),
            .invalid_name => |p| try w.print("invalid name token at {f}", .{p}),
            .non_xml_char => |e| {
                try w.writeAll("a non-XML character ");
                try writeDebugChar(w, e.c);
                try w.print(" found at {f}", .{e.pos});
            },
            .invalid_char => |e| {
                try w.writeAll("expected '");
                try writeLatin1(w, e.expected);
                try w.writeAll("' not '");
                try writeLatin1(w, e.actual);
                try w.print("' at {f}", .{e.pos});
            },
            .invalid_char2 => |e| {
                try w.print("expected {s} not '", .{e.expected});
                try writeLatin1(w, e.actual);
                try w.print("' at {f}", .{e.pos});
            },
            .invalid_string => |e| try w.print("expected '{s}' at {f}", .{ e.expected, e.pos }),
            .invalid_external_id => |p| try w.print("invalid ExternalID at {f}", .{p}),
            .invalid_comment => |p| try w.print("comment at {f} contains '--'", .{p}),
            .invalid_character_data => |p| try w.print("']]>' at {f} is not allowed inside a character data", .{p}),
            .unknown_token => |p| try w.print("unknown token at {f}", .{p}),
            .unexpected_end_of_stream => try w.writeAll("unexpected end of stream"),
        }
    }
};

/// Rust's `byte as char`, printed: the code point of the byte's value.
fn writeLatin1(w: *std.Io.Writer, b: u8) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(b, &buf) catch unreachable;
    try w.writeAll(buf[0..n]);
}

/// Rust's `{:?}` of a `char` (only non-XML characters get here: controls,
/// U+FFFE and U+FFFF).
fn writeDebugChar(w: *std.Io.Writer, c: u21) !void {
    switch (c) {
        0 => try w.writeAll("'\\0'"),
        '\t' => try w.writeAll("'\\t'"),
        '\n' => try w.writeAll("'\\n'"),
        '\r' => try w.writeAll("'\\r'"),
        else => try w.print("'\\u{{{x}}}'", .{c}),
    }
}

pub const ParseError = error{ OutOfMemory, Xml };

/// Parses `text` (valid UTF-8). On `error.Xml`, `err` says why.
pub fn parse(arena: Allocator, text: []const u8, err: *Error) ParseError!Document {
    var p: Parser = .{ .arena = arena, .text = text, .err = err };
    try p.nodes.append(arena, .{ .kind = .root });
    // The `xml` prefix is always bound.
    try p.pushNs("xml", ns_xml_uri);
    try p.parent_prefixes.append(arena, "");
    try p.document();

    var has_element = false;
    var c = p.nodes.items[0].first_child;
    while (c != none) : (c = p.nodes.items[c].next_sibling) {
        if (p.nodes.items[c].kind == .element) has_element = true;
    }
    if (!has_element) return p.fail(.no_root_node);
    if (p.parent_prefixes.items.len > 1) return p.fail(.unclosed_root_node);
    return .{ .nodes = p.nodes.items, .attrs = p.attrs.items };
}

// --- characters ----------------------------------------------------------------

fn isSpace(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == '\r';
}

fn isNameStartByte(b: u8) bool {
    return std.ascii.isAlphabetic(b) or b == ':' or b == '_';
}

fn isNameByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == ':' or b == '_' or b == '-' or b == '.';
}

fn isNameStart(c: u21) bool {
    if (c <= 128) return isNameStartByte(@intCast(c));
    return switch (c) {
        0xC0...0xD6, 0xD8...0xF6, 0xF8...0x2FF, 0x370...0x37D, 0x37F...0x1FFF, 0x200C...0x200D, 0x2070...0x218F, 0x2C00...0x2FEF, 0x3001...0xD7FF, 0xF900...0xFDCF, 0xFDF0...0xFFFD, 0x10000...0xEFFFF => true,
        else => false,
    };
}

fn isName(c: u21) bool {
    if (c <= 128) return isNameByte(@intCast(c));
    return switch (c) {
        0xB7, 0xC0...0xD6, 0xD8...0xF6, 0xF8...0x2FF, 0x300...0x36F, 0x370...0x37D, 0x37F...0x1FFF, 0x200C...0x200D, 0x203F...0x2040, 0x2070...0x218F, 0x2C00...0x2FEF, 0x3001...0xD7FF, 0xF900...0xFDCF, 0xFDF0...0xFFFD, 0x10000...0xEFFFF => true,
        else => false,
    };
}

fn isXmlChar(c: u21) bool {
    if (c < 0x20) return isSpace(@intCast(c));
    return c != 0xFFFF and c != 0xFFFE;
}

/// The code point at `text[pos..]` and its length (the input is valid UTF-8).
fn decode(text: []const u8, pos: usize) struct { c: u21, len: u3 } {
    const len = std.unicode.utf8ByteSequenceLength(text[pos]) catch return .{ .c = 0xFFFD, .len = 1 };
    const c = std.unicode.utf8Decode(text[pos..][0..len]) catch return .{ .c = 0xFFFD, .len = 1 };
    return .{ .c = c, .len = len };
}

// --- the stream --------------------------------------------------------------------

const Fail = error{ OutOfMemory, Xml };

const Stream = struct {
    /// The whole document (positions are reported against it).
    text: []const u8,
    pos: usize,
    end: usize,

    fn atEnd(s: *const Stream) bool {
        return s.pos >= s.end;
    }

    fn startsWith(s: *const Stream, prefix: []const u8) bool {
        return std.mem.startsWith(u8, s.text[s.pos..s.end], prefix);
    }

    fn startsWithSpace(s: *const Stream) bool {
        return !s.atEnd() and isSpace(s.text[s.pos]);
    }

    fn skipSpaces(s: *Stream) void {
        while (s.startsWithSpace()) s.pos += 1;
    }

    fn tryConsume(s: *Stream, c: u8) bool {
        if (!s.atEnd() and s.text[s.pos] == c) {
            s.pos += 1;
            return true;
        }
        return false;
    }

    fn skipBytesWhile(s: *Stream, comptime f: fn (u8) bool) void {
        while (!s.atEnd() and f(s.text[s.pos])) s.pos += 1;
    }

    fn skipUntilByte(s: *Stream, b: u8) void {
        while (!s.atEnd() and s.text[s.pos] != b) s.pos += 1;
    }
};

/// roxmltree's `gen_text_pos_from`: the row, and the column in characters.
fn textPos(text: []const u8, pos_in: usize) TextPos {
    const end = @min(pos_in, text.len);
    var row: u32 = 1;
    for (text[0..end]) |b| {
        if (b == '\n') row += 1;
    }
    var col: u32 = 1;
    var i = end;
    while (i > 0) {
        i -= 1;
        const b = text[i];
        if (b & 0xC0 == 0x80) continue; // a continuation byte
        if (b == '\n') break;
        col += 1;
    }
    return .{ .row = row, .col = col };
}

// --- the parser --------------------------------------------------------------------

const Entity = struct { name: []const u8, start: usize, end: usize };
const Namespace = struct { name: ?[]const u8, uri: []const u8 };

const TempAttr = struct {
    prefix: []const u8,
    local: []const u8,
    value: []const u8,
    start: usize,
};

const TagName = struct {
    prefix: []const u8 = "",
    name: []const u8 = "",
    pos: usize = 0,
    prefix_pos: usize = 0,
};

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    err: *Error,
    nodes: std.ArrayList(Node) = .empty,
    attrs: std.ArrayList(Attr) = .empty,
    /// Namespaces in tree order (roxmltree's `tree_order`; values are not
    /// deduplicated, which does not change any result).
    namespaces: std.ArrayList(Namespace) = .empty,
    namespace_start_idx: usize = 1,
    /// Each element's namespace range: indices into `namespaces`.
    element_ns: std.ArrayList([2]u32) = .empty,
    current_attrs: std.ArrayList(TempAttr) = .empty,
    parent_prefixes: std.ArrayList([]const u8) = .empty,
    entities: std.ArrayList(Entity) = .empty,
    parent_id: NodeId = 0,
    tag_name: TagName = .{},
    loop_depth: u8 = 0,
    loop_refs: u8 = 0,

    fn fail(self: *Parser, e: Error) error{Xml} {
        self.err.* = e;
        return error.Xml;
    }

    fn posAt(self: *const Parser, pos: usize) TextPos {
        return textPos(self.text, pos);
    }

    fn pushNs(self: *Parser, name: ?[]const u8, uri: []const u8) !void {
        if (self.namespaces.items.len > std.math.maxInt(u16)) return self.fail(.nodes_limit_reached);
        try self.namespaces.append(self.arena, .{ .name = name, .uri = uri });
    }

    fn nsExists(self: *const Parser, start: usize, prefix: ?[]const u8) bool {
        for (self.namespaces.items[start..]) |n| {
            if (eqlOpt(n.name, prefix)) return true;
        }
        return false;
    }

    // --- stream helpers that can fail ------------------------------------------

    fn curr(self: *Parser, s: *const Stream) Fail!u8 {
        if (s.atEnd()) return self.fail(.unexpected_end_of_stream);
        return s.text[s.pos];
    }

    fn consumeByte(self: *Parser, s: *Stream, c: u8) Fail!void {
        const b = try self.curr(s);
        if (b != c) return self.fail(.{ .invalid_char = .{ .expected = c, .actual = b, .pos = self.posAt(s.pos) } });
        s.pos += 1;
    }

    fn skipString(self: *Parser, s: *Stream, comptime str: []const u8) Fail!void {
        if (!s.startsWith(str)) return self.fail(.{ .invalid_string = .{ .expected = str, .pos = self.posAt(s.pos) } });
        s.pos += str.len;
    }

    fn consumeSpaces(self: *Parser, s: *Stream) Fail!void {
        if (s.atEnd()) return self.fail(.unexpected_end_of_stream);
        if (!s.startsWithSpace()) return self.fail(.{ .invalid_char2 = .{ .expected = "a whitespace", .actual = s.text[s.pos], .pos = self.posAt(s.pos) } });
        s.skipSpaces();
    }

    fn consumeQuote(self: *Parser, s: *Stream) Fail!u8 {
        const c = try self.curr(s);
        if (c == '\'' or c == '"') {
            s.pos += 1;
            return c;
        }
        return self.fail(.{ .invalid_char2 = .{ .expected = "a quote", .actual = c, .pos = self.posAt(s.pos) } });
    }

    fn consumeEq(self: *Parser, s: *Stream) Fail!void {
        s.skipSpaces();
        try self.consumeByte(s, '=');
        s.skipSpaces();
    }

    /// `skip_chars`: advances while `f` holds, checking each character is
    /// an XML one.
    fn skipChars(self: *Parser, s: *Stream, ctx: anytype, comptime f: fn (@TypeOf(ctx), *const Stream, u21) bool) Fail!void {
        while (!s.atEnd()) {
            const d = decode(s.text, s.pos);
            if (!isXmlChar(d.c)) return self.fail(.{ .non_xml_char = .{ .c = d.c, .pos = self.posAt(s.pos) } });
            if (!f(ctx, s, d.c)) break;
            s.pos += d.len;
        }
    }

    fn skipName(self: *Parser, s: *Stream) Fail!void {
        const start = s.pos;
        if (s.atEnd()) return;
        const first = decode(s.text, s.pos);
        if (!isNameStart(first.c)) return self.fail(.{ .invalid_name = self.posAt(start) });
        s.pos += first.len;
        while (!s.atEnd()) {
            const d = decode(s.text, s.pos);
            if (!isName(d.c)) break;
            s.pos += d.len;
        }
    }

    fn consumeName(self: *Parser, s: *Stream) Fail![]const u8 {
        const start = s.pos;
        try self.skipName(s);
        if (s.pos == start) return self.fail(.{ .invalid_name = self.posAt(start) });
        return s.text[start..s.pos];
    }

    fn consumeQName(self: *Parser, s: *Stream) Fail!struct { []const u8, []const u8 } {
        const start = s.pos;
        var splitter: ?usize = null;
        while (!s.atEnd()) {
            const b = s.text[s.pos];
            if (b < 128) {
                if (b == ':') {
                    if (splitter == null) {
                        splitter = s.pos;
                        s.pos += 1;
                    } else return self.fail(.{ .invalid_name = self.posAt(start) });
                } else if (isNameByte(b)) {
                    s.pos += 1;
                } else break;
            } else {
                const d = decode(s.text, s.pos);
                if (!isName(d.c)) break;
                s.pos += d.len;
            }
        }
        var prefix: []const u8 = s.text[start..start];
        var local: []const u8 = s.text[start..s.pos];
        if (splitter) |sp| {
            prefix = s.text[start..sp];
            local = s.text[sp + 1 .. s.pos];
        }
        if (prefix.len > 0 and !startsWithNameStart(prefix)) return self.fail(.{ .invalid_name = self.posAt(start) });
        if (!startsWithNameStart(local)) return self.fail(.{ .invalid_name = self.posAt(start) });
        return .{ prefix, local };
    }

    fn startsWithNameStart(name: []const u8) bool {
        if (name.len == 0) return false;
        if (name[0] < 128) return isNameStartByte(name[0]);
        return isNameStart(decode(name, 0).c);
    }

    // --- the grammar (tokenizer.rs) --------------------------------------------

    fn document(self: *Parser) Fail!void {
        var s: Stream = .{ .text = self.text, .pos = 0, .end = self.text.len };
        try self.declaration(&s);
        try self.misc(&s);
        s.skipSpaces();
        if (s.startsWith("<!DOCTYPE")) {
            try self.doctype(&s);
            try self.misc(&s);
        }
        s.skipSpaces();
        if (!s.atEnd() and s.text[s.pos] == '<') {
            if (try self.element(&s)) try self.content(&s);
        }
        try self.misc(&s);
        if (!s.atEnd()) return self.fail(.{ .unknown_token = self.posAt(s.pos) });
    }

    fn misc(self: *Parser, s: *Stream) Fail!void {
        while (!s.atEnd()) {
            s.skipSpaces();
            if (s.startsWith("<!--")) {
                try self.comment(s);
            } else if (s.startsWith("<?")) {
                try self.pi(s);
            } else break;
        }
    }

    fn declSpaces(self: *Parser, s: *Stream) Fail!void {
        if (s.startsWithSpace()) {
            s.skipSpaces();
        } else if (!s.startsWith("?>") and !s.atEnd()) {
            return self.fail(.{ .invalid_char2 = .{ .expected = "a whitespace", .actual = s.text[s.pos], .pos = self.posAt(s.pos) } });
        }
    }

    fn declaration(self: *Parser, s: *Stream) Fail!void {
        if (s.startsWith("\xEF\xBB\xBF")) s.pos += 3;
        if (!s.startsWith("<?xml ")) return;
        s.pos += 5;
        try self.declSpaces(s);
        if (!s.startsWith("version")) return self.skipString(s, "version");
        try self.declAttribute(s);
        try self.declSpaces(s);
        if (s.startsWith("encoding")) {
            try self.declAttribute(s);
            try self.declSpaces(s);
        }
        if (s.startsWith("standalone")) try self.declAttribute(s);
        s.skipSpaces();
        try self.skipString(s, "?>");
    }

    fn declAttribute(self: *Parser, s: *Stream) Fail!void {
        _ = try self.consumeQName(s);
        try self.consumeEq(s);
        const quote = try self.consumeQuote(s);
        try self.skipChars(s, quote, struct {
            fn f(q: u8, _: *const Stream, c: u21) bool {
                return c != q and c != '<';
            }
        }.f);
        try self.consumeByte(s, quote);
    }

    fn comment(self: *Parser, s: *Stream) Fail!void {
        const start = s.pos;
        s.pos += 4;
        const text_start = s.pos;
        try self.skipChars(s, {}, struct {
            fn f(_: void, st: *const Stream, c: u21) bool {
                return !(c == '-' and st.startsWith("-->"));
            }
        }.f);
        const text = s.text[text_start..s.pos];
        try self.skipString(s, "-->");
        if (std.mem.indexOf(u8, text, "--") != null or std.mem.endsWith(u8, text, "-"))
            return self.fail(.{ .invalid_comment = self.posAt(start) });
    }

    fn pi(self: *Parser, s: *Stream) Fail!void {
        if (s.startsWith("<?xml ")) return self.fail(.{ .unexpected_declaration = self.posAt(s.pos) });
        s.pos += 2;
        _ = try self.consumeName(s);
        s.skipSpaces();
        try self.skipChars(s, {}, struct {
            fn f(_: void, st: *const Stream, c: u21) bool {
                return !(c == '?' and st.startsWith("?>"));
            }
        }.f);
        try self.skipString(s, "?>");
    }

    fn doctype(self: *Parser, s: *Stream) Fail!void {
        const start = s.pos;
        // doctypedecl ::= '<!DOCTYPE' S Name (S ExternalID)? S? ('[' intSubset ']' S?)? '>'
        s.pos += 9;
        try self.consumeSpaces(s);
        try self.skipName(s);
        s.skipSpaces();
        _ = try self.externalId(s);
        s.skipSpaces();
        const c = try self.curr(s);
        if (c != '[' and c != '>') return self.fail(.{ .invalid_char2 = .{ .expected = "'[' or '>'", .actual = c, .pos = self.posAt(s.pos) } });
        s.skipSpaces();
        if (try self.curr(s) == '>') {
            s.pos += 1;
            return;
        }
        s.pos += 1; // [
        while (!s.atEnd()) {
            s.skipSpaces();
            if (s.startsWith("<!ENTITY")) {
                try self.entityDecl(s);
            } else if (s.startsWith("<!--")) {
                try self.comment(s);
            } else if (s.startsWith("<?")) {
                try self.pi(s);
            } else if (s.startsWith("]")) {
                s.pos += 1;
                s.skipSpaces();
                if (s.atEnd()) return self.fail(.unexpected_end_of_stream);
                const b = s.text[s.pos];
                if (b == '>') {
                    s.pos += 1;
                    break;
                }
                return self.fail(.{ .invalid_char2 = .{ .expected = "'>'", .actual = b, .pos = self.posAt(s.pos) } });
            } else if (s.startsWith("<!ELEMENT") or s.startsWith("<!ATTLIST") or s.startsWith("<!NOTATION")) {
                s.skipUntilByte('>');
                if (s.atEnd()) return self.fail(.{ .unknown_token = self.posAt(start) });
                s.pos += 1;
            } else {
                return self.fail(.{ .unknown_token = self.posAt(s.pos) });
            }
        }
    }

    /// ExternalID ::= 'SYSTEM' S SystemLiteral | 'PUBLIC' S PubidLiteral S SystemLiteral
    fn externalId(self: *Parser, s: *Stream) Fail!bool {
        if (!(s.startsWith("SYSTEM") or s.startsWith("PUBLIC"))) return false;
        const is_system = s.startsWith("SYSTEM");
        s.pos += 6;
        try self.consumeSpaces(s);
        var quote = try self.consumeQuote(s);
        s.skipUntilByte(quote);
        try self.consumeByte(s, quote);
        if (!is_system) {
            try self.consumeSpaces(s);
            quote = try self.consumeQuote(s);
            s.skipUntilByte(quote);
            try self.consumeByte(s, quote);
        }
        return true;
    }

    fn entityDecl(self: *Parser, s: *Stream) Fail!void {
        s.pos += 8;
        try self.consumeSpaces(s);
        var is_ge = true;
        if (s.tryConsume('%')) {
            try self.consumeSpaces(s);
            is_ge = false;
        }
        const name = try self.consumeName(s);
        try self.consumeSpaces(s);
        const c = try self.curr(s);
        switch (c) {
            '"', '\'' => {
                const quote = try self.consumeQuote(s);
                const start = s.pos;
                s.skipUntilByte(quote);
                const end = s.pos;
                try self.consumeByte(s, quote);
                try self.entities.append(self.arena, .{ .name = name, .start = start, .end = end });
            },
            'S', 'P' => {
                if (!try self.externalId(s)) return self.fail(.{ .invalid_external_id = self.posAt(s.pos) });
                if (is_ge) {
                    s.skipSpaces();
                    if (s.startsWith("NDATA")) {
                        s.pos += 5;
                        try self.consumeSpaces(s);
                        try self.skipName(s);
                    }
                }
                // No entity resolver: the entity is discarded.
            },
            else => return self.fail(.{ .invalid_char2 = .{ .expected = "a quote, SYSTEM or PUBLIC", .actual = c, .pos = self.posAt(s.pos) } }),
        }
        s.skipSpaces();
        try self.consumeByte(s, '>');
    }

    /// The start tag: `<` Name (S Attribute)* S? (`>` | `/>`). Returns
    /// whether the element is open (has content to parse).
    fn element(self: *Parser, s: *Stream) Fail!bool {
        const start = s.pos;
        s.pos += 1;
        const prefix, const local = try self.consumeQName(s);
        try self.elementStart(prefix, local, start);
        while (!s.atEnd()) {
            const has_space = s.startsWithSpace();
            s.skipSpaces();
            const tok_start = s.pos;
            switch (try self.curr(s)) {
                '/' => {
                    s.pos += 1;
                    try self.consumeByte(s, '>');
                    try self.elementEnd(.empty, tok_start);
                    return false;
                },
                '>' => {
                    s.pos += 1;
                    try self.elementEnd(.open, tok_start);
                    return true;
                },
                else => {
                    if (!has_space) try self.consumeSpaces(s);
                    const aprefix, const alocal = try self.consumeQName(s);
                    try self.consumeEq(s);
                    const quote = try self.consumeQuote(s);
                    const value_start = s.pos;
                    // memchr2(quote, '<') over the rest of the stream.
                    while (!s.atEnd() and s.text[s.pos] != quote and s.text[s.pos] != '<') s.pos += 1;
                    if (s.atEnd()) return self.fail(.unexpected_end_of_stream);
                    const value = s.text[value_start..s.pos];
                    var i: usize = 0;
                    while (i < value.len) {
                        const d = decode(value, i);
                        if (!isXmlChar(d.c)) return self.fail(.{ .non_xml_char = .{ .c = d.c, .pos = self.posAt(value_start + i) } });
                        i += d.len;
                    }
                    try self.consumeByte(s, quote);
                    try self.attribute(tok_start, aprefix, alocal, value_start, value);
                },
            }
        }
        return false;
    }

    /// content ::= CharData? ((element | Reference | CDSect | PI | Comment) CharData?)*
    /// Iterative: `depth` counts the elements opened in this call, and a
    /// close tag at depth 0 ends it (roxmltree recurses instead).
    fn content(self: *Parser, s: *Stream) Fail!void {
        var depth: usize = 0;
        while (!s.atEnd()) {
            if (s.text[s.pos] != '<') {
                try self.textToken(s);
                continue;
            }
            if (s.pos + 1 >= s.end) return self.fail(.{ .unknown_token = self.posAt(s.pos) });
            switch (s.text[s.pos + 1]) {
                '!' => {
                    if (s.startsWith("<!--")) {
                        try self.comment(s);
                    } else if (s.startsWith("<![CDATA[")) {
                        try self.cdata(s);
                    } else return self.fail(.{ .unknown_token = self.posAt(s.pos) });
                },
                '?' => try self.pi(s),
                '/' => {
                    const start = s.pos;
                    s.pos += 2;
                    const prefix, const local = try self.consumeQName(s);
                    s.skipSpaces();
                    try self.consumeByte(s, '>');
                    try self.closeElement(prefix, local, start);
                    if (depth == 0) return;
                    depth -= 1;
                },
                else => {
                    if (try self.element(s)) depth += 1;
                },
            }
        }
    }

    fn cdata(self: *Parser, s: *Stream) Fail!void {
        s.pos += 9;
        const start = s.pos;
        try self.skipChars(s, {}, struct {
            fn f(_: void, st: *const Stream, c: u21) bool {
                return !(c == ']' and st.startsWith("]]>"));
            }
        }.f);
        const text = s.text[start..s.pos];
        try self.skipString(s, "]]>");
        // `\r\n` and `\r` become `\n`.
        if (std.mem.indexOfScalar(u8, text, '\r') == null) return self.appendText(text);
        var buf: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\r') {
                try buf.append(self.arena, '\n');
                if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
            } else try buf.append(self.arena, text[i]);
        }
        try self.appendText(buf.items);
    }

    fn textToken(self: *Parser, s: *Stream) Fail!void {
        const start = s.pos;
        try self.skipChars(s, {}, struct {
            fn f(_: void, _: *const Stream, c: u21) bool {
                return c != '<';
            }
        }.f);
        const text = s.text[start..s.pos];
        if (std.mem.indexOfScalar(u8, text, '>') != null and std.mem.indexOf(u8, text, "]]>") != null)
            return self.fail(.{ .invalid_character_data = self.posAt(s.pos) });
        try self.processText(start, s.pos);
    }

    // --- tree building (parse.rs) ------------------------------------------------

    fn appendNode(self: *Parser, n: Node) !NodeId {
        if (self.nodes.items.len >= std.math.maxInt(u32) - 1) return self.fail(.nodes_limit_reached);
        const id: NodeId = @intCast(self.nodes.items.len);
        var new = n;
        new.parent = self.parent_id;
        try self.nodes.append(self.arena, new);
        const parent = &self.nodes.items[self.parent_id];
        if (parent.last_child != none) {
            self.nodes.items[parent.last_child].next_sibling = id;
        } else parent.first_child = id;
        parent.last_child = id;
        return id;
    }

    fn appendText(self: *Parser, text: []const u8) !void {
        if (text.len == 0) return;
        _ = try self.appendNode(.{ .kind = .text, .name = text });
    }

    fn elementStart(self: *Parser, prefix: []const u8, local: []const u8, start: usize) !void {
        if (std.mem.eql(u8, prefix, "xmlns")) return self.fail(.{ .invalid_element_name_prefix = self.posAt(start + 1) });
        self.tag_name = .{ .prefix = prefix, .name = local, .pos = start, .prefix_pos = start + 1 };
    }

    fn attribute(self: *Parser, start: usize, prefix: []const u8, local: []const u8, value_start: usize, raw: []const u8) !void {
        const value = try self.normalizeAttribute(value_start, value_start + raw.len);
        if (std.mem.eql(u8, prefix, "xmlns")) {
            if (std.mem.eql(u8, value, ns_xmlns_uri)) return self.fail(.{ .unexpected_xmlns_uri = self.posAt(start) });
            const is_xml_ns_uri = std.mem.eql(u8, value, ns_xml_uri);
            if (std.mem.eql(u8, local, "xml")) {
                if (!is_xml_ns_uri) return self.fail(.{ .invalid_xml_prefix_uri = self.posAt(start) });
            } else if (is_xml_ns_uri) return self.fail(.{ .unexpected_xml_uri = self.posAt(start) });
            if (self.nsExists(self.namespace_start_idx, local)) return self.fail(.{ .duplicated_namespace = .{ .name = local, .pos = self.posAt(start) } });
            if (!is_xml_ns_uri) try self.pushNs(local, value);
        } else if (std.mem.eql(u8, local, "xmlns")) {
            if (std.mem.eql(u8, value, ns_xml_uri)) return self.fail(.{ .unexpected_xml_uri = self.posAt(start) });
            if (std.mem.eql(u8, value, ns_xmlns_uri)) return self.fail(.{ .unexpected_xmlns_uri = self.posAt(start) });
            try self.pushNs(null, value);
        } else {
            try self.current_attrs.append(self.arena, .{ .prefix = prefix, .local = local, .value = value, .start = start });
        }
    }

    const End = enum { empty, open };

    /// The namespaces in scope for the element being closed: the parent's,
    /// plus (shadowing them) the ones it declares. roxmltree's
    /// `resolve_namespaces`.
    fn resolveNamespaces(self: *Parser) ![2]u32 {
        const parent_ns: [2]u32 = if (self.nodes.items[self.parent_id].kind == .element)
            self.element_ns.items[self.parent_id]
        else
            .{ 0, 0 };
        if (self.nodes.items[self.parent_id].kind == .element) {
            if (self.namespace_start_idx == self.namespaces.items.len) return parent_ns;
            var i = parent_ns[0];
            while (i < parent_ns[1]) : (i += 1) {
                const n = self.namespaces.items[i];
                if (!self.nsExists(self.namespace_start_idx, n.name)) try self.namespaces.append(self.arena, n);
            }
        }
        return .{ @intCast(self.namespace_start_idx), @intCast(self.namespaces.items.len) };
    }

    fn nsByPrefix(self: *Parser, range: [2]u32, prefix_pos: usize, prefix: []const u8) !?[]const u8 {
        const want: ?[]const u8 = if (prefix.len == 0) null else prefix;
        for (self.namespaces.items[range[0]..range[1]]) |n| {
            if (eqlOpt(n.name, want)) return n.uri;
        }
        if (prefix.len > 0) return self.fail(.{ .unknown_namespace = .{ .name = prefix, .pos = self.posAt(prefix_pos) } });
        return null;
    }

    fn elementEnd(self: *Parser, end: End, tok_start: usize) !void {
        _ = tok_start;
        const namespaces = try self.resolveNamespaces();
        self.namespace_start_idx = self.namespaces.items.len;

        // resolve_attributes
        const attr_start: u32 = @intCast(self.attrs.items.len);
        for (self.current_attrs.items) |a| {
            const ns: ?[]const u8 = if (std.mem.eql(u8, a.prefix, "xml"))
                ns_xml_uri
            else if (a.prefix.len == 0)
                null
            else
                try self.nsByPrefix(namespaces, a.start, a.prefix);
            for (self.attrs.items[attr_start..]) |prev| {
                if (std.mem.eql(u8, prev.local, a.local) and eqlOpt(prev.ns, ns))
                    return self.fail(.{ .duplicated_attribute = .{ .name = a.local, .pos = self.posAt(a.start) } });
            }
            try self.attrs.append(self.arena, .{ .ns = ns, .local = a.local, .value = a.value });
        }
        self.current_attrs.clearRetainingCapacity();

        const tag_ns = try self.nsByPrefix(namespaces, self.tag_name.prefix_pos, self.tag_name.prefix);
        const id = try self.appendNode(.{
            .kind = .element,
            .ns = tag_ns,
            .name = self.tag_name.name,
            .attr_start = attr_start,
            .attr_end = @intCast(self.attrs.items.len),
        });
        try self.element_ns.resize(self.arena, self.nodes.items.len);
        self.element_ns.items[id] = namespaces;
        if (end == .open) {
            self.parent_id = id;
            try self.parent_prefixes.append(self.arena, self.tag_name.prefix);
        }
    }

    fn closeElement(self: *Parser, prefix: []const u8, local: []const u8, start: usize) !void {
        if (self.tag_name.name.len == 0) return self.fail(.{ .unexpected_entity_close_tag = self.posAt(start) });
        // (roxmltree resolves the namespaces and attributes of the last
        // start tag again here; that has no effect once it is closed.)
        self.namespace_start_idx = self.namespaces.items.len;
        const parent = self.nodes.items[self.parent_id];
        const parent_prefix = self.parent_prefixes.items[self.parent_prefixes.items.len - 1];
        if (parent.kind == .element) {
            if (!std.mem.eql(u8, prefix, parent_prefix) or !std.mem.eql(u8, local, parent.name)) {
                return self.fail(.{ .unexpected_close_tag = .{
                    .expected = try qname(self.arena, parent_prefix, parent.name),
                    .actual = try qname(self.arena, prefix, local),
                    .pos = self.posAt(start),
                } });
            }
        }
        if (parent.parent == none) return self.fail(.{ .unexpected_entity_close_tag = self.posAt(start) });
        self.parent_id = parent.parent;
        _ = self.parent_prefixes.pop();
    }

    // --- entities and normalization ---------------------------------------------

    fn incDepth(self: *Parser, s: *const Stream) !void {
        if (self.loop_depth < 10) {
            self.loop_depth += 1;
        } else return self.fail(.{ .entity_reference_loop = self.posAt(s.pos) });
    }

    fn decDepth(self: *Parser) void {
        if (self.loop_depth > 0) self.loop_depth -= 1;
        if (self.loop_depth == 0) self.loop_refs = 0;
    }

    fn incReferences(self: *Parser, s: *const Stream) !void {
        if (self.loop_depth == 0) return;
        if (self.loop_refs == std.math.maxInt(u8)) return self.fail(.{ .entity_reference_loop = self.posAt(s.pos) });
        self.loop_refs += 1;
    }

    const Reference = union(enum) { char: u21, entity: []const u8 };

    /// `consume_reference`: null when malformed.
    fn consumeReference(s: *Stream) ?Reference {
        if (!s.tryConsume('&')) return null;
        var reference: Reference = undefined;
        if (s.tryConsume('#')) {
            const hex = s.tryConsume('x');
            const start = s.pos;
            if (hex) s.skipBytesWhile(std.ascii.isHex) else s.skipBytesWhile(std.ascii.isDigit);
            const digits = s.text[start..s.pos];
            const n = std.fmt.parseInt(u32, digits, if (hex) 16 else 10) catch return null;
            var c: u21 = 0xFFFD;
            if (n <= 0x10FFFF and !(n >= 0xD800 and n <= 0xDFFF)) c = @intCast(n);
            if (!isXmlChar(c)) return null;
            reference = .{ .char = c };
        } else {
            const start = s.pos;
            // consume_name, without the error.
            if (s.atEnd()) return null;
            const first = decode(s.text, s.pos);
            if (!isNameStart(first.c)) return null;
            s.pos += first.len;
            while (!s.atEnd()) {
                const d = decode(s.text, s.pos);
                if (!isName(d.c)) break;
                s.pos += d.len;
            }
            const name = s.text[start..s.pos];
            reference = if (std.mem.eql(u8, name, "quot"))
                .{ .char = '"' }
            else if (std.mem.eql(u8, name, "amp"))
                .{ .char = '&' }
            else if (std.mem.eql(u8, name, "apos"))
                .{ .char = '\'' }
            else if (std.mem.eql(u8, name, "lt"))
                .{ .char = '<' }
            else if (std.mem.eql(u8, name, "gt"))
                .{ .char = '>' }
            else
                .{ .entity = name };
        }
        if (!s.tryConsume(';')) return null;
        return reference;
    }

    fn findEntity(self: *const Parser, name: []const u8) ?Entity {
        for (self.entities.items) |e| {
            if (std.mem.eql(u8, e.name, name)) return e;
        }
        return null;
    }

    fn normalizeAttribute(self: *Parser, start: usize, end: usize) ![]const u8 {
        const raw = self.text[start..end];
        if (std.mem.indexOfAny(u8, raw, "&\t\n\r") == null) return raw;
        var buf: std.ArrayList(u8) = .empty;
        try self.normalizeAttributeInto(start, end, &buf);
        return buf.items;
    }

    fn normalizeAttributeInto(self: *Parser, start: usize, end: usize, buf: *std.ArrayList(u8)) Fail!void {
        var s: Stream = .{ .text = self.text, .pos = start, .end = end };
        while (!s.atEnd()) {
            const c = s.text[s.pos];
            if (c != '&') {
                s.pos += 1;
                const next: ?u8 = if (s.atEnd()) null else s.text[s.pos];
                // push_from_attr
                if (c == '\r' and next == '\n') continue;
                try buf.append(self.arena, if (c == '\n' or c == '\r' or c == '\t') ' ' else c);
                continue;
            }
            const ref_start = s.pos;
            const reference = consumeReference(&s) orelse return self.fail(.{ .malformed_entity_reference = self.posAt(ref_start) });
            switch (reference) {
                .char => |ch| {
                    var tmp: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(ch, &tmp) catch unreachable;
                    for (tmp[0..n]) |b| {
                        if (self.loop_depth > 0) {
                            if (b == '<') return self.fail(.{ .invalid_attribute_value = self.posAt(ref_start) });
                            try buf.append(self.arena, if (b == '\n' or b == '\r' or b == '\t') ' ' else b);
                        } else try buf.append(self.arena, b);
                    }
                },
                .entity => |name| {
                    const e = self.findEntity(name) orelse return self.fail(.{ .unknown_entity_reference = .{ .name = name, .pos = self.posAt(ref_start) } });
                    try self.incReferences(&s);
                    try self.incDepth(&s);
                    try self.normalizeAttributeInto(e.start, e.end, buf);
                    self.decDepth();
                },
            }
        }
    }

    /// `push_from_text`: `\r\n` and a lone `\r` become `\n`.
    fn pushFromText(self: *Parser, buf: *std.ArrayList(u8), c: u8, at_end: bool) !void {
        const items = buf.items;
        if (items.len > 0 and items[items.len - 1] == '\r') {
            items[items.len - 1] = '\n';
            if (at_end and c == '\r') {
                try buf.append(self.arena, '\n');
            } else if (c != '\n') try buf.append(self.arena, c);
        } else if (at_end and c == '\r') {
            try buf.append(self.arena, '\n');
        } else try buf.append(self.arena, c);
    }

    fn processText(self: *Parser, start: usize, end: usize) Fail!void {
        const text = self.text[start..end];
        if (std.mem.indexOfAny(u8, text, "&\r") == null) return self.appendText(text);

        var buf: std.ArrayList(u8) = .empty;
        var is_as_is = false;
        var s: Stream = .{ .text = self.text, .pos = start, .end = end };
        while (!s.atEnd()) {
            const c = s.text[s.pos];
            if (c != '&') {
                s.pos += 1;
                if (is_as_is) {
                    try buf.append(self.arena, c);
                    is_as_is = false;
                } else try self.pushFromText(&buf, c, s.atEnd());
                continue;
            }
            const ref_start = s.pos;
            const reference = consumeReference(&s) orelse return self.fail(.{ .malformed_entity_reference = self.posAt(ref_start) });
            switch (reference) {
                .char => |ch| {
                    var tmp: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(ch, &tmp) catch unreachable;
                    for (tmp[0..n]) |b| {
                        if (self.loop_depth > 0) {
                            try self.pushFromText(&buf, b, s.atEnd());
                        } else {
                            try buf.append(self.arena, b);
                            is_as_is = true;
                        }
                    }
                },
                .entity => |name| {
                    const e = self.findEntity(name) orelse return self.fail(.{ .unknown_entity_reference = .{ .name = name, .pos = self.posAt(ref_start) } });
                    is_as_is = false;
                    if (buf.items.len > 0) {
                        try self.appendText(buf.items);
                        buf = .empty;
                    }
                    try self.incReferences(&s);
                    try self.incDepth(&s);
                    var es: Stream = .{ .text = self.text, .pos = e.start, .end = e.end };
                    const prev_tag = self.tag_name;
                    self.tag_name = .{};
                    try self.content(&es);
                    self.tag_name = prev_tag;
                    buf.clearRetainingCapacity();
                    self.decDepth();
                },
            }
        }
        if (buf.items.len > 0) try self.appendText(buf.items);
    }
};

fn qname(arena: Allocator, prefix: []const u8, local: []const u8) ![]const u8 {
    if (prefix.len == 0) return local;
    return std.fmt.allocPrint(arena, "{s}:{s}", .{ prefix, local });
}

// --- tests ----------------------------------------------------------------------

fn expectError(text: []const u8, message: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var err: Error = undefined;
    if (parse(arena_state.allocator(), text, &err)) |_| {
        std.debug.print("parsed: {s}\n", .{text});
        return error.TestExpectedError;
    } else |e| {
        try std.testing.expectEqual(error.Xml, e);
        var buf: [256]u8 = undefined;
        try std.testing.expectEqualStrings(message, try std.fmt.bufPrint(&buf, "{f}", .{err}));
    }
}

test "well-formed documents" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var err: Error = undefined;
    const doc = try parse(arena,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE svg [ <!ENTITY ns "http://www.w3.org/2000/svg"> <!ENTITY r "<rect width='1'/>"> ]>
        \\<!-- c -->
        \\<svg xmlns="&ns;" xmlns:x="http://www.w3.org/1999/xlink" a="1&#x20;&lt;2&#10;"><g x:href="#a">t&amp;&r;u</g><![CDATA[c<d]]></svg>
    , &err);
    const svg = doc.node(0).first_child;
    try std.testing.expectEqualStrings("svg", doc.node(svg).name);
    try std.testing.expectEqualStrings("http://www.w3.org/2000/svg", doc.node(svg).ns.?);
    try std.testing.expectEqualStrings("1 <2\n", doc.attribute(svg, null, "a").?);
    const g = doc.node(svg).first_child;
    try std.testing.expectEqualStrings("#a", doc.attribute(g, "http://www.w3.org/1999/xlink", "href").?);
    const t = doc.node(g).first_child;
    try std.testing.expectEqualStrings("t&", doc.node(t).name);
    const rect = doc.node(t).next_sibling;
    try std.testing.expectEqualStrings("rect", doc.node(rect).name);
    try std.testing.expectEqualStrings("http://www.w3.org/2000/svg", doc.node(rect).ns.?);
    try std.testing.expectEqualStrings("u", doc.node(doc.node(rect).next_sibling).name);
    try std.testing.expectEqualStrings("c<d", doc.node(doc.node(g).next_sibling).name);
}

// Expected messages: roxmltree 0.21.1 itself.
test "roxmltree errors" {
    try expectError("", "the document does not have a root node");
    try expectError("<svg>", "the root node was opened but never closed");
    try expectError("<svg></g>", "expected 'svg' tag, not 'g' at 1:6");
    try expectError("<svg a='1' a='2'/>", "attribute 'a' at 1:12 is already defined");
    try expectError("<svg x:a='1'/>", "an unknown namespace prefix 'x' at 1:6");
    try expectError("<svg>&foo;</svg>", "unknown entity reference 'foo' at 1:6");
    try expectError("<svg>&#xZZ;</svg>", "malformed entity reference at 1:6");
    try expectError("<svg a=1/>", "expected a quote not '1' at 1:8");
    try expectError("<svg><!-- a -- b --></svg>", "comment at 1:6 contains '--'");
    try expectError("<svg/><svg/>", "unknown token at 1:7");
    try expectError("<svg>]]></svg>", "']]>' at 1:9 is not allowed inside a character data");
    try expectError("<svg>\x01</svg>", "a non-XML character '\\u{1}' found at 1:6");
    try expectError("<svg a='\x01'/>", "a non-XML character '\\u{1}' found at 1:9");
    try expectError("<1svg/>", "invalid name token at 1:2");
    try expectError("<svg\n  a='1'b='2'/>", "expected a whitespace not 'b' at 2:8");
    try expectError("<?xml version='1.0'?><?xml version='1.0'?><svg/>", "unexpected XML declaration at 1:22");
    try expectError("<?xml encoding='UTF-8'?><svg/>", "expected 'version' at 1:7");
    try expectError("<xmlns:svg/>", "the 'xmlns' prefix is used at 1:2, but it must not be");
    try expectError("<svg xmlns:a='x' xmlns:a='y'/>", "namespace 'a' at 1:18 is already defined");
    try expectError("<svg xmlns:xml='x'/>", "'xml' namespace prefix mapped to wrong URI at 1:6");
    try expectError("<svg xmlns='http://www.w3.org/2000/xmlns/'/>", "the 'xmlns' URI is used at 1:6, but it must not be declared");
    try expectError("<!DOCTYPE svg [<!ENTITY a '&b;'><!ENTITY b '&a;'>]><svg>&a;</svg>", "a possible entity reference loop is detected at 1:48");
    try expectError("<!DOCTYPE svg [<!ENTITY p '</p>'>]><svg>&p;</svg>", "unexpected close tag at 1:28");
    try expectError("<svg", "the document does not have a root node");
    try expectError("<svg a='1", "unexpected end of stream");
    try expectError("<svg>é\x01</svg>", "a non-XML character '\\u{1}' found at 1:7");
}
