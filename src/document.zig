//! Thin wrapper over poppler-glib, and djvulibre for DjVu files: pages,
//! outline, text search, rendering.
const std = @import("std");
const c = @import("c");
const layout = @import("layout.zig");
const text = @import("text.zig");
const annotations = @import("annotations.zig");
const freetext = @import("freetext.zig");
const pdfap = @import("pdfap.zig");
const render = @import("render.zig");
const djvu = @import("djvu.zig");
const Annot = annotations.Annot;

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

/// A link on a page: its area in page points, with a top-left origin,
/// and where it leads.
pub const Link = struct {
    rect: text.Rect,
    target: Target,

    pub const Target = union(enum) {
        /// A place in this document; x is points from the left of the
        /// page and y points below its top.
        goto: struct { page: u32, x: ?f64, y: ?f64 },
        /// An external address, owned by the link list.
        uri: [:0]u8,
    };
};

pub fn freeLinks(gpa: std.mem.Allocator, links: []Link) void {
    for (links) |l| if (l.target == .uri) gpa.free(l.target.uri);
    gpa.free(links);
}

/// Night mode maps white paper to this color and black ink to night_ink.
pub var night_paper = [3]u8{ 0x24, 0x24, 0x29 };
pub var night_ink = [3]u8{ 0xdc, 0xdc, 0xe2 };

/// Native annotation types that Folio draws and edits itself.
const own_annots: c.PopplerRenderAnnotsFlags = c.POPPLER_RENDER_ANNOTS_TEXT | c.POPPLER_RENDER_ANNOTS_HIGHLIGHT |
    c.POPPLER_RENDER_ANNOTS_UNDERLINE | c.POPPLER_RENDER_ANNOTS_STRIKEOUT | c.POPPLER_RENDER_ANNOTS_INK |
    c.POPPLER_RENDER_ANNOTS_POPUP | c.POPPLER_RENDER_ANNOTS_FREETEXT | c.POPPLER_RENDER_ANNOTS_SQUARE |
    c.POPPLER_RENDER_ANNOTS_CIRCLE;
const render_flags: c.PopplerRenderAnnotsFlags = c.POPPLER_RENDER_ANNOTS_ALL & ~own_annots;

fn ownKind(annot: *c.PopplerAnnot) ?annotations.Kind {
    return switch (c.poppler_annot_get_annot_type(annot)) {
        c.POPPLER_ANNOT_HIGHLIGHT => .highlight,
        c.POPPLER_ANNOT_UNDERLINE => .underline,
        c.POPPLER_ANNOT_STRIKE_OUT => .strikeout,
        c.POPPLER_ANNOT_TEXT => .note,
        c.POPPLER_ANNOT_INK => .ink,
        c.POPPLER_ANNOT_FREE_TEXT => .freetext,
        c.POPPLER_ANNOT_SQUARE => .rect,
        c.POPPLER_ANNOT_CIRCLE => .ellipse,
        else => null,
    };
}

pub const Kind = enum { pdf, djvu };

/// What file holds, from its first bytes.
pub fn kindOf(file: *c.GFile) Kind {
    const is = c.g_file_read(file, null, null) orelse return .pdf;
    defer c.g_object_unref(is);
    var head: [16]u8 = undefined;
    var n: c.gsize = 0;
    if (c.g_input_stream_read_all(@ptrCast(is), &head, head.len, &n, null, null) == 0) return .pdf;
    return if (djvu.sniff(head[0..n])) .djvu else .pdf;
}

pub const Document = struct {
    backend: union(Kind) {
        pdf: struct {
            doc: *c.PopplerDocument,
            pages: []*c.PopplerPage,
        },
        djvu: djvu.Doc,
    },
    file: *c.GFile,
    sizes: []layout.Size,
    /// Size of the file when it was opened. poppler saves by appending
    /// an update to these bytes.
    base_size: u64 = 0,
    /// Renders pages on a worker thread.
    renderer: ?*render.Renderer = null,

    pub fn open(gpa: std.mem.Allocator, file: *c.GFile, err: *?*c.GError) !Document {
        if (kindOf(file) == .djvu) return openDjvu(gpa, file, err);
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
        var base_size: u64 = 0;
        if (c.g_file_query_info(file, "standard::size", c.G_FILE_QUERY_INFO_NONE, null, null)) |info| {
            base_size = @intCast(@max(0, c.g_file_info_get_size(info)));
            c.g_object_unref(info);
        }
        return .{ .backend = .{ .pdf = .{ .doc = doc, .pages = pages } }, .file = file, .sizes = sizes, .base_size = base_size, .renderer = render.Renderer.create(file, .pdf, sizes) catch null };
    }

    fn openDjvu(gpa: std.mem.Allocator, file: *c.GFile, err: *?*c.GError) !Document {
        const d = djvu.Doc.open(file) catch |e| {
            err.* = c.g_error_new_literal(c.g_io_error_quark(), c.G_IO_ERROR_FAILED, "Cannot read this DjVu file");
            return e;
        };
        errdefer d.deinit();
        const sizes = try gpa.alloc(layout.Size, d.pageCount());
        for (sizes, 0..) |*s, i| s.* = d.pageSize(i);
        _ = c.g_object_ref(file);
        return .{ .backend = .{ .djvu = d }, .file = file, .sizes = sizes, .renderer = render.Renderer.create(file, .djvu, sizes) catch null };
    }

    pub fn deinit(self: *Document, gpa: std.mem.Allocator) void {
        if (self.renderer) |r| r.destroy();
        switch (self.backend) {
            .pdf => |p| {
                for (p.pages) |page| c.g_object_unref(page);
                gpa.free(p.pages);
                c.g_object_unref(p.doc);
            },
            .djvu => |d| d.deinit(),
        }
        gpa.free(self.sizes);
        c.g_object_unref(self.file);
    }

    /// Document title, or the file name. Caller frees with g_free.
    pub fn title(self: Document) [*c]u8 {
        if (self.backend == .pdf) {
            const t = c.poppler_document_get_title(self.backend.pdf.doc);
            if (t != null and t[0] != 0) return t;
            c.g_free(t);
        }
        return c.g_file_get_basename(self.file);
    }

    pub fn outline(self: Document, gpa: std.mem.Allocator) ![]OutlineItem {
        var items: std.ArrayList(OutlineItem) = .empty;
        errdefer freeItems(gpa, items.items);
        const doc = switch (self.backend) {
            .pdf => |p| p.doc,
            .djvu => |d| {
                try d.outline(gpa, &items);
                return items.toOwnedSlice(gpa);
            },
        };
        const iter = c.poppler_index_iter_new(doc) orelse return items.toOwnedSlice(gpa);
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
                    if (self.resolveDest(goto.dest)) |p| {
                        item.page = p.page;
                        item.y = p.y;
                    }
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

        fn changeLeft(d: *const Dest) bool {
            return d.flags & 0b01 != 0;
        }
    };

    const Place = struct { page: u32, x: ?f64, y: ?f64 };

    fn resolveDest(self: Document, dest_in: ?*c.PopplerDest) ?Place {
        var raw = dest_in orelse return null;
        var owned: ?*c.PopplerDest = null;
        defer if (owned) |d| c.poppler_dest_free(d);
        var dest: *const Dest = @ptrCast(@alignCast(raw));
        if (dest.kind == c.POPPLER_DEST_NAMED) {
            owned = c.poppler_document_find_dest(self.backend.pdf.doc, dest.named_dest) orelse return null;
            raw = owned.?;
            dest = @ptrCast(@alignCast(raw));
        }
        if (dest.page_num < 1 or dest.page_num > self.sizes.len) return null;
        const page: u32 = @intCast(dest.page_num - 1);
        const size = self.sizes[page];
        return .{
            .page = page,
            .x = if (dest.changeLeft()) std.math.clamp(dest.left, 0, size.w) else null,
            .y = if (dest.changeTop()) std.math.clamp(size.h - dest.top, 0, size.h) else null,
        };
    }

    /// The links of page i; free with freeLinks. DjVu pages have none.
    pub fn pageLinks(self: Document, gpa: std.mem.Allocator, i: usize) ![]Link {
        const page = switch (self.backend) {
            .pdf => |p| p.pages[i],
            .djvu => return &.{},
        };
        const list = c.poppler_page_get_link_mapping(page);
        defer c.poppler_page_free_link_mapping(list);
        const h = self.sizes[i].h;
        var out: std.ArrayList(Link) = .empty;
        errdefer {
            for (out.items) |l| if (l.target == .uri) gpa.free(l.target.uri);
            out.deinit(gpa);
        }
        var it = list;
        while (it != null) : (it = it.*.next) {
            const m: *c.PopplerLinkMapping = @ptrCast(@alignCast(it.*.data));
            const action = m.action orelse continue;
            const target: Link.Target = switch (action.*.@"type") {
                c.POPPLER_ACTION_GOTO_DEST => blk: {
                    const p = self.resolveDest(action.*.goto_dest.dest) orelse continue;
                    break :blk .{ .goto = .{ .page = p.page, .x = p.x, .y = p.y } };
                },
                c.POPPLER_ACTION_URI => blk: {
                    const raw = action.*.uri.uri;
                    if (raw == null) continue;
                    const uri = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
                    if (uri.len == 0) continue;
                    break :blk .{ .uri = try gpa.dupeSentinel(u8, uri, 0) };
                },
                else => continue,
            };
            const r = m.area;
            out.append(gpa, .{ .rect = .{
                .x1 = @min(r.x1, r.x2),
                .x2 = @max(r.x1, r.x2),
                .y1 = h - @max(r.y1, r.y2),
                .y2 = h - @min(r.y1, r.y2),
            }, .target = target }) catch |e| {
                if (target == .uri) gpa.free(target.uri);
                return e;
            };
        }
        return out.toOwnedSlice(gpa);
    }

    /// The areas of the raster images on page i, in page points with a
    /// top-left origin; free with gpa.free. DjVu pages have none.
    pub fn pageImages(self: Document, gpa: std.mem.Allocator, i: usize) ![]text.Rect {
        const page = switch (self.backend) {
            .pdf => |p| p.pages[i],
            .djvu => return &.{},
        };
        const list = c.poppler_page_get_image_mapping(page);
        defer c.poppler_page_free_image_mapping(list);
        var out: std.ArrayList(text.Rect) = .empty;
        errdefer out.deinit(gpa);
        var it = list;
        while (it != null) : (it = it.*.next) {
            const m: *c.PopplerImageMapping = @ptrCast(@alignCast(it.*.data));
            const q = m.area;
            try out.append(gpa, .{ .x1 = @min(q.x1, q.x2), .y1 = @min(q.y1, q.y2), .x2 = @max(q.x1, q.x2), .y2 = @max(q.y1, q.y2) });
        }
        return out.toOwnedSlice(gpa);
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
        const pages = switch (self.backend) {
            .pdf => |p| p.pages,
            .djvu => return self.findInText(gpa, page, needle, case_sensitive, out),
        };
        var opts: c.PopplerFindFlags = c.POPPLER_FIND_DEFAULT;
        if (case_sensitive) opts |= c.POPPLER_FIND_CASE_SENSITIVE;
        const list = c.poppler_page_find_text_with_options(pages[page], needle, opts);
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

    /// The text layer of page i.
    pub fn pageText(self: Document, gpa: std.mem.Allocator, i: usize) !text.PageText {
        const page = switch (self.backend) {
            .pdf => |p| p.pages[i],
            .djvu => |d| return d.pageText(gpa, i),
        };
        const raw = c.poppler_page_get_text(page);
        defer c.g_free(raw);
        var rects: [*c]c.PopplerRectangle = null;
        var n: c.guint = 0;
        _ = c.poppler_page_get_text_layout(page, &rects, &n);
        defer c.g_free(rects);
        var cps: std.ArrayList(u21) = .empty;
        defer cps.deinit(gpa);
        if (raw != null) {
            var p: [*c]const u8 = raw;
            while (p != null and p.* != 0 and cps.items.len < n) {
                try cps.append(gpa, std.math.cast(u21, c.g_utf8_get_char(p)) orelse 0xfffd);
                p = c.g_utf8_find_next_char(p, null);
            }
        }
        const rs = try gpa.alloc(text.Rect, cps.items.len);
        defer gpa.free(rs);
        for (rs, 0..) |*r, k| {
            const q = rects[k];
            r.* = .{ .x1 = @min(q.x1, q.x2), .y1 = @min(q.y1, q.y2), .x2 = @max(q.x1, q.x2), .y2 = @max(q.y1, q.y2) };
        }
        return text.PageText.init(gpa, cps.items, rs);
    }

    /// Search the text layer of a page, for documents poppler does not read.
    fn findInText(self: Document, gpa: std.mem.Allocator, page: u32, needle: [*:0]const u8, case_sensitive: bool, out: *std.ArrayList(Match)) !void {
        const view = std.unicode.Utf8View.init(std.mem.span(needle)) catch return;
        var cps: std.ArrayList(u21) = .empty;
        defer cps.deinit(gpa);
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| try cps.append(gpa, cp);
        var t = try self.pageText(gpa, page);
        defer t.deinit(gpa);
        var rects: std.ArrayList(text.Rect) = .empty;
        defer rects.deinit(gpa);
        try t.find(gpa, cps.items, if (case_sensitive) &sameCase else &lowerCase, &rects);
        for (rects.items) |r| try out.append(gpa, .{ .page = page, .x1 = r.x1, .y1 = r.y1, .x2 = r.x2, .y2 = r.y2 });
    }

    /// Render page i on this thread. See renderPage.
    pub fn pageSurface(self: Document, i: usize, px_scale: f64) ?*c.cairo_surface_t {
        return switch (self.backend) {
            .pdf => |p| renderPage(p.pages[i], self.sizes[i], px_scale),
            .djvu => |d| d.renderPage(i, self.sizes[i], px_scale),
        };
    }

    /// Size and modification time of the file, to detect outside changes.
    pub fn fingerprint(self: Document) annotations.Fingerprint {
        const info = c.g_file_query_info(self.file, "standard::size,time::modified", c.G_FILE_QUERY_INFO_NONE, null, null) orelse return .{};
        defer c.g_object_unref(info);
        return .{ .size = c.g_file_info_get_size(info), .mtime = c.g_file_info_get_attribute_uint64(info, "time::modified") };
    }

    /// Append the annotations stored in the PDF that Folio can edit.
    pub fn importAnnots(self: Document, gpa: std.mem.Allocator, out: *std.ArrayList(Annot)) !void {
        const pages = switch (self.backend) {
            .pdf => |p| p.pages,
            .djvu => return,
        };
        for (pages, 0..) |page, pi| {
            const list = c.poppler_page_get_annot_mapping(page);
            defer c.poppler_page_free_annot_mapping(list);
            var txt: ?text.PageText = null;
            defer if (txt) |*t| t.deinit(gpa);
            const h = self.sizes[pi].h;
            var it = list;
            while (it != null) : (it = it.*.next) {
                const m: *c.PopplerAnnotMapping = @ptrCast(@alignCast(it.*.data));
                const annot: *c.PopplerAnnot = m.annot orelse continue;
                const kind = ownKind(annot) orelse continue;
                var a: Annot = .{ .kind = kind, .page = @intCast(pi), .color = annotations.colorFor(kind, 0) };
                const fill = c.poppler_annot_get_color(annot);
                if (fill) |col| {
                    a.color = fromPoppler(col.*);
                    c.g_free(col);
                }
                var rects: std.ArrayList(text.Rect) = .empty;
                defer rects.deinit(gpa);
                var strokes: std.ArrayList([]const annotations.Point) = .empty;
                defer strokes.deinit(gpa);
                defer for (strokes.items) |st| gpa.free(st);
                switch (kind) {
                    .highlight, .underline, .strikeout => {
                        const arr = c.poppler_annot_text_markup_get_quadrilaterals(@ptrCast(annot)) orelse continue;
                        defer _ = c.g_array_free(arr, 1);
                        const quads: [*]const c.PopplerQuadrilateral = @ptrCast(@alignCast(arr.*.data));
                        for (quads[0..arr.*.len]) |q| {
                            const xs = [4]f64{ q.p1.x, q.p2.x, q.p3.x, q.p4.x };
                            const ys = [4]f64{ q.p1.y, q.p2.y, q.p3.y, q.p4.y };
                            try rects.append(gpa, .{
                                .x1 = @min(@min(xs[0], xs[1]), @min(xs[2], xs[3])),
                                .x2 = @max(@max(xs[0], xs[1]), @max(xs[2], xs[3])),
                                .y1 = h - @max(@max(ys[0], ys[1]), @max(ys[2], ys[3])),
                                .y2 = h - @min(@min(ys[0], ys[1]), @min(ys[2], ys[3])),
                            });
                        }
                        if (txt == null) txt = try self.pageText(gpa, pi);
                        a.text = try txt.?.snippetIn(gpa, rects.items);
                    },
                    .note => {
                        const x = @min(m.area.x1, m.area.x2);
                        const top = h - @max(m.area.y1, m.area.y2);
                        try rects.append(gpa, .{ .x1 = x, .y1 = top, .x2 = x + annotations.note_size, .y2 = top + annotations.note_size });
                    },
                    .ink => {
                        var bw: f64 = 0;
                        if (c.poppler_annot_get_border_width(annot, &bw) != 0) a.line_width = bw;
                        if (c.poppler_annot_markup_get_opacity(@ptrCast(annot)) < 0.99) a.pen = .marker;
                        var np: usize = 0;
                        const paths = c.poppler_annot_ink_get_ink_list(@ptrCast(annot), &np);
                        defer c.g_free(@ptrCast(paths));
                        for (0..np) |k| {
                            const path = paths[k];
                            defer c.poppler_path_free(path);
                            var npts: usize = 0;
                            const pts = c.poppler_path_get_points(path, &npts);
                            const st = try gpa.alloc(annotations.Point, npts);
                            for (st, 0..) |*pt, j| pt.* = .{ .x = pts[j].x, .y = h - pts[j].y };
                            try strokes.append(gpa, st);
                        }
                    },
                    .rect, .ellipse => {
                        var bw: f64 = 0;
                        _ = c.poppler_annot_get_border_width(annot, &bw);
                        a.line_width = bw;
                        const inset = bw / 2;
                        const st = try gpa.alloc(annotations.Point, 2);
                        st[0] = .{ .x = @min(m.area.x1, m.area.x2) + inset, .y = h - @max(m.area.y1, m.area.y2) + inset };
                        st[1] = .{ .x = @max(m.area.x1, m.area.x2) - inset, .y = h - @min(m.area.y1, m.area.y2) - inset };
                        try strokes.append(gpa, st);
                    },
                    .line, .arrow => continue,
                    .freetext => {
                        const ft: *c.PopplerAnnotFreeText = @ptrCast(annot);
                        const x1 = @min(m.area.x1, m.area.x2);
                        const x2 = @max(m.area.x1, m.area.x2);
                        try rects.append(gpa, .{ .x1 = x1, .y1 = h - @max(m.area.y1, m.area.y2), .x2 = x2, .y2 = h - @min(m.area.y1, m.area.y2) });
                        // Keep the line breaks of the box as it is in the PDF.
                        a.width = @max(freetext.min_width, x2 - x1);
                        a.color = annotations.text_black;
                        if (c.poppler_annot_free_text_get_font_color(ft)) |col| {
                            a.color = fromPoppler(col.*);
                            c.g_free(col);
                        }
                        if (c.poppler_annot_free_text_get_font_desc(ft)) |fd| {
                            defer c.poppler_font_description_free(fd);
                            if (fd.*.size_pt > 0) a.font_size = std.math.clamp(fd.*.size_pt, 4, 144);
                            if (fd.*.font_name != null) {
                                // The name in the appearance string is a font resource name;
                                // keep it only when it names an installed family.
                                var nb: [128]u8 = undefined;
                                const name = pdfap.decodeName(&nb, std.mem.span(@as([*:0]const u8, @ptrCast(fd.*.font_name))));
                                var got: freetext.FontName = .{};
                                freetext.resolveFamily(name, &got);
                                if (!std.ascii.eqlIgnoreCase(name, freetext.legacy_family) and std.ascii.eqlIgnoreCase(name, got.get()))
                                    a.font = try gpa.dupe(u8, got.get());
                            }
                        }
                        var bw: f64 = 0;
                        a.box = if (fill != null) .fill else if (c.poppler_annot_get_border_width(annot, &bw) != 0 and bw > 0) .border else .none;
                    },
                }
                const contents = c.poppler_annot_get_contents(annot);
                defer c.g_free(contents);
                if (contents != null) a.contents = std.mem.span(@as([*:0]const u8, @ptrCast(contents)));
                a.rects = rects.items;
                a.strokes = strokes.items;
                const owned = try a.clone(gpa);
                gpa.free(a.text);
                gpa.free(a.font);
                try out.append(gpa, owned);
            }
        }
    }

    /// Replace the editable native annotations with items, then save the
    /// PDF to target, or over the original file when target is null.
    /// Save the annotations into the PDF, or into a copy at target.
    /// Returns false when text boxes were saved without their fonts.
    pub fn save(self: Document, gpa: std.mem.Allocator, items: []const Annot, target: ?*c.GFile, err: *?*c.GError) !bool {
        if (self.backend == .djvu) {
            err.* = c.g_error_new_literal(c.g_io_error_quark(), c.G_IO_ERROR_NOT_SUPPORTED, "DjVu files cannot hold annotations; Folio keeps them in its sidecar file");
            return error.Unsupported;
        }
        try self.applyAnnots(gpa, items);
        if (target) |t| if (c.g_file_equal(t, self.file) == 0) {
            try saveTo(self, t, err);
            return self.embedFonts(gpa, t, items);
        };
        const path = c.g_file_get_path(self.file) orelse return error.NotLocal;
        defer c.g_free(path);
        const tmp_path = try std.mem.concatWithSentinel(gpa, u8, &.{ std.mem.span(@as([*:0]const u8, @ptrCast(path))), ".folio-tmp" }, 0);
        defer gpa.free(tmp_path);
        const tmp = c.g_file_new_for_path(tmp_path.ptr) orelse return error.SaveFailed;
        defer c.g_object_unref(tmp);
        try saveTo(self, tmp, err);
        const fonts = self.embedFonts(gpa, tmp, items);
        if (c.g_file_move(tmp, self.file, c.G_FILE_COPY_OVERWRITE, null, null, null, @ptrCast(err)) == 0) {
            _ = c.g_file_delete(tmp, null, null);
            return error.SaveFailed;
        }
        return fonts;
    }

    /// Give the text boxes in a file poppler just saved appearance
    /// streams with their fonts embedded.
    fn embedFonts(self: Document, gpa: std.mem.Allocator, file: *c.GFile, items: []const Annot) bool {
        for (items) |a| {
            if (a.kind != .freetext) continue;
            _ = pdfap.embed(gpa, file, self.base_size, items, self.sizes) catch |e| {
                std.log.warn("text box fonts not embedded: {s}", .{@errorName(e)});
                return false;
            };
            return true;
        }
        return true;
    }

    fn saveTo(self: Document, file: *c.GFile, err: *?*c.GError) !void {
        const uri = c.g_file_get_uri(file);
        defer c.g_free(uri);
        if (c.poppler_document_save(self.backend.pdf.doc, uri, @ptrCast(err)) == 0) return error.SaveFailed;
    }

    fn applyAnnots(self: Document, gpa: std.mem.Allocator, items: []const Annot) !void {
        const pdf = self.backend.pdf;
        for (pdf.pages) |page| {
            const list = c.poppler_page_get_annot_mapping(page);
            defer c.poppler_page_free_annot_mapping(list);
            var it = list;
            while (it != null) : (it = it.*.next) {
                const m: *c.PopplerAnnotMapping = @ptrCast(@alignCast(it.*.data));
                const annot: *c.PopplerAnnot = m.annot orelse continue;
                if (ownKind(annot) != null) c.poppler_page_remove_annot(page, annot);
            }
        }
        for (items) |a| {
            if (a.page >= pdf.pages.len) continue;
            const page = pdf.pages[a.page];
            const h = self.sizes[a.page].h;
            const b = if (a.kind.drawing()) a.extent() else a.bounds();
            var rect = c.PopplerRectangle{ .x1 = b.x1, .y1 = h - b.y2, .x2 = b.x2, .y2 = h - b.y1 };
            const annot: *c.PopplerAnnot = switch (a.kind) {
                .highlight, .underline, .strikeout => blk: {
                    const quads = c.g_array_sized_new(0, 0, @sizeOf(c.PopplerQuadrilateral), @intCast(a.rects.len));
                    defer c.g_array_unref(quads);
                    for (a.rects) |r| {
                        var q = c.PopplerQuadrilateral{
                            .p1 = .{ .x = r.x1, .y = h - r.y1 },
                            .p2 = .{ .x = r.x2, .y = h - r.y1 },
                            .p3 = .{ .x = r.x1, .y = h - r.y2 },
                            .p4 = .{ .x = r.x2, .y = h - r.y2 },
                        };
                        _ = c.g_array_append_vals(quads, &q, 1);
                    }
                    break :blk switch (a.kind) {
                        .highlight => c.poppler_annot_text_markup_new_highlight(pdf.doc, &rect, quads),
                        .underline => c.poppler_annot_text_markup_new_underline(pdf.doc, &rect, quads),
                        else => c.poppler_annot_text_markup_new_strikeout(pdf.doc, &rect, quads),
                    } orelse continue;
                },
                .note => c.poppler_annot_text_new(pdf.doc, &rect) orelse continue,
                .ink, .line, .arrow => c.poppler_annot_ink_new(pdf.doc, &rect) orelse continue,
                .rect => c.poppler_annot_square_new(pdf.doc, &rect) orelse continue,
                .ellipse => c.poppler_annot_circle_new(pdf.doc, &rect) orelse continue,
                .freetext => c.poppler_annot_free_text_new(pdf.doc, &rect) orelse continue,
            };
            defer c.g_object_unref(annot);
            var color = toPoppler(a.color);
            if (a.kind == .freetext) {
                // The font color draws the text and border; the annotation
                // color is the fill.
                const ft: *c.PopplerAnnotFreeText = @ptrCast(annot);
                const fd = c.poppler_font_description_new(freetext.legacy_family);
                defer c.poppler_font_description_free(fd);
                fd.*.size_pt = a.font_size;
                c.poppler_annot_free_text_set_font_desc(ft, fd);
                c.poppler_annot_free_text_set_font_color(ft, &color);
                var tint = toPoppler(annotations.tintOf(a.color));
                c.poppler_annot_set_color(annot, if (a.box == .fill) &tint else null);
                c.poppler_annot_set_border_width(annot, if (a.box == .border) 1 else 0);
            } else c.poppler_annot_set_color(annot, &color);
            if (a.contents.len > 0) {
                const z = try gpa.dupeSentinel(u8, a.contents, 0);
                defer gpa.free(z);
                c.poppler_annot_set_contents(annot, z.ptr);
            }
            if (a.kind.drawing()) {
                c.poppler_annot_set_border_width(annot, a.strokeWidth());
                if (a.pen == .marker) c.poppler_annot_markup_set_opacity(@ptrCast(annot), annotations.marker_export_opacity);
            }
            c.poppler_page_add_annot(page, annot);
            if (a.kind == .ink or a.kind == .line or a.kind == .arrow) {
                // Poppler wants the ink list set after the annotation is on a
                // page. Lines are one path; arrows add the two barbs.
                var arrow_paths: [2][]const annotations.Point = undefined;
                var head: [3]annotations.Point = undefined;
                const strokes: []const []const annotations.Point = switch (a.kind) {
                    .ink => a.strokes,
                    .line => a.strokes[0..@min(a.strokes.len, 1)],
                    else => blk: {
                        if (a.strokes.len == 0 or a.strokes[0].len < 2) break :blk a.strokes;
                        const s0 = a.strokes[0];
                        const barbs = annotations.arrowHead(s0[0], s0[1], a.strokeWidth());
                        head = .{ barbs[0], s0[1], barbs[1] };
                        arrow_paths = .{ s0[0..2], &head };
                        break :blk &arrow_paths;
                    },
                };
                const paths = try gpa.alloc(?*c.PopplerPath, strokes.len);
                defer gpa.free(paths);
                @memset(paths, null);
                for (strokes, 0..) |st, k| {
                    // The path takes the points and frees them with g_free.
                    const raw: ?[*]c.PopplerPoint = @ptrCast(@alignCast(c.g_malloc_n(@max(st.len, 1), @sizeOf(c.PopplerPoint))));
                    const pts = raw orelse return error.OutOfMemory;
                    for (st, 0..) |pt, j| pts[j] = .{ .x = pt.x, .y = h - pt.y };
                    paths[k] = c.poppler_path_new_from_array(pts, st.len);
                }
                defer for (paths) |path| if (path) |pp| c.poppler_path_free(pp);
                c.poppler_annot_ink_set_ink_list(@ptrCast(annot), @ptrCast(paths.ptr), paths.len);
            }
        }
    }
};

fn sameCase(cp: u21) u21 {
    return cp;
}

fn lowerCase(cp: u21) u21 {
    return std.math.cast(u21, c.g_unichar_tolower(cp)) orelse cp;
}

fn toPoppler(color: u32) c.PopplerColor {
    return .{
        .red = @intCast(((color >> 16) & 0xff) * 257),
        .green = @intCast(((color >> 8) & 0xff) * 257),
        .blue = @intCast((color & 0xff) * 257),
    };
}

fn fromPoppler(col: c.PopplerColor) u32 {
    return (@as(u32, col.red >> 8) << 16) | (@as(u32, col.green >> 8) << 8) | (col.blue >> 8);
}

/// Render a page at px_scale device pixels per point, on white paper.
/// Night mode is applied when the page is drawn. Safe on any thread for
/// a page that no other thread uses.
pub fn renderPage(page: *c.PopplerPage, size: layout.Size, px_scale: f64) ?*c.cairo_surface_t {
    const w: c_int = @intFromFloat(@max(1, @ceil(size.w * px_scale)));
    const h: c_int = @intFromFloat(@max(1, @ceil(size.h * px_scale)));
    const surf = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h) orelse return null;
    if (c.cairo_surface_status(surf) != c.CAIRO_STATUS_SUCCESS) {
        c.cairo_surface_destroy(surf);
        return null;
    }
    const cr = c.cairo_create(surf);
    c.cairo_set_source_rgb(cr, 1, 1, 1);
    c.cairo_paint(cr);
    c.cairo_scale(cr, px_scale, px_scale);
    c.poppler_page_render_full(page, cr, 0, render_flags);
    c.cairo_destroy(cr);
    c.cairo_surface_flush(surf);
    return surf;
}

/// Night mode for one ARGB pixel: map luminance from white..black to
/// night_paper..night_ink, keeping some of the hue of colored content.
/// canvas.nightMatrices does the same on the GPU.
pub fn recolorPixel(px: u32) u32 {
    return recolorWith(px, night_paper, night_ink);
}

pub fn recolorWith(px: u32, to_paper: [3]u8, to_ink: [3]u8) u32 {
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
        const paper: i32 = to_paper[k];
        const ink: i32 = to_ink[k];
        // v = 255 (was black) -> ink, v = 0 (was white) -> paper.
        const m: u32 = @intCast(paper + @divTrunc((ink - paper) * v, 255));
        out |= m << @intCast(16 - 8 * k);
    }
    return out;
}

test "document api compiles" {
    std.testing.refAllDecls(Document);
}

test "recolor maps white to paper and black to ink" {
    const white = recolorPixel(0xffffffff);
    const black = recolorPixel(0xff000000);
    try std.testing.expectEqual(@as(u32, 0xff242429), white);
    try std.testing.expectEqual(@as(u32, 0xffdcdce2), black);
}