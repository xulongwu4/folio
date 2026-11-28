const std = @import("std");
const text = @import("text.zig");

pub const Rect = text.Rect;

pub const Point = struct { x: f64, y: f64 };

pub const Kind = enum {
    highlight,
    underline,
    strikeout,
    note,
    ink,

    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .highlight => "Highlight",
            .underline => "Underline",
            .strikeout => "Strikeout",
            .note => "Note",
            .ink => "Drawing",
        };
    }
};

pub const Color = struct { name: []const u8, light: u32, strong: u32 };

pub const palette = [_]Color{
    .{ .name = "yellow", .light = 0xffe066, .strong = 0xf5c211 },
    .{ .name = "green", .light = 0xb2f2bb, .strong = 0x2ec27e },
    .{ .name = "blue", .light = 0xa5d8ff, .strong = 0x3584e4 },
    .{ .name = "pink", .light = 0xfcc2d7, .strong = 0xd6336c },
    .{ .name = "orange", .light = 0xffc078, .strong = 0xe66100 },
    .{ .name = "purple", .light = 0xd0bfff, .strong = 0x9141ac },
};

pub fn colorFor(kind: Kind, idx: usize) u32 {
    const c = palette[idx % palette.len];
    return if (kind == .highlight) c.light else c.strong;
}

pub fn colorIndex(name: []const u8) ?usize {
    for (palette, 0..) |c, i| if (std.ascii.eqlIgnoreCase(c.name, name)) return i;
    return null;
}

/// Size of a sticky-note icon, in page points.
pub const note_size = 18.0;

/// One annotation. Geometry is in page points with a top-left origin.
/// Markup uses rects (one per line); notes use rects[0] as the icon box;
/// ink uses strokes.
pub const Annot = struct {
    id: u64 = 0,
    kind: Kind,
    page: u32,
    color: u32,
    rects: []const Rect = &.{},
    strokes: []const []const Point = &.{},
    contents: []const u8 = "",
    text: []const u8 = "",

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
        return out;
    }

    pub fn free(a: Annot, gpa: std.mem.Allocator) void {
        gpa.free(a.rects);
        for (a.strokes) |s| gpa.free(s);
        gpa.free(a.strokes);
        gpa.free(a.contents);
        gpa.free(a.text);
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
            .ink => {
                for (a.strokes) |s| for (s) |p| {
                    if (@abs(p.x - x) <= 4 and @abs(p.y - y) <= 4) return true;
                };
                return false;
            },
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
};

const Op = struct { id: u64, before: ?Annot, after: ?Annot };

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

    fn record(self: *Store, op: Op) !void {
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
        const op = self.undo_ops.pop() orelse return null;
        try self.apply(op.id, op.before);
        try self.redo_ops.append(self.gpa, op);
        return op.id;
    }

    pub fn redo(self: *Store) !?u64 {
        const op = self.redo_ops.pop() orelse return null;
        try self.apply(op.id, op.after);
        try self.undo_ops.append(self.gpa, op);
        return op.id;
    }

    pub fn toJson(self: *const Store, gpa: std.mem.Allocator, uri: []const u8, fp: Fingerprint) ![]u8 {
        return std.json.Stringify.valueAlloc(gpa, FileFormat{
            .uri = uri,
            .pdf = fp,
            .dirty = self.dirty,
            .annotations = self.items.items,
        }, .{ .whitespace = .indent_1 });
    }
};

pub const Loaded = struct {
    pdf: Fingerprint,
    dirty: bool,
    items: []Annot,

    pub fn deinit(self: Loaded, gpa: std.mem.Allocator) void {
        for (self.items) |a| a.free(gpa);
        gpa.free(self.items);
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
    return .{ .pdf = parsed.value.pdf, .dirty = parsed.value.dirty, .items = items };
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
    const json = try s.toJson(gpa, "file:///x.pdf", .{ .size = 10, .mtime = 99 });
    defer gpa.free(json);

    const loaded = try fromJson(gpa, json);
    defer gpa.free(loaded.items);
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
