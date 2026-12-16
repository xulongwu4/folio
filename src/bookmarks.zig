//! Bookmarks: places in a document that the user named or marked with a
//! letter. Pure data, so it is unit tested without GTK.
const std = @import("std");

pub const Bookmark = struct {
    page: u32 = 0,
    /// Offset of the place inside the page, as a fraction of its height
    /// (see layout.ViewState).
    frac: f64 = 0,
    title: []const u8 = "",
    /// Letter of the mark that jumps here, or 0.
    mark: u8 = 0,
};

/// Places on one page closer than this fraction of its height are the
/// same place.
pub const tolerance = 0.02;

/// Marks are named with ASCII letters.
pub fn isMark(ch: u21) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z');
}

fn order(b: Bookmark, page: u32, frac: f64) std.math.Order {
    if (b.page != page) return std.math.order(b.page, page);
    if (@abs(b.frac - frac) < tolerance) return .eq;
    return std.math.order(b.frac, frac);
}

/// The bookmarks of one document, in reading order.
pub const List = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList(Bookmark) = .empty,
    /// Counts the changes, so the owner knows when to save.
    version: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) List {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *List) void {
        for (self.items.items) |b| self.gpa.free(b.title);
        self.items.deinit(self.gpa);
    }

    /// Replace the list with copies of loaded bookmarks.
    pub fn adopt(self: *List, loaded: []const Bookmark) !void {
        for (self.items.items) |b| self.gpa.free(b.title);
        self.items.clearRetainingCapacity();
        self.version +%= 1;
        for (loaded) |b| {
            if (self.at(b.page, b.frac) != null) continue;
            const i = try self.insert(b.page, b.frac, b.title);
            if (isMark(b.mark) and self.findMark(b.mark) == null) self.items.items[i].mark = b.mark;
        }
    }

    fn insert(self: *List, page: u32, frac: f64, title: []const u8) !usize {
        const own = try self.gpa.dupe(u8, title);
        errdefer self.gpa.free(own);
        var i: usize = 0;
        while (i < self.items.items.len and order(self.items.items[i], page, frac) == .lt) i += 1;
        try self.items.insert(self.gpa, i, .{ .page = page, .frac = frac, .title = own });
        return i;
    }

    /// Index of the bookmark at a place.
    pub fn at(self: *const List, page: u32, frac: f64) ?usize {
        for (self.items.items, 0..) |b, i| if (order(b, page, frac) == .eq) return i;
        return null;
    }

    /// Bookmark a place, or rename the bookmark that is already there.
    /// Returns its index.
    pub fn add(self: *List, page: u32, frac: f64, title: []const u8) !usize {
        if (self.at(page, frac)) |i| {
            const own = try self.gpa.dupe(u8, title);
            self.gpa.free(self.items.items[i].title);
            self.items.items[i].title = own;
            self.version +%= 1;
            return i;
        }
        const i = try self.insert(page, frac, title);
        self.version +%= 1;
        return i;
    }

    pub fn remove(self: *List, index: usize) void {
        self.gpa.free(self.items.orderedRemove(index).title);
        self.version +%= 1;
    }

    pub fn findMark(self: *const List, letter: u8) ?usize {
        for (self.items.items, 0..) |b, i| if (b.mark == letter) return i;
        return null;
    }

    /// Move a mark to a place. A bookmark that was only the old place of
    /// the mark goes away. Returns the index of the marked bookmark.
    pub fn setMark(self: *List, letter: u8, page: u32, frac: f64) !usize {
        const target = self.at(page, frac);
        if (self.findMark(letter)) |old| {
            if (target == old) return old;
            self.items.items[old].mark = 0;
            if (self.items.items[old].title.len == 0) {
                self.remove(old);
                if (target) |t| if (t > old) {
                    self.items.items[t - 1].mark = letter;
                    return t - 1;
                };
            }
        }
        const i = target orelse try self.insert(page, frac, "");
        self.items.items[i].mark = letter;
        self.version +%= 1;
        return i;
    }

    /// The n-th bookmark after a place, wrapping around.
    pub fn next(self: *const List, page: u32, frac: f64, n: usize) ?usize {
        const len = self.items.items.len;
        if (len == 0) return null;
        var i: usize = 0;
        while (i < len and order(self.items.items[i], page, frac) != .gt) i += 1;
        return (i + (@max(n, 1) - 1)) % len;
    }

    /// The n-th bookmark before a place, wrapping around.
    pub fn prev(self: *const List, page: u32, frac: f64, n: usize) ?usize {
        const len = self.items.items.len;
        if (len == 0) return null;
        var i: usize = 0;
        while (i < len and order(self.items.items[i], page, frac) == .lt) i += 1;
        // i is the first bookmark at or after the place.
        return (i + len - 1 - (@max(n, 1) - 1) % len) % len;
    }

    pub fn hasPage(self: *const List, page: usize) bool {
        for (self.items.items) |b| if (b.page == page) return true;
        return false;
    }
};

const testing = std.testing;

test "bookmarks stay in reading order" {
    var l = List.init(testing.allocator);
    defer l.deinit();
    _ = try l.add(4, 0.5, "late");
    _ = try l.add(1, 0.9, "second");
    try testing.expectEqual(@as(usize, 0), try l.add(1, 0.1, "first"));
    try testing.expectEqualStrings("first", l.items.items[0].title);
    try testing.expectEqualStrings("second", l.items.items[1].title);
    try testing.expectEqualStrings("late", l.items.items[2].title);
    try testing.expect(l.hasPage(4));
    try testing.expect(!l.hasPage(2));
}

test "adding at a bookmarked place renames" {
    var l = List.init(testing.allocator);
    defer l.deinit();
    _ = try l.add(2, 0.30, "");
    const v = l.version;
    try testing.expectEqual(@as(usize, 0), try l.add(2, 0.31, "Proof"));
    try testing.expectEqual(@as(usize, 1), l.items.items.len);
    try testing.expectEqualStrings("Proof", l.items.items[0].title);
    try testing.expect(l.version != v);
    try testing.expectEqual(@as(?usize, 0), l.at(2, 0.29));
    try testing.expectEqual(@as(?usize, null), l.at(2, 0.4));
    try testing.expectEqual(@as(?usize, null), l.at(3, 0.3));
    l.remove(0);
    try testing.expectEqual(@as(usize, 0), l.items.items.len);
}

test "next and previous wrap around" {
    var l = List.init(testing.allocator);
    defer l.deinit();
    try testing.expectEqual(@as(?usize, null), l.next(0, 0, 1));
    try testing.expectEqual(@as(?usize, null), l.prev(0, 0, 1));
    _ = try l.add(1, 0, "a");
    _ = try l.add(3, 0.5, "b");
    _ = try l.add(7, 0, "c");
    try testing.expectEqual(@as(?usize, 0), l.next(0, 0, 1));
    try testing.expectEqual(@as(?usize, 1), l.next(1, 0, 1));
    try testing.expectEqual(@as(?usize, 2), l.next(1, 0, 2));
    try testing.expectEqual(@as(?usize, 0), l.next(7, 0, 1));
    try testing.expectEqual(@as(?usize, 0), l.next(9, 0, 1));
    try testing.expectEqual(@as(?usize, 1), l.next(3, 0.2, 1));
    try testing.expectEqual(@as(?usize, 2), l.prev(0, 0, 1));
    try testing.expectEqual(@as(?usize, 2), l.prev(1, 0, 1));
    try testing.expectEqual(@as(?usize, 0), l.prev(3, 0.5, 1));
    try testing.expectEqual(@as(?usize, 1), l.prev(3, 0.9, 1));
    try testing.expectEqual(@as(?usize, 0), l.prev(9, 0, 3));
    try testing.expectEqual(@as(?usize, 2), l.prev(9, 0, 4));
}

test "a mark moves and takes its untitled bookmark along" {
    var l = List.init(testing.allocator);
    defer l.deinit();
    try testing.expect(isMark('a') and isMark('Z') and !isMark('1') and !isMark('\''));
    _ = try l.setMark('a', 5, 0.5);
    try testing.expectEqual(@as(?usize, 0), l.findMark('a'));
    // Moving the mark removes the bookmark that only held it.
    _ = try l.setMark('a', 2, 0);
    try testing.expectEqual(@as(usize, 1), l.items.items.len);
    try testing.expectEqual(@as(u32, 2), l.items.items[0].page);
    // A titled bookmark keeps its place and loses the letter.
    _ = try l.add(2, 0, "Intro");
    try testing.expectEqual(@as(usize, 1), try l.setMark('a', 9, 0));
    try testing.expectEqual(@as(usize, 2), l.items.items.len);
    try testing.expectEqual(@as(u8, 0), l.items.items[0].mark);
    try testing.expectEqualStrings("Intro", l.items.items[0].title);
    // Marking a bookmarked place puts the letter on that bookmark.
    try testing.expectEqual(@as(usize, 0), try l.setMark('b', 2, 0.01));
    try testing.expectEqual(@as(usize, 2), l.items.items.len);
    // The removed bookmark was before the target.
    _ = try l.setMark('c', 0, 0);
    _ = try l.add(4, 0, "Middle");
    try testing.expectEqual(@as(usize, 1), try l.setMark('c', 4, 0));
    try testing.expectEqual(@as(usize, 3), l.items.items.len);
    try testing.expectEqual(@as(u8, 'c'), l.items.items[1].mark);
    try testing.expectEqual(@as(?usize, null), l.findMark('z'));
}

test "adopt copies, sorts and drops duplicates" {
    var l = List.init(testing.allocator);
    defer l.deinit();
    _ = try l.add(0, 0, "old");
    try l.adopt(&.{
        .{ .page = 3, .frac = 0.5, .title = "b", .mark = 'x' },
        .{ .page = 1, .title = "a", .mark = 'x' },
        .{ .page = 3, .frac = 0.5, .title = "dup" },
        .{ .page = 2, .mark = 7 },
    });
    try testing.expectEqual(@as(usize, 3), l.items.items.len);
    try testing.expectEqualStrings("a", l.items.items[0].title);
    try testing.expectEqual(@as(u8, 0), l.items.items[0].mark);
    try testing.expectEqual(@as(u8, 0), l.items.items[1].mark);
    try testing.expectEqual(@as(u8, 'x'), l.items.items[2].mark);
}
