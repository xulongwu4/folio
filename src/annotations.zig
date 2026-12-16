const std = @import("std");
const text = @import("text.zig");
const bookmarks = @import("bookmarks.zig");

pub const Rect = text.Rect;

/// A point in page points. p scales the stroke width at this point (pen
/// pressure); 1 is the plain width.
pub const Point = struct { x: f64, y: f64, p: f64 = 1 };

pub const Kind = enum {
    highlight,
    underline,
    strikeout,
    note,
    ink,
    freetext,
    line,
    arrow,
    rect,
    ellipse,

    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .highlight => "Highlight",
            .underline => "Underline",
            .strikeout => "Strikeout",
            .note => "Note",
            .ink => "Drawing",
            .freetext => "Text",
            .line => "Line",
            .arrow => "Arrow",
            .rect => "Rectangle",
            .ellipse => "Ellipse",
        };
    }

    /// Kinds that are placed freely on the page rather than on text.
    pub fn movable(k: Kind) bool {
        return k == .note or k == .freetext or k.drawing();
    }

    /// Freehand drawings and shapes, which are drawn with a pen width.
    pub fn drawing(k: Kind) bool {
        return k == .ink or k.shape();
    }

    /// Shapes: two points in strokes[0], the ends of a line or arrow or
    /// two opposite corners of a rectangle or ellipse.
    pub fn shape(k: Kind) bool {
        return k == .line or k == .arrow or k == .rect or k == .ellipse;
    }
};

/// How a freehand drawing is drawn: a pen draws solid lines, a marker
/// draws wide translucent lines that blend with the page like highlights.
pub const Pen = enum { pen, marker };

/// Pen widths in points that [ and ] step through.
pub const widths = [_]f64{ 0.5, 0.75, 1, 1.5, 2, 3, 4, 6, 8, 12, 16, 24, 32 };

/// The width after w in widths, up or down.
pub fn stepWidth(w: f64, up: bool) f64 {
    if (up) {
        for (widths) |x| if (x > w + 1e-6) return x;
        return widths[widths.len - 1];
    }
    var i = widths.len;
    while (i > 0) {
        i -= 1;
        if (widths[i] < w - 1e-6) return widths[i];
    }
    return widths[0];
}

/// Opacity of markers in PDF files, where other viewers cannot multiply
/// them with the page.
pub const marker_export_opacity = 0.45;

/// The two other points of an arrow head at b, for a shaft from a: left
/// barb, then right barb. w is the pen width.
pub fn arrowHead(a: Point, b: Point, w: f64) [2]Point {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const len = @sqrt(dx * dx + dy * dy);
    if (len < 1e-9) return .{ b, b };
    const head = @min(len * 0.6, 5 + 3 * w);
    const ux = dx / len;
    const uy = dy / len;
    const ang = 0.45; // about 26 degrees
    const cs = @cos(ang);
    const sn = @sin(ang);
    return .{
        .{ .x = b.x - head * (ux * cs - uy * sn), .y = b.y - head * (uy * cs + ux * sn) },
        .{ .x = b.x - head * (ux * cs + uy * sn), .y = b.y - head * (uy * cs - ux * sn) },
    };
}

fn segDist(px: f64, py: f64, a: Point, b: Point) f64 {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const l2 = dx * dx + dy * dy;
    const t = if (l2 < 1e-12) 0 else std.math.clamp(((px - a.x) * dx + (py - a.y) * dy) / l2, 0, 1);
    const qx = a.x + t * dx - px;
    const qy = a.y + t * dy - py;
    return @sqrt(qx * qx + qy * qy);
}

fn polyDist(px: f64, py: f64, pts: []const Point) f64 {
    if (pts.len == 0) return std.math.inf(f64);
    if (pts.len == 1) return segDist(px, py, pts[0], pts[0]);
    var d = std.math.inf(f64);
    for (pts[0 .. pts.len - 1], pts[1..]) |a, b| d = @min(d, segDist(px, py, a, b));
    return d;
}

/// Smooth a freehand stroke: drop repeated points, average out the
/// jitter of the pointer with passes of a (1 2 1) filter, and thin out
/// points closer than 0.3 points. The ends stay where they are.
pub fn smooth(gpa: std.mem.Allocator, pts: []const Point, passes: usize) ![]Point {
    var a: std.ArrayList(Point) = .empty;
    errdefer a.deinit(gpa);
    for (pts) |q| {
        if (a.items.len > 0) {
            const l = a.items[a.items.len - 1];
            if (@abs(l.x - q.x) < 0.05 and @abs(l.y - q.y) < 0.05) continue;
        }
        try a.append(gpa, q);
    }
    if (a.items.len > 2 and passes > 0) {
        const tmp = try gpa.alloc(Point, a.items.len);
        defer gpa.free(tmp);
        for (0..passes) |_| {
            @memcpy(tmp, a.items);
            for (1..a.items.len - 1) |i| {
                const p0 = tmp[i - 1];
                const p1 = tmp[i];
                const p2 = tmp[i + 1];
                a.items[i] = .{ .x = (p0.x + 2 * p1.x + p2.x) / 4, .y = (p0.y + 2 * p1.y + p2.y) / 4, .p = (p0.p + 2 * p1.p + p2.p) / 4 };
            }
        }
    }
    // Thin out.
    if (a.items.len > 2) {
        var n: usize = 1;
        for (a.items[1 .. a.items.len - 1]) |q| {
            const l = a.items[n - 1];
            if (@abs(l.x - q.x) + @abs(l.y - q.y) < 0.3) continue;
            a.items[n] = q;
            n += 1;
        }
        a.items[n] = a.items[a.items.len - 1];
        a.items.len = n + 1;
    }
    return a.toOwnedSlice(gpa);
}

/// Frame of a text box.
pub const Box = enum {
    none,
    fill,
    border,

    pub fn next(b: Box) Box {
        return switch (b) {
            .none => .fill,
            .fill => .border,
            .border => .none,
        };
    }

    pub fn label(b: Box) []const u8 {
        return switch (b) {
            .none => "no box",
            .fill => "filled box",
            .border => "bordered box",
        };
    }
};

/// light tints highlights and box fills, strong draws marks, dark draws text.
pub const Color = struct { name: []const u8, light: u32, strong: u32, dark: u32 };

pub const default_palette = [_]Color{
    .{ .name = "yellow", .light = 0xffe066, .strong = 0xf5c211, .dark = 0x946c00 },
    .{ .name = "green", .light = 0xb2f2bb, .strong = 0x2ec27e, .dark = 0x1d7a46 },
    .{ .name = "blue", .light = 0xa5d8ff, .strong = 0x3584e4, .dark = 0x1a5fb4 },
    .{ .name = "pink", .light = 0xfcc2d7, .strong = 0xd6336c, .dark = 0xa61e4d },
    .{ .name = "orange", .light = 0xffc078, .strong = 0xe66100, .dark = 0xb34700 },
    .{ .name = "purple", .light = 0xd0bfff, .strong = 0x9141ac, .dark = 0x613583 },
};

/// The colors of keys 1-6; the config file can change them.
pub var palette: [default_palette.len]Color = default_palette;

/// Default color of text boxes.
pub const text_black: u32 = 0x1e1e1e;

/// The color of a new drawing with pen: markers use highlight colors.
pub fn penColor(pen: Pen, idx: usize) u32 {
    return colorFor(if (pen == .marker) .highlight else .ink, idx);
}

/// The color of palette entry idx for an existing annotation.
pub fn colorOf(a: Annot, idx: usize) u32 {
    return if (a.kind == .ink) penColor(a.pen, idx) else colorFor(a.kind, idx);
}

pub fn colorFor(kind: Kind, idx: usize) u32 {
    const c = palette[idx % palette.len];
    return switch (kind) {
        .highlight => c.light,
        .freetext => c.dark,
        else => c.strong,
    };
}

/// The light tint that goes with a palette color, for box fills.
pub fn tintOf(color: u32) u32 {
    for (palette) |c| if (c.light == color or c.strong == color or c.dark == color) return c.light;
    // Mix 15% of the color into white.
    var out: u32 = 0;
    inline for (.{ 16, 8, 0 }) |sh| {
        const v: u32 = (color >> sh) & 0xff;
        out |= ((255 * 85 + v * 15) / 100) << sh;
    }
    return out;
}

pub fn colorIndex(name: []const u8) ?usize {
    for (palette, 0..) |c, i| if (std.ascii.eqlIgnoreCase(c.name, name)) return i;
    return null;
}

/// Size of a sticky-note icon, in page points.
pub const note_size = 18.0;

/// One annotation. Geometry is in page points with a top-left origin.
/// Markup uses rects (one per line); notes use rects[0] as the icon box;
/// ink uses strokes; text boxes use rects[0] as the box and contents as
/// the text.
pub const Annot = struct {
    id: u64 = 0,
    kind: Kind,
    page: u32,
    color: u32,
    rects: []const Rect = &.{},
    strokes: []const []const Point = &.{},
    contents: []const u8 = "",
    text: []const u8 = "",
    /// Text boxes: font size in points, frame, and wrap width in points
    /// (0: the box grows with the text).
    font_size: f64 = 12,
    box: Box = .none,
    width: f64 = 0,
    /// Text boxes: font family; empty means Helvetica (older files).
    font: []const u8 = "",
    /// Drawings and shapes: pen width in points; 0 means the width of
    /// older files.
    line_width: f64 = 0,
    pen: Pen = .pen,

    pub fn strokeWidth(a: Annot) f64 {
        return if (a.line_width > 0) a.line_width else 2;
    }

    /// Highlights and markers multiply with the page in day mode.
    pub fn multiplies(a: Annot) bool {
        return a.kind == .highlight or (a.kind == .ink and a.pen == .marker);
    }

    /// The bounds with the width of the pen and arrow heads.
    pub fn extent(a: Annot) Rect {
        const b = a.bounds();
        if (!a.kind.drawing()) return b;
        var e = a.strokeWidth() / 2 + 0.5;
        if (a.kind == .arrow) e += 5 + 3 * a.strokeWidth();
        return .{ .x1 = b.x1 - e, .y1 = b.y1 - e, .x2 = b.x2 + e, .y2 = b.y2 + e };
    }

    /// The distance from (x, y) to the lines of a drawing or shape.
    pub fn distance(a: Annot, x: f64, y: f64) f64 {
        switch (a.kind) {
            .ink => {
                var d = std.math.inf(f64);
                for (a.strokes) |st| d = @min(d, polyDist(x, y, st));
                return d;
            },
            .line, .arrow, .rect, .ellipse => {
                if (a.strokes.len == 0 or a.strokes[0].len < 2) return std.math.inf(f64);
                const p0 = a.strokes[0][0];
                const p1 = a.strokes[0][1];
                switch (a.kind) {
                    .line => return segDist(x, y, p0, p1),
                    .arrow => {
                        const h = arrowHead(p0, p1, a.strokeWidth());
                        return @min(segDist(x, y, p0, p1), @min(segDist(x, y, h[0], p1), segDist(x, y, h[1], p1)));
                    },
                    .rect => {
                        const c = [4]Point{ .{ .x = p0.x, .y = p0.y }, .{ .x = p1.x, .y = p0.y }, .{ .x = p1.x, .y = p1.y }, .{ .x = p0.x, .y = p1.y } };
                        var d = std.math.inf(f64);
                        for (0..4) |i| d = @min(d, segDist(x, y, c[i], c[(i + 1) % 4]));
                        return d;
                    },
                    else => {
                        const cx = (p0.x + p1.x) / 2;
                        const cy = (p0.y + p1.y) / 2;
                        const rx = @abs(p1.x - p0.x) / 2;
                        const ry = @abs(p1.y - p0.y) / 2;
                        var d = std.math.inf(f64);
                        var prev = Point{ .x = cx + rx, .y = cy };
                        const n = 64;
                        for (1..n + 1) |i| {
                            const t = @as(f64, @floatFromInt(i)) / n * 2 * std.math.pi;
                            const q = Point{ .x = cx + rx * @cos(t), .y = cy + ry * @sin(t) };
                            d = @min(d, segDist(x, y, prev, q));
                            prev = q;
                        }
                        return d;
                    },
                }
            },
            else => return std.math.inf(f64),
        }
    }

    /// The stroke of a drawing within r points of (x, y): its index for
    /// freehand drawings, 0 for shapes.
    pub fn strokeNear(a: Annot, x: f64, y: f64, r: f64) ?usize {
        const reach = r + a.strokeWidth() / 2;
        if (a.kind == .ink) {
            for (a.strokes, 0..) |st, i| if (polyDist(x, y, st) <= reach) return i;
            return null;
        }
        if (a.kind.shape() and a.distance(x, y) <= reach) return 0;
        return null;
    }

    /// The points that resize a drawing when dragged: the ends of lines
    /// and arrows, or the corners of the bounds (top left, top right,
    /// bottom right, bottom left).
    pub fn handles(a: Annot, out: *[4]Point) usize {
        if ((a.kind == .line or a.kind == .arrow) and a.strokes.len > 0 and a.strokes[0].len >= 2) {
            out[0] = a.strokes[0][0];
            out[1] = a.strokes[0][1];
            return 2;
        }
        if (!a.kind.drawing()) return 0;
        const b = a.bounds();
        out.* = .{ .{ .x = b.x1, .y = b.y1 }, .{ .x = b.x2, .y = b.y1 }, .{ .x = b.x2, .y = b.y2 }, .{ .x = b.x1, .y = b.y2 } };
        return 4;
    }

    /// A copy with handle moved to (x, y); caller frees. Corners of
    /// freehand drawings scale them from the opposite corner.
    pub fn reshape(a: Annot, gpa: std.mem.Allocator, handle: usize, x: f64, y: f64) !Annot {
        const out = try a.clone(gpa);
        if (out.strokes.len == 0) return out;
        const first: []Point = @constCast(out.strokes[0]);
        switch (a.kind) {
            .line, .arrow => if (first.len >= 2) {
                first[@min(handle, 1)] = .{ .x = x, .y = y };
            },
            .rect, .ellipse => if (first.len >= 2) {
                var corners: [4]Point = undefined;
                _ = a.handles(&corners);
                const opp = corners[(handle + 2) % 4];
                first[0] = .{ .x = opp.x, .y = opp.y };
                first[1] = .{ .x = x, .y = y };
            },
            .ink => {
                var corners: [4]Point = undefined;
                _ = a.handles(&corners);
                const opp = corners[(handle + 2) % 4];
                const old = corners[handle % 4];
                const sx = if (@abs(old.x - opp.x) > 0.01) @max(0.02, (x - opp.x) / (old.x - opp.x)) else 1;
                const sy = if (@abs(old.y - opp.y) > 0.01) @max(0.02, (y - opp.y) / (old.y - opp.y)) else 1;
                for (out.strokes) |st| for (@constCast(st)) |*q| {
                    q.x = opp.x + (q.x - opp.x) * sx;
                    q.y = opp.y + (q.y - opp.y) * sy;
                };
            },
            else => {},
        }
        return out;
    }

    pub fn clone(a: Annot, gpa: std.mem.Allocator) !Annot {
        var out = a;
        out.rects = try gpa.dupe(Rect, a.rects);
        errdefer gpa.free(out.rects);
        const strokes = try gpa.alloc([]const Point, a.strokes.len);
        var done: usize = 0;
        errdefer {
            for (strokes[0..done]) |s| gpa.free(s);
            gpa.free(strokes);
        }
        for (a.strokes, 0..) |s, i| {
            strokes[i] = try gpa.dupe(Point, s);
            done += 1;
        }
        out.strokes = strokes;
        out.contents = try gpa.dupe(u8, a.contents);
        errdefer gpa.free(out.contents);
        out.text = try gpa.dupe(u8, a.text);
        errdefer gpa.free(out.text);
        out.font = try gpa.dupe(u8, a.font);
        return out;
    }

    pub fn free(a: Annot, gpa: std.mem.Allocator) void {
        gpa.free(a.rects);
        for (a.strokes) |s| gpa.free(s);
        gpa.free(a.strokes);
        gpa.free(a.contents);
        gpa.free(a.text);
        gpa.free(a.font);
    }

    /// A copy moved by (dx, dy) points; caller frees.
    pub fn offset(a: Annot, gpa: std.mem.Allocator, dx: f64, dy: f64) !Annot {
        const out = try a.clone(gpa);
        for (@constCast(out.rects)) |*r| r.* = .{ .x1 = r.x1 + dx, .y1 = r.y1 + dy, .x2 = r.x2 + dx, .y2 = r.y2 + dy };
        for (out.strokes) |st| for (@constCast(st)) |*p| {
            p.x += dx;
            p.y += dy;
        };
        return out;
    }

    pub fn bounds(a: Annot) Rect {
        var r: ?Rect = null;
        for (a.rects) |q| r = if (r) |b| b.unite(q) else q;
        for (a.strokes) |s| for (s) |p| {
            const q = Rect{ .x1 = p.x, .y1 = p.y, .x2 = p.x, .y2 = p.y };
            r = if (r) |b| b.unite(q) else q;
        };
        return r orelse .{ .x1 = 0, .y1 = 0, .x2 = 0, .y2 = 0 };
    }

    pub fn hit(a: Annot, x: f64, y: f64) bool {
        switch (a.kind) {
            .ink, .line, .arrow, .rect, .ellipse => return a.distance(x, y) <= @max(4, a.strokeWidth() / 2 + 2),
            else => {
                for (a.rects) |q| if (q.contains(x, y, 1)) return true;
                return false;
            },
        }
    }

    fn before(a: Annot, b: Annot) bool {
        if (a.page != b.page) return a.page < b.page;
        const ra = a.bounds();
        const rb = b.bounds();
        if (ra.y1 != rb.y1) return ra.y1 < rb.y1;
        if (ra.x1 != rb.x1) return ra.x1 < rb.x1;
        return a.id < b.id;
    }
};

pub const Fingerprint = struct { size: i64 = 0, mtime: u64 = 0 };

pub const FileFormat = struct {
    version: u32 = 1,
    uri: []const u8 = "",
    pdf: Fingerprint = .{},
    dirty: bool = false,
    annotations: []const Annot = &.{},
    bookmarks: []const bookmarks.Bookmark = &.{},
};

/// One change. Changes with the same nonzero group undo together.
const Op = struct { id: u64, before: ?Annot, after: ?Annot, group: u64 = 0 };

const max_history = 200;

/// Annotations of one document, kept sorted in reading order, with undo.
pub const Store = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList(Annot) = .empty,
    undo_ops: std.ArrayList(Op) = .empty,
    redo_ops: std.ArrayList(Op) = .empty,
    next_id: u64 = 1,
    /// True while there are changes not yet written into the PDF.
    dirty: bool = false,
    /// Bumped on every change.
    version: u64 = 0,
    /// Group of the changes being recorded, 0 for none.
    group: u64 = 0,
    next_group: u64 = 1,

    pub fn init(gpa: std.mem.Allocator) Store {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Store) void {
        self.clear();
        self.items.deinit(self.gpa);
        self.undo_ops.deinit(self.gpa);
        self.redo_ops.deinit(self.gpa);
    }

    fn freeOps(self: *Store, ops: *std.ArrayList(Op)) void {
        for (ops.items) |op| {
            if (op.before) |b| b.free(self.gpa);
            if (op.after) |a| a.free(self.gpa);
        }
        ops.clearRetainingCapacity();
    }

    pub fn clear(self: *Store) void {
        for (self.items.items) |a| a.free(self.gpa);
        self.items.clearRetainingCapacity();
        self.freeOps(&self.undo_ops);
        self.freeOps(&self.redo_ops);
        self.next_id = 1;
        self.dirty = false;
        self.version +%= 1;
    }

    /// Replace everything with already-owned items and forget history.
    pub fn adopt(self: *Store, items: []const Annot, dirty: bool) !void {
        self.clear();
        for (items) |a| {
            var owned = a;
            if (owned.id == 0 or self.index(owned.id) != null) owned.id = self.next_id;
            self.next_id = @max(self.next_id, owned.id + 1);
            try self.insert(owned);
        }
        self.dirty = dirty;
    }

    pub fn index(self: *const Store, id: u64) ?usize {
        for (self.items.items, 0..) |a, i| if (a.id == id) return i;
        return null;
    }

    pub fn get(self: *const Store, id: u64) ?*const Annot {
        return if (self.index(id)) |i| &self.items.items[i] else null;
    }

    pub fn canUndo(self: *const Store) bool {
        return self.undo_ops.items.len > 0;
    }

    pub fn canRedo(self: *const Store) bool {
        return self.redo_ops.items.len > 0;
    }

    fn insert(self: *Store, a: Annot) !void {
        var at: usize = self.items.items.len;
        for (self.items.items, 0..) |b, i| {
            if (a.before(b)) {
                at = i;
                break;
            }
        }
        try self.items.insert(self.gpa, at, a);
    }

    /// Record the next changes as one step for undo, until endGroup.
    pub fn beginGroup(self: *Store) void {
        self.group = self.next_group;
        self.next_group += 1;
    }

    pub fn endGroup(self: *Store) void {
        self.group = 0;
    }

    fn record(self: *Store, op_in: Op) !void {
        var op = op_in;
        op.group = self.group;
        self.freeOps(&self.redo_ops);
        if (self.undo_ops.items.len >= max_history) {
            const old = self.undo_ops.orderedRemove(0);
            if (old.before) |b| b.free(self.gpa);
            if (old.after) |a| a.free(self.gpa);
        }
        try self.undo_ops.append(self.gpa, op);
        self.dirty = true;
        self.version +%= 1;
    }

    /// Add an annotation (copied) and return its id.
    pub fn add(self: *Store, a: Annot) !u64 {
        var owned = try a.clone(self.gpa);
        owned.id = self.next_id;
        self.next_id += 1;
        errdefer owned.free(self.gpa);
        const after = try owned.clone(self.gpa);
        errdefer after.free(self.gpa);
        try self.insert(owned);
        try self.record(.{ .id = owned.id, .before = null, .after = after });
        return owned.id;
    }

    pub fn remove(self: *Store, id: u64) !void {
        const i = self.index(id) orelse return;
        const old = self.items.orderedRemove(i);
        self.record(.{ .id = id, .before = old, .after = null }) catch |e| {
            old.free(self.gpa);
            return e;
        };
    }

    /// Replace annotation id with a copy of a (id is kept).
    pub fn update(self: *Store, id: u64, a: Annot) !void {
        const i = self.index(id) orelse return;
        var owned = try a.clone(self.gpa);
        owned.id = id;
        errdefer owned.free(self.gpa);
        const after = try owned.clone(self.gpa);
        errdefer after.free(self.gpa);
        const old = self.items.orderedRemove(i);
        try self.insert(owned);
        try self.record(.{ .id = id, .before = old, .after = after });
    }

    /// Set annotation id to a copy of value, or delete it when null.
    fn apply(self: *Store, id: u64, value: ?Annot) !void {
        if (self.index(id)) |i| self.items.orderedRemove(i).free(self.gpa);
        if (value) |v| try self.insert(try v.clone(self.gpa));
        self.dirty = true;
        self.version +%= 1;
    }

    /// Undo the last change; returns the id it touched.
    pub fn undo(self: *Store) !?u64 {
        var last: ?u64 = null;
        while (self.undo_ops.pop()) |op| {
            try self.apply(op.id, op.before);
            try self.redo_ops.append(self.gpa, op);
            last = op.id;
            const next = self.undo_ops.getLastOrNull() orelse break;
            if (op.group == 0 or next.group != op.group) break;
        }
        return last;
    }

    pub fn redo(self: *Store) !?u64 {
        var last: ?u64 = null;
        while (self.redo_ops.pop()) |op| {
            try self.apply(op.id, op.after);
            try self.undo_ops.append(self.gpa, op);
            last = op.id;
            const next = self.redo_ops.getLastOrNull() orelse break;
            if (op.group == 0 or next.group != op.group) break;
        }
        return last;
    }

    pub fn toJson(self: *const Store, gpa: std.mem.Allocator, uri: []const u8, fp: Fingerprint, marks: []const bookmarks.Bookmark) ![]u8 {
        return std.json.Stringify.valueAlloc(gpa, FileFormat{
            .uri = uri,
            .pdf = fp,
            .dirty = self.dirty,
            .annotations = self.items.items,
            .bookmarks = marks,
        }, .{ .whitespace = .indent_1 });
    }
};

pub const Loaded = struct {
    pdf: Fingerprint,
    dirty: bool,
    items: []Annot,
    /// The titles are owned.
    bookmarks: []bookmarks.Bookmark = &.{},

    pub fn deinit(self: Loaded, gpa: std.mem.Allocator) void {
        for (self.items) |a| a.free(gpa);
        gpa.free(self.items);
        self.freeBookmarks(gpa);
    }

    pub fn freeBookmarks(self: Loaded, gpa: std.mem.Allocator) void {
        for (self.bookmarks) |b| gpa.free(b.title);
        gpa.free(self.bookmarks);
    }
};

pub fn fromJson(gpa: std.mem.Allocator, bytes: []const u8) !Loaded {
    const parsed = try std.json.parseFromSlice(FileFormat, gpa, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    const items = try gpa.alloc(Annot, parsed.value.annotations.len);
    var done: usize = 0;
    errdefer {
        for (items[0..done]) |a| a.free(gpa);
        gpa.free(items);
    }
    for (parsed.value.annotations, 0..) |a, i| {
        items[i] = try a.clone(gpa);
        done += 1;
    }
    const marks = try gpa.alloc(bookmarks.Bookmark, parsed.value.bookmarks.len);
    var marks_done: usize = 0;
    errdefer {
        for (marks[0..marks_done]) |b| gpa.free(b.title);
        gpa.free(marks);
    }
    for (parsed.value.bookmarks, 0..) |b, i| {
        marks[i] = b;
        marks[i].title = try gpa.dupe(u8, b.title);
        marks_done += 1;
    }
    return .{ .pdf = parsed.value.pdf, .dirty = parsed.value.dirty, .items = items, .bookmarks = marks };
}

fn hl(page: u32, y: f64) Annot {
    return .{ .kind = .highlight, .page = page, .color = 0xffe066, .rects = &.{.{ .x1 = 10, .y1 = y, .x2 = 50, .y2 = y + 10 }}, .text = "word" };
}

test "store keeps reading order and undoes" {
    const gpa = std.testing.allocator;
    var s = Store.init(gpa);
    defer s.deinit();
    const a = try s.add(hl(2, 100));
    const b = try s.add(hl(1, 300));
    const c = try s.add(hl(2, 50));
    try std.testing.expectEqual(b, s.items.items[0].id);
    try std.testing.expectEqual(c, s.items.items[1].id);
    try std.testing.expectEqual(a, s.items.items[2].id);

    var changed = hl(2, 100);
    changed.contents = "a note";
    try s.update(a, changed);
    try std.testing.expectEqualStrings("a note", s.get(a).?.contents);
    try s.remove(c);
    try std.testing.expectEqual(@as(usize, 2), s.items.items.len);

    try std.testing.expectEqual(@as(?u64, c), try s.undo());
    try std.testing.expectEqual(@as(usize, 3), s.items.items.len);
    try std.testing.expectEqual(@as(?u64, a), try s.undo());
    try std.testing.expectEqualStrings("", s.get(a).?.contents);
    try std.testing.expectEqual(@as(?u64, a), try s.redo());
    try std.testing.expectEqualStrings("a note", s.get(a).?.contents);

    _ = try s.add(hl(0, 0));
    try std.testing.expect(!s.canRedo());
    while (try s.undo()) |_| {}
    try std.testing.expectEqual(@as(usize, 0), s.items.items.len);
}

test "json round trip" {
    const gpa = std.testing.allocator;
    var s = Store.init(gpa);
    defer s.deinit();
    _ = try s.add(hl(3, 20));
    _ = try s.add(.{
        .kind = .ink,
        .page = 0,
        .color = 0x3584e4,
        .strokes = &.{&.{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 } }},
    });
    const json = try s.toJson(gpa, "file:///x.pdf", .{ .size = 10, .mtime = 99 }, &.{
        .{ .page = 4, .frac = 0.5, .title = "Proofs" },
        .{ .page = 7, .mark = 'a' },
    });
    defer gpa.free(json);

    const loaded = try fromJson(gpa, json);
    defer gpa.free(loaded.items);
    defer loaded.freeBookmarks(gpa);
    try std.testing.expectEqual(@as(usize, 2), loaded.bookmarks.len);
    try std.testing.expectEqualStrings("Proofs", loaded.bookmarks[0].title);
    try std.testing.expectEqual(@as(f64, 0.5), loaded.bookmarks[0].frac);
    try std.testing.expectEqual(@as(u8, 'a'), loaded.bookmarks[1].mark);
    try std.testing.expect(loaded.dirty);
    try std.testing.expectEqual(@as(u64, 99), loaded.pdf.mtime);
    var t = Store.init(gpa);
    defer t.deinit();
    try t.adopt(loaded.items, loaded.dirty);
    try std.testing.expectEqual(@as(usize, 2), t.items.items.len);
    try std.testing.expectEqual(Kind.ink, t.items.items[0].kind);
    try std.testing.expectEqual(@as(f64, 4), t.items.items[0].strokes[0][1].y);
    try std.testing.expectEqualStrings("word", t.items.items[1].text);
    try std.testing.expectEqual(@as(u64, 3), t.next_id);
}

test "text box fields survive json and offset" {
    const gpa = std.testing.allocator;
    var store = Store.init(gpa);
    defer store.deinit();
    const rect = [1]Rect{.{ .x1 = 10, .y1 = 20, .x2 = 60, .y2 = 40 }};
    const id = try store.add(.{ .kind = .freetext, .page = 1, .color = text_black, .rects = &rect, .contents = "hello", .font_size = 18, .box = .border, .width = 50, .font = "Figtree" });
    const json = try store.toJson(gpa, "file:///x.pdf", .{}, &.{});
    defer gpa.free(json);
    const loaded = try fromJson(gpa, json);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), loaded.items.len);
    const a = loaded.items[0];
    try std.testing.expectEqual(Kind.freetext, a.kind);
    try std.testing.expectEqual(Box.border, a.box);
    try std.testing.expectEqual(@as(f64, 18), a.font_size);
    try std.testing.expectEqual(@as(f64, 50), a.width);
    try std.testing.expectEqualStrings("hello", a.contents);
    try std.testing.expectEqualStrings("Figtree", a.font);
    const moved = try store.get(id).?.offset(gpa, 5, -2);
    defer moved.free(gpa);
    try std.testing.expectEqual(@as(f64, 15), moved.rects[0].x1);
    try std.testing.expectEqual(@as(f64, 18), moved.rects[0].y1);
    try std.testing.expectEqual(@as(u32, 0xffe066), tintOf(colorFor(.freetext, 0)));
    try std.testing.expect(Kind.freetext.movable() and !Kind.highlight.movable());
}

test "drawings: hits, handles, reshape and groups" {
    const gpa = std.testing.allocator;
    const line_pts = [_]Point{ .{ .x = 10, .y = 10 }, .{ .x = 50, .y = 10 } };
    const line = Annot{ .kind = .line, .page = 0, .color = 0, .strokes = &.{&line_pts}, .line_width = 2 };
    try std.testing.expect(line.hit(30, 12));
    try std.testing.expect(!line.hit(30, 20));
    const rect_pts = [_]Point{ .{ .x = 50, .y = 40 }, .{ .x = 10, .y = 10 } };
    const rect = Annot{ .kind = .rect, .page = 0, .color = 0, .strokes = &.{&rect_pts} };
    try std.testing.expect(rect.hit(10, 25));
    try std.testing.expect(!rect.hit(30, 25)); // inside, away from the edges
    try std.testing.expectEqual(@as(?usize, 0), rect.strokeNear(50, 30, 1));
    const ell_pts = [_]Point{ .{ .x = 0, .y = 0 }, .{ .x = 40, .y = 20 } };
    const ell = Annot{ .kind = .ellipse, .page = 0, .color = 0, .strokes = &.{&ell_pts} };
    try std.testing.expect(ell.hit(20, 0.5));
    try std.testing.expect(!ell.hit(20, 10));

    var hs: [4]Point = undefined;
    try std.testing.expectEqual(@as(usize, 4), rect.handles(&hs));
    try std.testing.expectEqual(@as(f64, 10), hs[0].x);
    // Drag the bottom right corner; the top left stays.
    const bigger = try rect.reshape(gpa, 2, 70, 60);
    defer bigger.free(gpa);
    const b = bigger.bounds();
    try std.testing.expectEqual(@as(f64, 10), b.x1);
    try std.testing.expectEqual(@as(f64, 70), b.x2);
    try std.testing.expectEqual(@as(f64, 60), b.y2);

    const ink_pts = [_]Point{ .{ .x = 0, .y = 0 }, .{ .x = 10, .y = 10 } };
    const ink = Annot{ .kind = .ink, .page = 0, .color = 0, .strokes = &.{&ink_pts} };
    const scaled = try ink.reshape(gpa, 2, 20, 30);
    defer scaled.free(gpa);
    try std.testing.expectEqual(@as(f64, 20), scaled.strokes[0][1].x);
    try std.testing.expectEqual(@as(f64, 30), scaled.strokes[0][1].y);

    // A group of changes undoes and redoes as one step.
    var s = Store.init(gpa);
    defer s.deinit();
    const keep = try s.add(line);
    s.beginGroup();
    const x = try s.add(rect);
    const y = try s.add(ell);
    s.endGroup();
    try std.testing.expectEqual(@as(usize, 3), s.items.items.len);
    _ = try s.undo();
    try std.testing.expectEqual(@as(usize, 1), s.items.items.len);
    try std.testing.expect(s.get(keep) != null);
    _ = try s.redo();
    try std.testing.expect(s.get(x) != null and s.get(y) != null);
    _ = try s.undo();
    _ = try s.undo();
    try std.testing.expectEqual(@as(usize, 0), s.items.items.len);
}

test "smoothing keeps the ends and evens out jitter" {
    const gpa = std.testing.allocator;
    var raw: [40]Point = undefined;
    for (&raw, 0..) |*q, i| {
        const fi: f64 = @floatFromInt(i);
        q.* = .{ .x = fi, .y = if (i % 2 == 0) 0.6 else -0.6 };
    }
    const sm = try smooth(gpa, &raw, 2);
    defer gpa.free(sm);
    try std.testing.expectEqual(raw[0].x, sm[0].x);
    try std.testing.expectEqual(raw[39].x, sm[sm.len - 1].x);
    for (sm[1 .. sm.len - 1]) |q| try std.testing.expect(@abs(q.y) < 0.2);
    try std.testing.expectEqual(@as(f64, 3), stepWidth(2, true));
    try std.testing.expectEqual(@as(f64, 1.5), stepWidth(2, false));
    try std.testing.expectEqual(@as(f64, 0.5), stepWidth(0.5, false));
}
