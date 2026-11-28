//! Appearance streams for text boxes, with their fonts embedded.
//!
//! poppler writes FreeText annotations without an appearance stream and
//! can only name a standard font for them, so other viewers would draw
//! every text box in Helvetica. After poppler saves, embed() appends an
//! incremental update that gives each text box a Form XObject drawn with
//! the box's own font, laid out by Pango exactly as Folio shows it, with
//! the glyphs it uses subset and embedded by HarfBuzz.
const std = @import("std");
const c = @import("c");
const annotations = @import("annotations.zig");
const freetext = @import("freetext.zig");
const layout = @import("layout.zig");

const Annot = annotations.Annot;
const Allocator = std.mem.Allocator;

pub const Error = error{ OutOfMemory, ReadFailed, WriteFailed, Unsupported, FontFailed };

// ----- reading PDF syntax -----

fn isWs(b: u8) bool {
    return b == 0 or b == 9 or b == 10 or b == 12 or b == 13 or b == 32;
}

fn isDelim(b: u8) bool {
    return switch (b) {
        '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => true,
        else => false,
    };
}

fn skipWs(buf: []const u8, start: usize) usize {
    var i = start;
    while (i < buf.len) {
        if (isWs(buf[i])) {
            i += 1;
        } else if (buf[i] == '%') {
            while (i < buf.len and buf[i] != '\n' and buf[i] != '\r') i += 1;
        } else break;
    }
    return i;
}

fn regularEnd(buf: []const u8, start: usize) usize {
    var i = start;
    while (i < buf.len and !isWs(buf[i]) and !isDelim(buf[i])) i += 1;
    return i;
}

fn isInt(tok: []const u8) bool {
    if (tok.len == 0) return false;
    for (tok) |b| if (!std.ascii.isDigit(b)) return false;
    return true;
}

/// The end of the value at or after start.
fn skipValue(buf: []const u8, start: usize) Error!usize {
    var i = skipWs(buf, start);
    if (i >= buf.len) return error.Unsupported;
    switch (buf[i]) {
        '<' => {
            if (i + 1 < buf.len and buf[i + 1] == '<') {
                i += 2;
                while (true) {
                    i = skipWs(buf, i);
                    if (i + 1 >= buf.len) return error.Unsupported;
                    if (buf[i] == '>' and buf[i + 1] == '>') return i + 2;
                    i = try skipValue(buf, i);
                }
            }
            const e = std.mem.indexOfScalarPos(u8, buf, i, '>') orelse return error.Unsupported;
            return e + 1;
        },
        '(' => {
            var depth: usize = 0;
            while (i < buf.len) : (i += 1) {
                switch (buf[i]) {
                    '\\' => i += 1,
                    '(' => depth += 1,
                    ')' => {
                        depth -= 1;
                        if (depth == 0) return i + 1;
                    },
                    else => {},
                }
            }
            return error.Unsupported;
        },
        '[' => {
            i += 1;
            while (true) {
                i = skipWs(buf, i);
                if (i >= buf.len) return error.Unsupported;
                if (buf[i] == ']') return i + 1;
                i = try skipValue(buf, i);
            }
        },
        '/' => return regularEnd(buf, i + 1),
        ')', '>', ']', '{', '}' => return error.Unsupported,
        else => {
            const e = regularEnd(buf, i);
            if (e == i) return error.Unsupported;
            // An indirect reference: "num gen R".
            if (isInt(buf[i..e])) {
                const j = skipWs(buf, e);
                const k = regularEnd(buf, j);
                if (k > j and isInt(buf[j..k])) {
                    const l = skipWs(buf, k);
                    if (l < buf.len and buf[l] == 'R' and (l + 1 == buf.len or isWs(buf[l + 1]) or isDelim(buf[l + 1]))) return l + 1;
                }
            }
            return e;
        },
    }
}

const Entry = struct { key: []const u8, val: []const u8 };

/// The entries of the dictionary at or after start; slices point into buf.
fn dictEntries(arena: Allocator, buf: []const u8, start: usize) Error![]Entry {
    var i = skipWs(buf, start);
    if (i + 1 >= buf.len or buf[i] != '<' or buf[i + 1] != '<') return error.Unsupported;
    i += 2;
    var list: std.ArrayList(Entry) = .empty;
    while (true) {
        i = skipWs(buf, i);
        if (i + 1 >= buf.len) return error.Unsupported;
        if (buf[i] == '>' and buf[i + 1] == '>') break;
        if (buf[i] != '/') return error.Unsupported;
        const ke = regularEnd(buf, i + 1);
        const vs = skipWs(buf, ke);
        const ve = try skipValue(buf, vs);
        try list.append(arena, .{ .key = buf[i + 1 .. ke], .val = buf[vs..ve] });
        i = ve;
    }
    return list.items;
}

fn get(entries: []const Entry, key: []const u8) ?[]const u8 {
    for (entries) |e| if (std.mem.eql(u8, e.key, key)) return e.val;
    return null;
}

const Obj = struct { num: u32, gen: u16, val: []const u8, end: usize };

/// Parse "num gen obj value [stream ... endstream] endobj" at start.
fn parseObj(arena: Allocator, buf: []const u8, start: usize) Error!Obj {
    var i = skipWs(buf, start);
    const ne = regularEnd(buf, i);
    if (!isInt(buf[i..ne])) return error.Unsupported;
    const num = std.fmt.parseInt(u32, buf[i..ne], 10) catch return error.Unsupported;
    i = skipWs(buf, ne);
    const ge = regularEnd(buf, i);
    if (!isInt(buf[i..ge])) return error.Unsupported;
    const gen = std.fmt.parseInt(u16, buf[i..ge], 10) catch return error.Unsupported;
    i = skipWs(buf, ge);
    if (!std.mem.startsWith(u8, buf[i..], "obj")) return error.Unsupported;
    const vs = skipWs(buf, i + 3);
    const ve = try skipValue(buf, vs);
    i = skipWs(buf, ve);
    if (std.mem.startsWith(u8, buf[i..], "stream")) {
        i += 6;
        if (i < buf.len and buf[i] == '\r') i += 1;
        if (i < buf.len and buf[i] == '\n') i += 1;
        const entries = try dictEntries(arena, buf, vs);
        const len_raw = std.mem.trim(u8, get(entries, "Length") orelse "", " \t\r\n");
        const n = std.fmt.parseInt(usize, len_raw, 10) catch std.math.maxInt(usize);
        if (n <= buf.len - i and std.mem.startsWith(u8, buf[skipWs(buf, i + n)..], "endstream")) {
            i = skipWs(buf, i + n);
        } else {
            i = std.mem.indexOfPos(u8, buf, i, "endstream") orelse return error.Unsupported;
        }
        i = skipWs(buf, i + 9);
    }
    if (!std.mem.startsWith(u8, buf[i..], "endobj")) return error.Unsupported;
    return .{ .num = num, .gen = gen, .val = buf[vs..ve], .end = i + 6 };
}

fn parseNum(tok: []const u8) ?f64 {
    const t = std.mem.trim(u8, tok, " \t\r\n");
    if (t.len == 0) return null;
    var buf: [40]u8 = undefined;
    // Reals such as ".5" and "-.5".
    const s = if (t[0] == '.') std.fmt.bufPrint(&buf, "0{s}", .{t}) catch return null else if (t.len > 1 and t[0] == '-' and t[1] == '.') std.fmt.bufPrint(&buf, "-0{s}", .{t[1..]}) catch return null else t;
    return std.fmt.parseFloat(f64, s) catch null;
}

/// A /Rect value as [x1 y1 x2 y2] with x1 <= x2 and y1 <= y2.
fn parseRect(val: []const u8) ?[4]f64 {
    const t = std.mem.trim(u8, val, " \t\r\n");
    if (t.len < 2 or t[0] != '[' or t[t.len - 1] != ']') return null;
    var out: [4]f64 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, t[1 .. t.len - 1], " \t\r\n");
    while (it.next()) |tok| {
        if (n == 4) return null;
        out[n] = parseNum(tok) orelse return null;
        n += 1;
    }
    if (n != 4) return null;
    return .{ @min(out[0], out[2]), @min(out[1], out[3]), @max(out[0], out[2]), @max(out[1], out[3]) };
}

fn hexVal(b: u8) ?u8 {
    return switch (b) {
        '0'...'9' => b - '0',
        'a'...'f' => b - 'a' + 10,
        'A'...'F' => b - 'A' + 10,
        else => null,
    };
}

/// A PDF text string (literal or hex) as UTF-8.
fn decodeString(arena: Allocator, raw: []const u8) Error![]const u8 {
    var bytes: std.ArrayList(u8) = .empty;
    if (raw.len >= 2 and raw[0] == '<') {
        var hi: ?u8 = null;
        for (raw[1..]) |b| {
            if (b == '>') break;
            const v = hexVal(b) orelse continue;
            if (hi) |h| {
                try bytes.append(arena, h * 16 + v);
                hi = null;
            } else hi = v;
        }
        if (hi) |h| try bytes.append(arena, h * 16);
    } else if (raw.len >= 2 and raw[0] == '(') {
        const body = raw[1 .. raw.len - 1];
        var i: usize = 0;
        while (i < body.len) : (i += 1) {
            const b = body[i];
            if (b != '\\' or i + 1 >= body.len) {
                try bytes.append(arena, b);
                continue;
            }
            i += 1;
            const e = body[i];
            switch (e) {
                'n' => try bytes.append(arena, '\n'),
                'r' => try bytes.append(arena, '\r'),
                't' => try bytes.append(arena, '\t'),
                'b' => try bytes.append(arena, 8),
                'f' => try bytes.append(arena, 12),
                '\r' => {
                    if (i + 1 < body.len and body[i + 1] == '\n') i += 1;
                },
                '\n' => {},
                '0'...'7' => {
                    var v: u32 = e - '0';
                    var k: usize = 0;
                    while (k < 2 and i + 1 < body.len and body[i + 1] >= '0' and body[i + 1] <= '7') : (k += 1) {
                        i += 1;
                        v = v * 8 + (body[i] - '0');
                    }
                    try bytes.append(arena, @truncate(v));
                },
                else => try bytes.append(arena, e),
            }
        }
    } else return "";
    const b = bytes.items;
    var out: std.ArrayList(u8) = .empty;
    var enc: [4]u8 = undefined;
    if (b.len >= 2 and b[0] == 0xfe and b[1] == 0xff) {
        var i: usize = 2;
        while (i + 1 < b.len) : (i += 2) {
            var cp: u21 = @as(u21, b[i]) << 8 | b[i + 1];
            if (cp >= 0xd800 and cp < 0xdc00 and i + 3 < b.len) {
                const lo: u21 = @as(u21, b[i + 2]) << 8 | b[i + 3];
                if (lo >= 0xdc00 and lo < 0xe000) {
                    cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
                    i += 2;
                }
            }
            const n = std.unicode.utf8Encode(cp, &enc) catch continue;
            try out.appendSlice(arena, enc[0..n]);
        }
    } else {
        for (b) |ch| {
            const n = std.unicode.utf8Encode(ch, &enc) catch continue;
            try out.appendSlice(arena, enc[0..n]);
        }
    }
    return out.items;
}

const Trailer = struct { entries: []Entry, xref_stream: bool, offset: u64 };

/// The trailer of the last cross-reference section, which must lie in
/// the update that starts at base.
fn findTrailer(arena: Allocator, tail: []const u8, base: u64) Error!Trailer {
    const sx = std.mem.lastIndexOf(u8, tail, "startxref") orelse return error.Unsupported;
    const ns = skipWs(tail, sx + 9);
    const ne = regularEnd(tail, ns);
    const off = std.fmt.parseInt(u64, tail[ns..ne], 10) catch return error.Unsupported;
    if (off < base or off - base >= tail.len) return error.Unsupported;
    const at: usize = @intCast(off - base);
    if (std.mem.startsWith(u8, tail[at..], "xref")) {
        const t = std.mem.indexOfPos(u8, tail, at, "trailer") orelse return error.Unsupported;
        return .{ .entries = try dictEntries(arena, tail, t + 7), .xref_stream = false, .offset = off };
    }
    const obj = try parseObj(arena, tail, at);
    return .{ .entries = try dictEntries(arena, obj.val, 0), .xref_stream = true, .offset = off };
}

// ----- files -----

fn readFrom(arena: Allocator, file: *c.GFile, base: u64) Error![]u8 {
    const is = c.g_file_read(file, null, null) orelse return error.ReadFailed;
    defer c.g_object_unref(is);
    if (c.g_seekable_seek(@ptrCast(is), @intCast(base), c.G_SEEK_SET, null, null) == 0) return error.ReadFailed;
    var list: std.ArrayList(u8) = .empty;
    var chunk: [65536]u8 = undefined;
    while (true) {
        const n = c.g_input_stream_read(@ptrCast(is), &chunk, chunk.len, null, null);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try list.appendSlice(arena, chunk[0..@intCast(n)]);
    }
    return list.items;
}

fn appendTo(file: *c.GFile, bytes: []const u8) Error!void {
    const os = c.g_file_append_to(file, c.G_FILE_CREATE_NONE, null, null) orelse return error.WriteFailed;
    defer c.g_object_unref(os);
    var written: c.gsize = 0;
    if (c.g_output_stream_write_all(@ptrCast(os), bytes.ptr, bytes.len, &written, null, null) == 0) return error.WriteFailed;
    if (c.g_output_stream_close(@ptrCast(os), null, null) == 0) return error.WriteFailed;
}

// ----- writing PDF objects -----

const XEntry = struct { num: u32, gen: u16, off: u64 };

const Out = struct {
    arena: Allocator,
    buf: std.ArrayList(u8) = .empty,
    /// File offset of buf[0].
    start: u64,
    xref: std.ArrayList(XEntry) = .empty,

    fn print(self: *Out, comptime fmt: []const u8, args: anytype) Error!void {
        try self.buf.print(self.arena, fmt, args);
    }

    fn write(self: *Out, bytes: []const u8) Error!void {
        try self.buf.appendSlice(self.arena, bytes);
    }

    fn pos(self: *const Out) u64 {
        return self.start + self.buf.items.len;
    }

    fn begin(self: *Out, num: u32, gen: u16) Error!void {
        try self.xref.append(self.arena, .{ .num = num, .gen = gen, .off = self.pos() });
        try self.print("{d} {d} obj\n", .{ num, gen });
    }

    fn end(self: *Out) Error!void {
        try self.write("\nendobj\n");
    }

    /// A stream object; dict holds the entries besides /Length.
    fn stream(self: *Out, num: u32, dict: []const u8, data: []const u8) Error!void {
        try self.begin(num, 0);
        try self.print("<< {s} /Length {d} >>\nstream\n", .{ dict, data.len });
        try self.write(data);
        try self.write("\nendstream");
        try self.end();
    }
};

/// A PDF name for s, without the slash.
fn appendName(arena: Allocator, out: *std.ArrayList(u8), s: []const u8) Error!void {
    for (s) |b| {
        if (b < '!' or b > '~' or isDelim(b) or b == '#') {
            try out.print(arena, "#{X:0>2}", .{b});
        } else try out.append(arena, b);
    }
}

/// A PDF name with its #xx escapes decoded, cut to fit buf.
pub fn decodeName(buf: []u8, name: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < name.len and n < buf.len) : (n += 1) {
        if (name[i] == '#' and i + 2 < name.len) {
            if (hexVal(name[i + 1])) |hi| if (hexVal(name[i + 2])) |lo| {
                buf[n] = hi * 16 + lo;
                i += 3;
                continue;
            };
        }
        buf[n] = name[i];
        i += 1;
    }
    return buf[0..n];
}

fn rgb(arena: Allocator, color: u32) Error![]const u8 {
    const f = struct {
        fn ch(v: u32) f64 {
            return @as(f64, @floatFromInt(v & 0xff)) / 255.0;
        }
    }.ch;
    return std.fmt.allocPrint(arena, "{d:.3} {d:.3} {d:.3}", .{ f(color >> 16), f(color >> 8), f(color) });
}

// ----- fonts -----

/// One glyph of a text box: font index, original glyph id and the pen
/// position in points from the top-left of the text (y on the baseline).
const Glyph = struct { font: u32, gid: u32, x: f64, y: f64 };

/// The layout of Pango's PangoGlyphInfo, which has a bit field.
const GlyphInfo = extern struct { glyph: u32, width: i32, x_offset: i32, y_offset: i32, attr: u32 };
const empty_glyph: u32 = 0x0FFFFFFF;
const unknown_flag: u32 = 0x10000000;

const FontUse = struct {
    face: *c.hb_face_t,
    coords: []const f32,
    /// Original glyph id to the text it stands for.
    gids: std.AutoArrayHashMapUnmanaged(u32, []const u8) = .empty,
    /// Original glyph id to the glyph id in the subset.
    new: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    obj: u32 = 0,
};

fn fontIndex(arena: Allocator, fonts: *std.ArrayList(FontUse), font: ?*c.PangoFont) Error!u32 {
    const hbf = c.pango_font_get_hb_font(font) orelse return error.FontFailed;
    const face = c.hb_font_get_face(hbf) orelse return error.FontFailed;
    var len: c_uint = 0;
    const ptr = c.hb_font_get_var_coords_design(hbf, &len);
    const coords: []const f32 = if (ptr != null and len > 0) ptr[0..len] else &.{};
    for (fonts.items, 0..) |fu, i| {
        if (fu.face == face and std.mem.eql(f32, fu.coords, coords)) return @intCast(i);
    }
    try fonts.append(arena, .{ .face = c.hb_face_reference(face).?, .coords = try arena.dupe(f32, coords) });
    return @intCast(fonts.items.len - 1);
}

/// Lay out the text of a box like freetext.draw does and collect its glyphs.
fn shape(arena: Allocator, fonts: *std.ArrayList(FontUse), a: Annot) Error![]Glyph {
    const surf = c.cairo_image_surface_create(c.CAIRO_FORMAT_A8, 1, 1);
    defer c.cairo_surface_destroy(surf);
    const cr = c.cairo_create(surf) orelse return error.FontFailed;
    defer c.cairo_destroy(cr);
    const lay = freetext.makeLayout(cr, a.contents, a.font_size, a.width, freetext.family(a)) orelse return error.FontFailed;
    defer c.g_object_unref(lay);
    const txt: [*]const u8 = @ptrCast(c.pango_layout_get_text(lay));
    const it = c.pango_layout_get_iter(lay) orelse return error.FontFailed;
    defer c.pango_layout_iter_free(it);
    var out: std.ArrayList(Glyph) = .empty;
    const scale: f64 = c.PANGO_SCALE;
    while (true) {
        if (c.pango_layout_iter_get_run_readonly(it)) |run| {
            var logical: c.PangoRectangle = undefined;
            c.pango_layout_iter_get_run_extents(it, null, &logical);
            const baseline = c.pango_layout_iter_get_baseline(it);
            const item = run.*.item;
            const gs = run.*.glyphs;
            const fi = try fontIndex(arena, fonts, item.*.analysis.font);
            const n: usize = @intCast(gs.*.num_glyphs);
            const infos: [*]const GlyphInfo = @ptrCast(@alignCast(gs.*.glyphs));
            const clusters: [*]const c_int = gs.*.log_clusters;
            const item_text = txt[@intCast(item.*.offset)..][0..@intCast(item.*.length)];
            var x: i64 = logical.x;
            for (0..n) |k| {
                const g = infos[k];
                defer x += g.width;
                if (g.glyph == empty_glyph or g.glyph & unknown_flag != 0) continue;
                try out.append(arena, .{
                    .font = fi,
                    .gid = g.glyph,
                    .x = @as(f64, @floatFromInt(x + g.x_offset)) / scale,
                    .y = @as(f64, @floatFromInt(baseline + g.y_offset)) / scale,
                });
                const gop = try fonts.items[fi].gids.getOrPut(arena, g.glyph);
                if (gop.found_existing) continue;
                // The text of the glyph's cluster, for copying text out of the PDF.
                const first = k == 0 or clusters[k - 1] != clusters[k];
                const cs: usize = @intCast(@max(0, clusters[k]));
                var ce: usize = item_text.len;
                for (0..n) |m| {
                    const cl: usize = @intCast(@max(0, clusters[m]));
                    if (cl > cs and cl < ce) ce = cl;
                }
                gop.value_ptr.* = if (first and cs <= ce) try arena.dupe(u8, item_text[cs..ce]) else "";
            }
        }
        if (c.pango_layout_iter_next_run(it) == 0) break;
    }
    return out.items;
}

fn tag(s: *const [4]u8) u32 {
    return @as(u32, s[0]) << 24 | @as(u32, s[1]) << 16 | @as(u32, s[2]) << 8 | s[3];
}

fn hasTable(face: *c.hb_face_t, name: *const [4]u8) bool {
    const blob = c.hb_face_reference_table(face, tag(name));
    defer c.hb_blob_destroy(blob);
    return c.hb_blob_get_length(blob) > 0;
}

/// Subset a font and write its Type0 font, CIDFont, descriptor, font
/// file and ToUnicode CMap; sets fu.obj and fu.new.
fn writeFont(arena: Allocator, o: *Out, fu: *FontUse, next: *u32) Error!void {
    const face = fu.face;
    const input = c.hb_subset_input_create_or_fail() orelse return error.FontFailed;
    defer c.hb_subset_input_destroy(input);
    const gset = c.hb_subset_input_glyph_set(input);
    c.hb_set_add(gset, 0);
    for (fu.gids.keys()) |g| c.hb_set_add(gset, g);
    c.hb_set_clear(c.hb_subset_input_unicode_set(input));
    const flags: c_uint = 0x1 | 0x200 | 0x4000 | 0x8000; // no hinting, no layout closure, CFF2 to CFF, identity CIDs
    c.hb_subset_input_set_flags(input, flags);
    if (c.hb_ot_var_has_data(face) != 0) {
        // Pin variable fonts to the instance Pango used.
        var count: c_uint = c.hb_ot_var_get_axis_count(face);
        const axes = try arena.alloc(c.hb_ot_var_axis_info_t, count);
        _ = c.hb_ot_var_get_axis_infos(face, 0, &count, axes.ptr);
        for (axes[0..count], 0..) |ax, k| {
            const v = if (k < fu.coords.len) fu.coords[k] else ax.default_value;
            _ = c.hb_subset_input_pin_axis_location(input, face, ax.tag, v);
        }
    }
    const plan = c.hb_subset_plan_create_or_fail(face, input) orelse return error.FontFailed;
    defer c.hb_subset_plan_destroy(plan);
    const sub = c.hb_subset_plan_execute_or_fail(plan) orelse return error.FontFailed;
    defer c.hb_face_destroy(sub);
    // PDF has no place for CFF2 outlines.
    if (hasTable(sub, "CFF2")) return error.FontFailed;
    const cff = hasTable(sub, "CFF ");
    const old_to_new = c.hb_subset_plan_old_to_new_glyph_mapping(plan);
    const new_to_old = c.hb_subset_plan_new_to_old_glyph_mapping(plan);
    for (fu.gids.keys()) |g| {
        const n = c.hb_map_get(old_to_new, g);
        if (n == 0xFFFFFFFF or n > 0xFFFF) return error.FontFailed;
        try fu.new.put(arena, g, n);
    }
    const blob = c.hb_face_reference_blob(sub);
    defer c.hb_blob_destroy(blob);
    var blen: c_uint = 0;
    const bdata = c.hb_blob_get_data(blob, &blen);
    if (bdata == null or blen == 0) return error.FontFailed;
    const font_bytes: []const u8 = @as([*]const u8, @ptrCast(bdata))[0..blen];

    // Metrics come from the original font at the same instance.
    const mf = c.hb_font_create(face) orelse return error.FontFailed;
    defer c.hb_font_destroy(mf);
    if (fu.coords.len > 0) c.hb_font_set_var_coords_design(mf, fu.coords.ptr, @intCast(fu.coords.len));
    const upem: f64 = @floatFromInt(@max(1, c.hb_face_get_upem(face)));
    const k = 1000 / upem;
    var ext: c.hb_font_extents_t = std.mem.zeroes(c.hb_font_extents_t);
    _ = c.hb_font_get_h_extents(mf, &ext);
    var cap: c.hb_position_t = 0;
    if (c.hb_ot_metrics_get_position(mf, tag("cpht"), &cap) == 0) cap = ext.ascender;
    var bbox = [4]f64{ 0, 0, 0, 0 };
    for (fu.gids.keys()) |g| {
        var ge: c.hb_glyph_extents_t = undefined;
        if (c.hb_font_get_glyph_extents(mf, g, &ge) == 0) continue;
        const x1: f64 = @floatFromInt(ge.x_bearing);
        const y2: f64 = @floatFromInt(ge.y_bearing);
        bbox = .{ @min(bbox[0], x1), @min(bbox[1], y2 + @as(f64, @floatFromInt(ge.height))), @max(bbox[2], x1 + @as(f64, @floatFromInt(ge.width))), @max(bbox[3], y2) };
    }

    // Name: a subset tag and the PostScript name.
    var nbuf: [128]u8 = undefined;
    var nlen: c_uint = nbuf.len;
    _ = c.hb_ot_name_get_utf8(face, 6, null, &nlen, &nbuf);
    var ps: std.ArrayList(u8) = .empty;
    for (nbuf[0..@min(nlen, nbuf.len)]) |b| if (std.ascii.isAlphanumeric(b) or b == '-' or b == '_') try ps.append(arena, b);
    if (ps.items.len == 0) try ps.appendSlice(arena, "Font");
    var h = std.hash.Wyhash.init(0);
    h.update(ps.items);
    for (fu.gids.keys()) |g| h.update(std.mem.asBytes(&g));
    var hv = h.final();
    var tag6: [6]u8 = undefined;
    for (&tag6) |*ch| {
        ch.* = 'A' + @as(u8, @intCast(hv % 26));
        hv /= 26;
    }
    const base_font = try std.fmt.allocPrint(arena, "{s}+{s}", .{ tag6, ps.items });

    const type0 = next.*;
    const cid = type0 + 1;
    const desc = type0 + 2;
    const file = type0 + 3;
    const cmap = type0 + 4;
    next.* += 5;
    fu.obj = type0;

    try o.begin(type0, 0);
    try o.print("<< /Type /Font /Subtype /Type0 /BaseFont /{s} /Encoding /Identity-H /DescendantFonts [{d} 0 R] /ToUnicode {d} 0 R >>", .{ base_font, cid, cmap });
    try o.end();

    try o.begin(cid, 0);
    try o.print("<< /Type /Font /Subtype /{s} /BaseFont /{s} /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor {d} 0 R /DW 1000 /W [0 [", .{ if (cff) "CIDFontType0" else "CIDFontType2", base_font, desc });
    const glyph_count = c.hb_face_get_glyph_count(sub);
    for (0..glyph_count) |ng| {
        const old = c.hb_map_get(new_to_old, @intCast(ng));
        const adv: f64 = if (old == 0xFFFFFFFF) 0 else @floatFromInt(c.hb_font_get_glyph_h_advance(mf, old));
        try o.print("{s}{d:.0}", .{ if (ng == 0) "" else " ", adv * k });
    }
    try o.write("]]");
    if (!cff) try o.write(" /CIDToGIDMap /Identity");
    try o.write(" >>");
    try o.end();

    try o.begin(desc, 0);
    try o.print("<< /Type /FontDescriptor /FontName /{s} /Flags 4 /FontBBox [{d:.0} {d:.0} {d:.0} {d:.0}] /ItalicAngle 0 /Ascent {d:.0} /Descent {d:.0} /CapHeight {d:.0} /StemV 80 /{s} {d} 0 R >>", .{
        base_font,
        bbox[0] * k,
        bbox[1] * k,
        bbox[2] * k,
        bbox[3] * k,
        @as(f64, @floatFromInt(ext.ascender)) * k,
        @as(f64, @floatFromInt(ext.descender)) * k,
        @as(f64, @floatFromInt(cap)) * k,
        if (cff) "FontFile3" else "FontFile2",
        file,
    });
    try o.end();

    const file_dict = if (cff) "/Subtype /OpenType" else try std.fmt.allocPrint(arena, "/Length1 {d}", .{font_bytes.len});
    try o.stream(file, file_dict, font_bytes);

    try o.stream(cmap, "", try toUnicode(arena, fu));
}

fn toUnicode(arena: Allocator, fu: *const FontUse) Error![]const u8 {
    var entries: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    var body: std.ArrayList(u8) = .empty;
    var it = fu.gids.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.len == 0) continue;
        const view = std.unicode.Utf8View.init(e.value_ptr.*) catch continue;
        var cps = view.iterator();
        try entries.print(arena, "<{X:0>4}> <", .{fu.new.get(e.key_ptr.*).?});
        while (cps.nextCodepoint()) |cp| {
            if (cp >= 0x10000) {
                const v = cp - 0x10000;
                try entries.print(arena, "{X:0>4}{X:0>4}", .{ 0xd800 + (v >> 10), 0xdc00 + (v & 0x3ff) });
            } else try entries.print(arena, "{X:0>4}", .{cp});
        }
        try entries.appendSlice(arena, ">\n");
        n += 1;
        if (n == 100) {
            try body.print(arena, "100 beginbfchar\n{s}endbfchar\n", .{entries.items});
            entries.clearRetainingCapacity();
            n = 0;
        }
    }
    if (n > 0) try body.print(arena, "{d} beginbfchar\n{s}endbfchar\n", .{ n, entries.items });
    return std.fmt.allocPrint(arena,
        \\/CIDInit /ProcSet findresource begin
        \\12 dict begin
        \\begincmap
        \\/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
        \\/CMapName /Adobe-Identity-UCS def
        \\/CMapType 2 def
        \\1 begincodespacerange
        \\<0000> <FFFF>
        \\endcodespacerange
        \\{s}endcmap
        \\CMapName currentdict /CMap defineresource pop
        \\end
        \\end
    , .{body.items});
}

// ----- text boxes -----

const Box = struct {
    obj: Obj,
    entries: []Entry,
    annot: Annot,
    rect: [4]f64,
    glyphs: []Glyph = &.{},
};

/// The text box that a FreeText annotation at rect (PDF coordinates)
/// was made from.
fn match(items: []const Annot, sizes: []const layout.Size, used: []const bool, rect: [4]f64, contents: []const u8) ?usize {
    var fallback: ?usize = null;
    for (items, 0..) |a, k| {
        if (used[k] or a.kind != .freetext or a.rects.len == 0 or a.page >= sizes.len) continue;
        const h = sizes[a.page].h;
        const r = a.rects[0];
        const want = [4]f64{ r.x1, h - r.y2, r.x2, h - r.y1 };
        var ok = true;
        for (want, rect) |x, y| {
            if (@abs(x - y) > 0.05) ok = false;
        }
        if (!ok) continue;
        if (std.mem.eql(u8, a.contents, contents)) return k;
        if (fallback == null) fallback = k;
    }
    return fallback;
}

fn writeAppearance(arena: Allocator, o: *Out, b: *const Box, fonts: []const FontUse, num: u32) Error!void {
    const a = b.annot;
    const w = b.rect[2] - b.rect[0];
    const h = b.rect[3] - b.rect[1];
    var cs: std.ArrayList(u8) = .empty;
    try cs.appendSlice(arena, "q\n");
    switch (a.box) {
        .none => {},
        .fill => try cs.print(arena, "{s} rg 0 0 {d:.3} {d:.3} re f\n", .{ try rgb(arena, annotations.tintOf(a.color)), w, h }),
        .border => try cs.print(arena, "{s} RG 1 w 0.5 0.5 {d:.3} {d:.3} re S\n", .{ try rgb(arena, a.color), w - 1, h - 1 }),
    }
    try cs.print(arena, "0 0 {d:.3} {d:.3} re W n\nBT\n{s} rg\n", .{ w, h, try rgb(arena, a.color) });
    const used = try arena.alloc(bool, fonts.len);
    @memset(used, false);
    var cur: ?u32 = null;
    for (b.glyphs) |g| {
        if (cur != g.font) {
            try cs.print(arena, "/F{d} {d:.2} Tf\n", .{ g.font, a.font_size });
            cur = g.font;
            used[g.font] = true;
        }
        const gid = fonts[g.font].new.get(g.gid) orelse continue;
        try cs.print(arena, "1 0 0 1 {d:.3} {d:.3} Tm <{X:0>4}> Tj\n", .{ freetext.pad + g.x, h - (freetext.pad + g.y), gid });
    }
    try cs.appendSlice(arena, "ET\nQ\n");
    var dict: std.ArrayList(u8) = .empty;
    try dict.print(arena, "/Type /XObject /Subtype /Form /BBox [0 0 {d:.3} {d:.3}] /Resources << /Font <<", .{ w, h });
    for (used, 0..) |u, i| if (u) try dict.print(arena, " /F{d} {d} 0 R", .{ i, fonts[i].obj });
    try dict.appendSlice(arena, " >> >>");
    try o.stream(num, dict.items, cs.items);
}

/// Write the annotation again with an appearance appended to its entries.
fn writeAnnot(arena: Allocator, o: *Out, b: *const Box, ap: u32) Error!void {
    try o.begin(b.obj.num, b.obj.gen);
    try o.write("<<");
    for (b.entries) |e| {
        if (std.mem.eql(u8, e.key, "DA") or std.mem.eql(u8, e.key, "AP")) continue;
        try o.print(" /{s} {s}", .{ e.key, e.val });
    }
    var name: std.ArrayList(u8) = .empty;
    try appendName(arena, &name, freetext.family(b.annot));
    try o.print(" /DA ({s} rg /{s} {d:.2} Tf) /AP << /N {d} 0 R >> >>", .{ try rgb(arena, b.annot.color), name.items, b.annot.font_size, ap });
    try o.end();
}

fn writeXref(arena: Allocator, o: *Out, trailer: Trailer, next: *u32) Error!void {
    const root = get(trailer.entries, "Root").?;
    var extra: std.ArrayList(u8) = .empty;
    try extra.print(arena, " /Root {s}", .{root});
    if (get(trailer.entries, "Info")) |v| try extra.print(arena, " /Info {s}", .{v});
    if (get(trailer.entries, "ID")) |v| try extra.print(arena, " /ID {s}", .{v});
    try extra.print(arena, " /Prev {d}", .{trailer.offset});
    const xref_off = o.pos();
    if (trailer.xref_stream) {
        const xnum = next.*;
        next.* += 1;
        try o.xref.append(arena, .{ .num = xnum, .gen = 0, .off = xref_off });
    }
    const list = o.xref.items;
    std.mem.sort(XEntry, list, {}, struct {
        fn lt(_: void, a: XEntry, b: XEntry) bool {
            return a.num < b.num;
        }
    }.lt);
    if (!trailer.xref_stream) {
        try o.write("xref\n");
        var i: usize = 0;
        while (i < list.len) {
            var j = i + 1;
            while (j < list.len and list[j].num == list[j - 1].num + 1) j += 1;
            try o.print("{d} {d}\n", .{ list[i].num, j - i });
            for (list[i..j]) |e| try o.print("{d:0>10} {d:0>5} n\r\n", .{ e.off, e.gen });
            i = j;
        }
        try o.print("trailer\n<< /Size {d}{s} >>\nstartxref\n{d}\n%%EOF\n", .{ next.*, extra.items, xref_off });
        return;
    }
    var index: std.ArrayList(u8) = .empty;
    var data: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < list.len) {
        var j = i + 1;
        while (j < list.len and list[j].num == list[j - 1].num + 1) j += 1;
        try index.print(arena, "{s}{d} {d}", .{ if (i == 0) "" else " ", list[i].num, j - i });
        for (list[i..j]) |e| {
            const off: u32 = @intCast(@min(e.off, std.math.maxInt(u32)));
            try data.appendSlice(arena, &.{ 1, @truncate(off >> 24), @truncate(off >> 16), @truncate(off >> 8), @truncate(off), @truncate(e.gen >> 8), @truncate(e.gen) });
        }
        i = j;
    }
    const xnum = next.* - 1;
    try o.print("{d} 0 obj\n<< /Type /XRef /Size {d} /W [1 4 2] /Index [{s}]{s} /Length {d} >>\nstream\n", .{ xnum, next.*, index.items, extra.items, data.items.len });
    try o.write(data.items);
    try o.print("\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{xref_off});
}

/// Give the text boxes that poppler wrote into file, in the incremental
/// update that starts at byte base, appearance streams with their fonts
/// embedded. sizes are the page sizes. Returns the number of boxes done.
pub fn embed(gpa: Allocator, file: *c.GFile, base: u64, items: []const Annot, sizes: []const layout.Size) Error!usize {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tail = try readFrom(arena, file, base);
    const trailer = try findTrailer(arena, tail, base);
    if (get(trailer.entries, "Encrypt") != null or get(trailer.entries, "Prev") == null or get(trailer.entries, "Root") == null) return error.Unsupported;
    var next = std.fmt.parseInt(u32, std.mem.trim(u8, get(trailer.entries, "Size") orelse "", " \t\r\n"), 10) catch return error.Unsupported;

    // The FreeText annotations of the update, matched to the boxes they came from.
    var boxes: std.ArrayList(Box) = .empty;
    const used = try arena.alloc(bool, items.len);
    @memset(used, false);
    var i = skipWs(tail, 0);
    while (i < tail.len) {
        if (std.mem.startsWith(u8, tail[i..], "xref") or std.mem.startsWith(u8, tail[i..], "trailer") or std.mem.startsWith(u8, tail[i..], "startxref")) break;
        const obj = parseObj(arena, tail, i) catch {
            const e = std.mem.indexOfPos(u8, tail, i, "endobj") orelse break;
            i = skipWs(tail, e + 6);
            continue;
        };
        i = skipWs(tail, obj.end);
        if (obj.val.len < 2 or obj.val[0] != '<' or obj.val[1] != '<') continue;
        const entries = dictEntries(arena, obj.val, 0) catch continue;
        const sub = get(entries, "Subtype") orelse continue;
        if (!std.mem.eql(u8, sub, "/FreeText")) continue;
        const rect = parseRect(get(entries, "Rect") orelse continue) orelse continue;
        const contents = if (get(entries, "Contents")) |raw| try decodeString(arena, raw) else "";
        const idx = match(items, sizes, used, rect, contents) orelse continue;
        used[idx] = true;
        try boxes.append(arena, .{ .obj = obj, .entries = entries, .annot = items[idx], .rect = rect });
    }
    if (boxes.items.len == 0) return 0;

    var fonts: std.ArrayList(FontUse) = .empty;
    defer for (fonts.items) |fu| c.hb_face_destroy(fu.face);
    for (boxes.items) |*b| b.glyphs = try shape(arena, &fonts, b.annot);

    var o: Out = .{ .arena = arena, .start = base + tail.len };
    try o.write("\n");
    for (fonts.items) |*fu| try writeFont(arena, &o, fu, &next);
    for (boxes.items) |*b| {
        const ap = next;
        next += 1;
        try writeAppearance(arena, &o, b, fonts.items, ap);
        try writeAnnot(arena, &o, b, ap);
    }
    try writeXref(arena, &o, trailer, &next);
    try appendTo(file, o.buf.items);
    return boxes.items.len;
}

test "pdf syntax" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const buf = "12 0 obj\r\n<</Type /Annot /Rect [60 502.677 260 542.677 ] /Subtype /FreeText /DA (0 0 1 rg\n/popplerfont 14.00 Tf\n) /Contents <feff0048d83dde00> /C [1 .5 -.25] /P 747 0 R /Nested << /A (x\\)y(z)) >> >>\r\nendobj\r\n" ++
        "13 0 obj\n<< /Length 5 >>\nstream\nab)cd\nendstream\nendobj\n";
    const obj = try parseObj(arena, buf, 0);
    try std.testing.expectEqual(@as(u32, 12), obj.num);
    const e = try dictEntries(arena, obj.val, 0);
    try std.testing.expectEqualStrings("/FreeText", get(e, "Subtype").?);
    try std.testing.expectEqualStrings("747 0 R", get(e, "P").?);
    try std.testing.expectEqualStrings("<< /A (x\\)y(z)) >>", get(e, "Nested").?);
    const r = parseRect(get(e, "Rect").?).?;
    try std.testing.expectApproxEqAbs(@as(f64, 542.677), r[3], 1e-9);
    try std.testing.expectEqualStrings("H\u{1F600}", try decodeString(arena, get(e, "Contents").?));
    try std.testing.expectEqualStrings("a)b\nc", try decodeString(arena, "(a\\)b\\nc)"));
    try std.testing.expectEqual(@as(f64, -0.25), parseNum("-.25").?);
    const s = try parseObj(arena, buf, obj.end);
    try std.testing.expectEqual(@as(u32, 13), s.num);
    try std.testing.expectEqual(buf.len - 1, s.end);
    var name: std.ArrayList(u8) = .empty;
    try appendName(arena, &name, "Google Sans (Text)#");
    try std.testing.expectEqualStrings("Google#20Sans#20#28Text#29#23", name.items);
    var nb: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Google Sans (Text)#", decodeName(&nb, name.items));
}
