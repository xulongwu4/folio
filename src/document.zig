//! Thin wrapper over poppler-glib: pages, outline, text search, rendering.
const std = @import("std");
const c = @import("c");
const layout = @import("layout.zig");

pub const OutlineItem = struct {
    title: [:0]u8,
    depth: u32,
    page: ?u32,
    /// Target offset from the top of the page, in points.
    y: ?f64,
};

/// Search hit in page points, with a top-left origin.
pub const Match = struct {
    page: u32,
    x1: f64,
    y1: f64,
    x2: f64,
    y2: f64,
};

/// Night mode maps white paper to this color and black ink to night_ink.
pub const night_paper = [3]u8{ 0x24, 0x24, 0x29 };
pub const night_ink = [3]u8{ 0xdc, 0xdc, 0xe2 };

pub const Document = struct {
    doc: *c.PopplerDocument,
    file: *c.GFile,
    pages: []*c.PopplerPage,
    sizes: []layout.Size,

    pub fn open(gpa: std.mem.Allocator, file: *c.GFile, err: *?*c.GError) !Document {
        const doc = c.poppler_document_new_from_gfile(file, null, null, @ptrCast(err)) orelse return error.OpenFailed;
        errdefer c.g_object_unref(doc);
        const n: usize = @intCast(@max(0, c.poppler_document_get_n_pages(doc)));
        const pages = try gpa.alloc(*c.PopplerPage, n);
        errdefer gpa.free(pages);
        const sizes = try gpa.alloc(layout.Size, n);
        errdefer gpa.free(sizes);
        for (0..n) |i| {
            pages[i] = c.poppler_document_get_page(doc, @intCast(i)) orelse return error.BadPage;
            var w: f64 = 0;
            var h: f64 = 0;
            c.poppler_page_get_size(pages[i], &w, &h);
            sizes[i] = .{ .w = @max(w, 1), .h = @max(h, 1) };
        }
        _ = c.g_object_ref(file);
        return .{ .doc = doc, .file = file, .pages = pages, .sizes = sizes };
    }

    pub fn deinit(self: *Document, gpa: std.mem.Allocator) void {
        for (self.pages) |p| c.g_object_unref(p);
        gpa.free(self.pages);
        gpa.free(self.sizes);
        c.g_object_unref(self.doc);
        c.g_object_unref(self.file);
    }

    /// Document title, or the file name. Caller frees with g_free.
    pub fn title(self: Document) [*c]u8 {
        const t = c.poppler_document_get_title(self.doc);
        if (t != null and t[0] != 0) return t;
        c.g_free(t);
        return c.g_file_get_basename(self.file);
    }

    pub fn outline(self: Document, gpa: std.mem.Allocator) ![]OutlineItem {
        var items: std.ArrayList(OutlineItem) = .empty;
        errdefer freeItems(gpa, items.items);
        const iter = c.poppler_index_iter_new(self.doc) orelse return items.toOwnedSlice(gpa);
        defer c.poppler_index_iter_free(iter);
        try self.walk(gpa, iter, 0, &items);
        return items.toOwnedSlice(gpa);
    }

    fn walk(self: Document, gpa: std.mem.Allocator, iter: *c.PopplerIndexIter, depth: u32, items: *std.ArrayList(OutlineItem)) !void {
        while (true) {
            const action = c.poppler_index_iter_get_action(iter);
            if (action != null) {
                defer c.poppler_action_free(action);
                if (action.*.@"type" == c.POPPLER_ACTION_GOTO_DEST) {
                    const goto = &action.*.goto_dest;
                    const t = if (goto.title != null) std.mem.span(@as([*:0]const u8, @ptrCast(goto.title))) else "";
                    var item: OutlineItem = .{ .title = try gpa.dupeSentinel(u8, t, 0), .depth = depth, .page = null, .y = null };
                    self.resolveDest(goto.dest, &item);
                    try items.append(gpa, item);
                }
            }
            if (c.poppler_index_iter_get_child(iter)) |child| {
                defer c.poppler_index_iter_free(child);
                try self.walk(gpa, child, depth + 1, items);
            }
            if (c.poppler_index_iter_next(iter) == 0) break;
        }
    }

    /// Mirror of struct _PopplerDest. translate-c makes structs with bitfields opaque.
    const Dest = extern struct {
        kind: c_uint,
        page_num: c_int,
        left: f64,
        bottom: f64,
        right: f64,
        top: f64,
        zoom: f64,
        named_dest: ?[*:0]u8,
        flags: c_uint,

        fn changeTop(d: *const Dest) bool {
            return d.flags & 0b10 != 0;
        }
    };

    fn resolveDest(self: Document, dest_in: ?*c.PopplerDest, item: *OutlineItem) void {
        var raw = dest_in orelse return;
        var owned: ?*c.PopplerDest = null;
        defer if (owned) |d| c.poppler_dest_free(d);
        var dest: *const Dest = @ptrCast(@alignCast(raw));
        if (dest.kind == c.POPPLER_DEST_NAMED) {
            owned = c.poppler_document_find_dest(self.doc, dest.named_dest) orelse return;
            raw = owned.?;
            dest = @ptrCast(@alignCast(raw));
        }
        if (dest.page_num < 1 or dest.page_num > self.pages.len) return;
        const page: u32 = @intCast(dest.page_num - 1);
        item.page = page;
        if (dest.changeTop()) {
            item.y = std.math.clamp(self.sizes[page].h - dest.top, 0, self.sizes[page].h);
        }
    }

    pub fn freeOutline(gpa: std.mem.Allocator, items: []OutlineItem) void {
        freeItems(gpa, items);
        gpa.free(items);
    }

    fn freeItems(gpa: std.mem.Allocator, items: []OutlineItem) void {
        for (items) |it| gpa.free(it.title);
    }

    /// Append all hits of needle on one page.
    pub fn find(self: Document, gpa: std.mem.Allocator, page: u32, needle: [*:0]const u8, case_sensitive: bool, out: *std.ArrayList(Match)) !void {
        var opts: c.PopplerFindFlags = c.POPPLER_FIND_DEFAULT;
        if (case_sensitive) opts |= c.POPPLER_FIND_CASE_SENSITIVE;
        const list = c.poppler_page_find_text_with_options(self.pages[page], needle, opts);
        defer c.g_list_free_full(list, @ptrCast(&c.poppler_rectangle_free));
        const h = self.sizes[page].h;
        var it = list;
        while (it != null) : (it = it.*.next) {
            const r: *c.PopplerRectangle = @ptrCast(@alignCast(it.*.data));
            try out.append(gpa, .{
                .page = page,
                .x1 = @min(r.x1, r.x2),
                .x2 = @max(r.x1, r.x2),
                .y1 = h - @max(r.y1, r.y2),
                .y2 = h - @min(r.y1, r.y2),
            });
        }
    }

    /// Render page i at px_scale device pixels per point.
    pub fn render(self: Document, i: usize, px_scale: f64, recolor: bool) ?*c.cairo_surface_t {
        const s = self.sizes[i];
        const w: c_int = @intFromFloat(@max(1, @ceil(s.w * px_scale)));
        const h: c_int = @intFromFloat(@max(1, @ceil(s.h * px_scale)));
        const surf = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h) orelse return null;
        if (c.cairo_surface_status(surf) != c.CAIRO_STATUS_SUCCESS) {
            c.cairo_surface_destroy(surf);
            return null;
        }
        const cr = c.cairo_create(surf);
        c.cairo_set_source_rgb(cr, 1, 1, 1);
        c.cairo_paint(cr);
        c.cairo_scale(cr, px_scale, px_scale);
        c.poppler_page_render(self.pages[i], cr);
        c.cairo_destroy(cr);
        c.cairo_surface_flush(surf);
        if (recolor) recolorSurface(surf);
        c.cairo_surface_mark_dirty(surf);
        return surf;
    }
};

/// Night mode: map luminance from white..black to night_paper..night_ink,
/// keeping some of the hue of colored content.
fn recolorSurface(surf: *c.cairo_surface_t) void {
    const data = c.cairo_image_surface_get_data(surf) orelse return;
    const w: usize = @intCast(c.cairo_image_surface_get_width(surf));
    const h: usize = @intCast(c.cairo_image_surface_get_height(surf));
    const stride: usize = @intCast(c.cairo_image_surface_get_stride(surf));
    for (0..h) |y| {
        const row: [*]u32 = @ptrCast(@alignCast(data + y * stride));
        for (0..w) |x| row[x] = recolorPixel(row[x]);
    }
}

pub fn recolorPixel(px: u32) u32 {
    const r: i32 = @intCast((px >> 16) & 0xff);
    const g: i32 = @intCast((px >> 8) & 0xff);
    const b: i32 = @intCast(px & 0xff);
    const l = (77 * r + 150 * g + 29 * b) >> 8;
    // Invert lightness while keeping chroma: shift each channel by 255 - 2l.
    const d = 255 - 2 * l;
    const ch = [3]i32{ r + d, g + d, b + d };
    var out: u32 = 0xff000000;
    inline for (0..3) |k| {
        const v = std.math.clamp(ch[k], 0, 255);
        const paper: i32 = night_paper[k];
        const ink: i32 = night_ink[k];
        // v = 255 (was black) -> ink, v = 0 (was white) -> paper.
        const m: u32 = @intCast(paper + @divTrunc((ink - paper) * v, 255));
        out |= m << @intCast(16 - 8 * k);
    }
    return out;
}

test "recolor maps white to paper and black to ink" {
    const white = recolorPixel(0xffffffff);
    const black = recolorPixel(0xff000000);
    try std.testing.expectEqual(@as(u32, 0xff242429), white);
    try std.testing.expectEqual(@as(u32, 0xffdcdce2), black);
}
