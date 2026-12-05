//! DjVu documents through djvulibre's ddjvuapi: page sizes, rendering,
//! the hidden text layer and the outline.
const std = @import("std");
const c = @import("c");
const layout = @import("layout.zig");
const text = @import("text.zig");
const OutlineItem = @import("document.zig").OutlineItem;

/// True when head, the start of a file, is a DjVu document.
pub fn sniff(head: []const u8) bool {
    return head.len >= 16 and std.mem.eql(u8, head[0..8], "AT&TFORM") and
        (std.mem.eql(u8, head[12..16], "DJVU") or std.mem.eql(u8, head[12..16], "DJVM"));
}

/// An open DjVu document. Use it from one thread at a time.
pub const Doc = struct {
    ctx: *c.ddjvu_context_t,
    doc: *c.ddjvu_document_t,

    /// Open a local file and wait until its header is decoded.
    pub fn open(file: *c.GFile) !Doc {
        const path = c.g_file_get_path(file) orelse return error.NotLocal;
        defer c.g_free(path);
        const ctx = c.ddjvu_context_create("folio") orelse return error.OpenFailed;
        errdefer c.ddjvu_context_release(ctx);
        const doc = c.ddjvu_document_create_by_filename_utf8(ctx, path, 1) orelse return error.OpenFailed;
        const self: Doc = .{ .ctx = ctx, .doc = doc };
        while (c.ddjvu_job_status(c.ddjvu_document_job(doc)) < c.DDJVU_JOB_OK) self.wait();
        if (c.ddjvu_job_status(c.ddjvu_document_job(doc)) >= c.DDJVU_JOB_FAILED) {
            c.ddjvu_document_release(doc);
            return error.OpenFailed;
        }
        return self;
    }

    pub fn deinit(self: Doc) void {
        c.ddjvu_document_release(self.doc);
        c.ddjvu_context_release(self.ctx);
    }

    /// Block until djvulibre posts a message, then handle all queued ones.
    fn wait(self: Doc) void {
        _ = c.ddjvu_message_wait(self.ctx);
        self.drain();
    }

    fn drain(self: Doc) void {
        while (true) {
            const msg = c.ddjvu_message_peek(self.ctx);
            if (msg == null) break;
            if (msg.*.m_any.tag == c.DDJVU_ERROR and msg.*.m_error.message != null)
                std.log.warn("djvu: {s}", .{std.mem.span(msg.*.m_error.message)});
            c.ddjvu_message_pop(self.ctx);
        }
    }

    pub fn pageCount(self: Doc) usize {
        return @intCast(@max(0, c.ddjvu_document_get_pagenum(self.doc)));
    }

    fn info(self: Doc, i: usize) ?c.ddjvu_pageinfo_t {
        var pi: c.ddjvu_pageinfo_t = undefined;
        while (true) {
            const r = c.ddjvu_document_get_pageinfo_imp(self.doc, @intCast(i), &pi, @sizeOf(c.ddjvu_pageinfo_t));
            if (r >= c.DDJVU_JOB_FAILED) return null;
            if (r == c.DDJVU_JOB_OK) break;
            self.wait();
        }
        return if (pi.dpi > 0 and pi.width > 0 and pi.height > 0) pi else null;
    }

    /// Size of page i in points, as displayed (after its initial rotation).
    pub fn pageSize(self: Doc, i: usize) layout.Size {
        const pi = self.info(i) orelse return .{ .w = 612, .h = 792 };
        const k = 72 / @as(f64, @floatFromInt(pi.dpi));
        return .{ .w = @as(f64, @floatFromInt(pi.width)) * k, .h = @as(f64, @floatFromInt(pi.height)) * k };
    }

    /// Render page i, of size points, at px device pixels per point on
    /// white paper.
    pub fn renderPage(self: Doc, i: usize, size: layout.Size, px: f64) ?*c.cairo_surface_t {
        const page = c.ddjvu_page_create_by_pageno(self.doc, @intCast(i)) orelse return null;
        defer c.ddjvu_page_release(page);
        while (c.ddjvu_job_status(c.ddjvu_page_job(page)) < c.DDJVU_JOB_OK) self.wait();
        defer self.drain();
        const w: c_int = @intFromFloat(@max(1, @ceil(size.w * px)));
        const h: c_int = @intFromFloat(@max(1, @ceil(size.h * px)));
        const surf = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h) orelse return null;
        if (c.cairo_surface_status(surf) != c.CAIRO_STATUS_SUCCESS) {
            c.cairo_surface_destroy(surf);
            return null;
        }
        const data = c.cairo_image_surface_get_data(surf);
        const stride = c.cairo_image_surface_get_stride(surf);
        @memset(data[0..@intCast(stride * h)], 0xff);
        // Cairo's ARGB32 in native byte order; the fourth mask makes alpha opaque.
        var masks = [4]c_uint{ 0xff0000, 0xff00, 0xff, 0xff000000 };
        if (c.ddjvu_format_create(c.DDJVU_FORMAT_RGBMASK32, masks.len, &masks)) |fmt| {
            defer c.ddjvu_format_release(fmt);
            c.ddjvu_format_set_row_order(fmt, 1);
            c.ddjvu_format_set_y_direction(fmt, 1);
            const rect: c.ddjvu_rect_t = .{ .x = 0, .y = 0, .w = @intCast(w), .h = @intCast(h) };
            _ = c.ddjvu_page_render(page, c.DDJVU_RENDER_COLOR, &rect, &rect, fmt, @intCast(stride), data);
        }
        c.cairo_surface_mark_dirty(surf);
        return surf;
    }

    /// The hidden text of page i. Words are split evenly into characters.
    pub fn pageText(self: Doc, gpa: std.mem.Allocator, i: usize) !text.PageText {
        var b: TextBuilder = .{ .gpa = gpa };
        defer b.deinit();
        if (self.info(i)) |pi| {
            var exp = c.ddjvu_document_get_pagetext(self.doc, @intCast(i), "word");
            while (isDummy(exp)) : (exp = c.ddjvu_document_get_pagetext(self.doc, @intCast(i), "word")) self.wait();
            defer c.ddjvu_miniexp_release(self.doc, exp);
            b.xf = .init(pi);
            try b.zone(exp);
        }
        return text.PageText.init(gpa, b.cps.items, b.rects.items);
    }

    /// Append the bookmarks of the document.
    pub fn outline(self: Doc, gpa: std.mem.Allocator, items: *std.ArrayList(OutlineItem)) !void {
        var exp = c.ddjvu_document_get_outline(self.doc);
        while (isDummy(exp)) : (exp = c.ddjvu_document_get_outline(self.doc)) self.wait();
        defer c.ddjvu_miniexp_release(self.doc, exp);
        // (bookmarks ("title" "#page" children...) ...)
        try self.bookmarks(gpa, cdr(exp), 0, items);
    }

    fn bookmarks(self: Doc, gpa: std.mem.Allocator, list: Exp, depth: u32, items: *std.ArrayList(OutlineItem)) !void {
        var it = list;
        while (isPair(it)) : (it = cdr(it)) {
            const entry = car(it);
            const title = str(car(entry)) orelse continue;
            try items.append(gpa, .{
                .title = try gpa.dupeSentinel(u8, title, 0),
                .depth = depth,
                .page = self.target(str(car(cdr(entry))) orelse ""),
                .y = null,
            });
            try self.bookmarks(gpa, cdr(cdr(entry)), depth + 1, items);
        }
    }

    /// Page index of a link: "#12" (a page number) or "#name" (a page's file).
    fn target(self: Doc, url: []const u8) ?u32 {
        if (url.len < 2 or url[0] != '#') return null;
        const name = url[1..];
        if (std.fmt.parseInt(u32, name, 10)) |p| {
            return if (p >= 1 and p <= self.pageCount()) p - 1 else null;
        } else |_| {}
        var f: c_int = 0;
        while (f < c.ddjvu_document_get_filenum(self.doc)) : (f += 1) {
            var fi: c.ddjvu_fileinfo_t = undefined;
            if (c.ddjvu_document_get_fileinfo_imp(self.doc, f, &fi, @sizeOf(c.ddjvu_fileinfo_t)) != c.DDJVU_JOB_OK) continue;
            if (fi.type != 'P' or fi.pageno < 0) continue;
            for ([_][*c]const u8{ fi.id, fi.name, fi.title }) |s| {
                if (s != null and std.mem.eql(u8, std.mem.span(s), name)) return @intCast(fi.pageno);
            }
        }
        return null;
    }
};

/// Maps hidden-text coordinates (pixels on the unrotated page, bottom-left
/// origin) to points on the displayed page (top-left origin).
const Xform = struct {
    /// Size of the unrotated page in pixels.
    w0: f64,
    h0: f64,
    /// Counter-clockwise quarter turns.
    rot: u2,
    /// Points per pixel.
    k: f64,

    fn init(pi: c.ddjvu_pageinfo_t) Xform {
        const w: f64 = @floatFromInt(pi.width);
        const h: f64 = @floatFromInt(pi.height);
        const rot: u2 = @intCast(@mod(pi.rotation, 4));
        const odd = rot & 1 == 1;
        return .{ .w0 = if (odd) h else w, .h0 = if (odd) w else h, .rot = rot, .k = 72 / @as(f64, @floatFromInt(pi.dpi)) };
    }

    fn point(self: Xform, x: f64, y: f64) [2]f64 {
        const p: [2]f64 = switch (self.rot) {
            0 => .{ x, y },
            1 => .{ self.h0 - y, x },
            2 => .{ self.w0 - x, self.h0 - y },
            3 => .{ y, self.w0 - x },
        };
        const height = if (self.rot & 1 == 1) self.w0 else self.h0;
        return .{ p[0] * self.k, (height - p[1]) * self.k };
    }

    fn rect(self: Xform, x1: f64, y1: f64, x2: f64, y2: f64) text.Rect {
        const a = self.point(x1, y1);
        const b = self.point(x2, y2);
        return .{ .x1 = @min(a[0], b[0]), .y1 = @min(a[1], b[1]), .x2 = @max(a[0], b[0]), .y2 = @max(a[1], b[1]) };
    }
};

/// Flattens a hidden-text tree into code points with rectangles: a space
/// between words and a newline after each line.
const TextBuilder = struct {
    gpa: std.mem.Allocator,
    xf: Xform = undefined,
    cps: std.ArrayList(u21) = .empty,
    rects: std.ArrayList(text.Rect) = .empty,

    fn deinit(self: *TextBuilder) void {
        self.cps.deinit(self.gpa);
        self.rects.deinit(self.gpa);
    }

    /// (kind xmin ymin xmax ymax "text") or (kind xmin ymin xmax ymax zones...)
    fn zone(self: *TextBuilder, exp: Exp) !void {
        const kind = c.miniexp_to_name(car(exp));
        if (kind == null) return;
        var rest = cdr(exp);
        var box: [4]f64 = undefined;
        for (&box) |*v| {
            v.* = @floatFromInt(int(car(rest)) orelse return);
            rest = cdr(rest);
        }
        if (str(car(rest))) |s| {
            try self.words(box, s);
        } else while (isPair(rest)) : (rest = cdr(rest)) try self.zone(car(rest));
        const k = std.mem.span(kind);
        if (!std.mem.eql(u8, k, "word") and !std.mem.eql(u8, k, "char")) try self.newline();
    }

    fn words(self: *TextBuilder, box: [4]f64, s: []const u8) !void {
        const view = std.unicode.Utf8View.init(s) catch return;
        var n: usize = 0;
        var count = view.iterator();
        while (count.nextCodepoint()) |_| n += 1;
        if (n == 0) return;
        const step = (box[2] - box[0]) / @as(f64, @floatFromInt(n));
        var it = view.iterator();
        var j: usize = 0;
        while (it.nextCodepoint()) |cp| : (j += 1) {
            const x = box[0] + step * @as(f64, @floatFromInt(j));
            const r = self.xf.rect(x, box[1], x + step, box[3]);
            if (j == 0) try self.space(r);
            try self.cps.append(self.gpa, cp);
            try self.rects.append(self.gpa, r);
        }
    }

    /// A space before a word that follows another on the same line.
    fn space(self: *TextBuilder, next: text.Rect) !void {
        const last = self.cps.getLastOrNull() orelse return;
        if (last == '\n') return;
        const prev = self.rects.getLast();
        try self.cps.append(self.gpa, ' ');
        try self.rects.append(self.gpa, .{ .x1 = prev.x2, .y1 = @min(prev.y1, next.y1), .x2 = @max(prev.x2, next.x1), .y2 = @max(prev.y2, next.y2) });
    }

    fn newline(self: *TextBuilder) !void {
        const last = self.cps.getLastOrNull() orelse return;
        if (last == '\n') return;
        const prev = self.rects.getLast();
        try self.cps.append(self.gpa, '\n');
        try self.rects.append(self.gpa, .{ .x1 = prev.x2, .y1 = prev.y1, .x2 = prev.x2, .y2 = prev.y2 });
    }
};

// Minimal miniexp access. The header's inline helpers are re-done here
// because they cast between pointers and integers.
const Exp = c.miniexp_t;

fn bits(e: Exp) usize {
    return @intFromPtr(e);
}

fn isPair(e: Exp) bool {
    return bits(e) != 0 and bits(e) & 3 == 0;
}

fn isDummy(e: Exp) bool {
    return bits(e) == 2;
}

fn car(e: Exp) Exp {
    if (!isPair(e)) return null;
    const cell: [*]const Exp = @ptrFromInt(bits(e));
    return cell[0];
}

fn cdr(e: Exp) Exp {
    if (!isPair(e)) return null;
    const cell: [*]const Exp = @ptrFromInt(bits(e));
    return cell[1];
}

fn int(e: Exp) ?i32 {
    if (bits(e) & 3 != 3) return null;
    return @as(i32, @truncate(@as(isize, @bitCast(bits(e))))) >> 2;
}

fn str(e: Exp) ?[]const u8 {
    if (c.miniexp_stringp(e) == 0) return null;
    return std.mem.span(c.miniexp_to_str(e));
}

test "sniff" {
    try std.testing.expect(sniff("AT&TFORM\x00\x00\x10\x00DJVMDIRM"));
    try std.testing.expect(sniff("AT&TFORM\x00\x00\x10\x00DJVUINFO"));
    try std.testing.expect(!sniff("%PDF-1.7\n%\xe2\xe3\xcf\xd3\n\n1 0 obj"));
    try std.testing.expect(!sniff("AT&TFORM"));
}

test "hidden text coordinates map to page points" {
    // 300 dpi, 600x300 pixels unrotated: 144x72 points.
    var xf = Xform.init(.{ .width = 600, .height = 300, .dpi = 300, .rotation = 0, .version = 0 });
    try std.testing.expectEqual(text.Rect{ .x1 = 0, .y1 = 0, .x2 = 24, .y2 = 24 }, xf.rect(0, 200, 100, 300));
    // A quarter turn counter-clockwise: djvulibre reports the turned size.
    xf = Xform.init(.{ .width = 300, .height = 600, .dpi = 300, .rotation = 1, .version = 0 });
    // The unrotated top-left corner ends up at the bottom left.
    try std.testing.expectEqual(text.Rect{ .x1 = 0, .y1 = 120, .x2 = 24, .y2 = 144 }, xf.rect(0, 200, 100, 300));
}

test "djvu api compiles" {
    std.testing.refAllDecls(Doc);
}
