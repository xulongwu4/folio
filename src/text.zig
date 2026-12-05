const std = @import("std");

pub const Rect = struct {
    x1: f64,
    y1: f64,
    x2: f64,
    y2: f64,

    pub fn contains(r: Rect, x: f64, y: f64, slop: f64) bool {
        return x >= r.x1 - slop and x <= r.x2 + slop and y >= r.y1 - slop and y <= r.y2 + slop;
    }

    pub fn unite(a: Rect, b: Rect) Rect {
        return .{ .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1), .x2 = @max(a.x2, b.x2), .y2 = @max(a.y2, b.y2) };
    }

    pub fn intersects(a: Rect, b: Rect) bool {
        return a.x1 <= b.x2 and b.x1 <= a.x2 and a.y1 <= b.y2 and b.y1 <= a.y2;
    }

    pub fn centerX(r: Rect) f64 {
        return (r.x1 + r.x2) / 2;
    }

    pub fn centerY(r: Rect) f64 {
        return (r.y1 + r.y2) / 2;
    }
};

pub const Char = struct {
    rect: Rect,
    cp: u21,
    line: u32,
};

pub const Motion = enum { left, right, up, down, word_next, word_prev, word_end, line_start, line_end };

fn isSpace(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', '\r', 0x0b, 0x0c, 0xa0 => true,
        else => false,
    };
}

/// The text layer of one page: one entry per code point, in reading order,
/// with page-point rectangles (top-left origin).
pub const PageText = struct {
    chars: []Char,

    pub fn init(gpa: std.mem.Allocator, cps: []const u21, rects: []const Rect) !PageText {
        const n = @min(cps.len, rects.len);
        const chars = try gpa.alloc(Char, n);
        var line: u32 = 0;
        for (chars, 0..) |*ch, i| {
            ch.* = .{ .rect = rects[i], .cp = cps[i], .line = line };
            if (cps[i] == '\n') line += 1;
        }
        trimLineOverlaps(chars);
        return .{ .chars = chars };
    }

    pub fn deinit(self: *PageText, gpa: std.mem.Allocator) void {
        gpa.free(self.chars);
        self.* = undefined;
    }

    pub fn isWord(self: PageText, i: usize) bool {
        return !isSpace(self.chars[i].cp);
    }

    fn isNewline(self: PageText, i: usize) bool {
        return self.chars[i].cp == '\n';
    }

    /// The character under (x, y), ignoring line breaks.
    pub fn hit(self: PageText, x: f64, y: f64, slop: f64) ?usize {
        for (self.chars, 0..) |ch, i| {
            if (ch.cp == '\n') continue;
            if (ch.rect.contains(x, y, slop)) return i;
        }
        return null;
    }

    /// The character closest to (x, y); vertical distance weighs more.
    pub fn nearest(self: PageText, x: f64, y: f64) ?usize {
        var best: ?usize = null;
        var best_d: f64 = std.math.inf(f64);
        for (self.chars, 0..) |ch, i| {
            if (ch.cp == '\n') continue;
            const dx = @max(0, @max(ch.rect.x1 - x, x - ch.rect.x2));
            const dy = @max(0, @max(ch.rect.y1 - y, y - ch.rect.y2));
            const d = dy * 4 + dx;
            if (d < best_d) {
                best_d = d;
                best = i;
            }
        }
        return best;
    }

    pub fn wordAt(self: PageText, i: usize) [2]usize {
        if (!self.isWord(i)) return .{ i, i };
        var lo = i;
        var hi = i;
        while (lo > 0 and self.isWord(lo - 1)) lo -= 1;
        while (hi + 1 < self.chars.len and self.isWord(hi + 1)) hi += 1;
        return .{ lo, hi };
    }

    pub fn lineAt(self: PageText, i: usize) [2]usize {
        const line = self.chars[i].line;
        var lo = i;
        var hi = i;
        while (lo > 0 and self.chars[lo - 1].line == line and !self.isNewline(lo - 1)) lo -= 1;
        while (hi + 1 < self.chars.len and self.chars[hi + 1].line == line and !self.isNewline(hi + 1)) hi += 1;
        return .{ lo, hi };
    }

    fn lineBounds(self: PageText, line: u32) ?[2]usize {
        var lo: ?usize = null;
        var hi: usize = 0;
        for (self.chars, 0..) |ch, i| {
            if (ch.line != line or ch.cp == '\n') continue;
            if (lo == null) lo = i;
            hi = i;
        }
        return if (lo) |l| .{ l, hi } else null;
    }

    pub fn move(self: PageText, i: usize, m: Motion) usize {
        const n = self.chars.len;
        if (n == 0) return 0;
        var j = @min(i, n - 1);
        switch (m) {
            .left => {
                while (j > 0) {
                    j -= 1;
                    if (!self.isNewline(j)) break;
                }
            },
            .right => {
                while (j + 1 < n) {
                    j += 1;
                    if (!self.isNewline(j)) break;
                }
            },
            .word_next => {
                while (j + 1 < n and self.isWord(j)) j += 1;
                while (j + 1 < n and !self.isWord(j)) j += 1;
            },
            .word_prev => {
                if (j > 0) j -= 1;
                while (j > 0 and !self.isWord(j)) j -= 1;
                while (j > 0 and self.isWord(j - 1)) j -= 1;
            },
            .word_end => {
                if (j + 1 < n) j += 1;
                while (j + 1 < n and !self.isWord(j)) j += 1;
                while (j + 1 < n and self.isWord(j + 1)) j += 1;
            },
            .line_start => j = self.lineAt(j)[0],
            .line_end => j = self.lineAt(j)[1],
            .up, .down => {
                const line = self.chars[j].line;
                const x = self.chars[j].rect.centerX();
                var target: u32 = line;
                while (true) {
                    if (m == .up) {
                        if (target == 0) return j;
                        target -= 1;
                    } else {
                        target += 1;
                        if (target > self.chars[n - 1].line) return j;
                    }
                    if (self.lineBounds(target)) |b| {
                        var best = b[0];
                        var best_d = std.math.inf(f64);
                        for (b[0]..b[1] + 1) |k| {
                            const d = @abs(self.chars[k].rect.centerX() - x);
                            if (d < best_d) {
                                best_d = d;
                                best = k;
                            }
                        }
                        return best;
                    }
                }
            },
        }
        return j;
    }

    /// One rectangle per line covering chars lo..hi (inclusive, any order).
    pub fn quads(self: PageText, gpa: std.mem.Allocator, a: usize, b: usize, out: *std.ArrayList(Rect)) !void {
        const lo = @min(a, b);
        const hi = @min(@max(a, b), self.chars.len -| 1);
        var cur: ?Rect = null;
        var cur_line: u32 = 0;
        var i = lo;
        while (i <= hi and i < self.chars.len) : (i += 1) {
            const ch = self.chars[i];
            if (ch.cp == '\n' or ch.rect.x2 <= ch.rect.x1) continue;
            if (cur != null and ch.line == cur_line) {
                cur = cur.?.unite(ch.rect);
            } else {
                if (cur) |r| try out.append(gpa, r);
                cur = ch.rect;
                cur_line = ch.line;
            }
        }
        if (cur) |r| try out.append(gpa, r);
    }

    /// Every hit of needle, as one rectangle per line it spans. Code points
    /// are compared after fold; any space matches any space.
    pub fn find(self: PageText, gpa: std.mem.Allocator, needle: []const u21, fold: *const fn (u21) u21, out: *std.ArrayList(Rect)) !void {
        if (needle.len == 0) return;
        var i: usize = 0;
        next: while (i + needle.len <= self.chars.len) : (i += 1) {
            for (needle, self.chars[i..][0..needle.len]) |n, ch| {
                if (isSpace(n) and isSpace(ch.cp)) continue;
                if (fold(n) != fold(ch.cp)) continue :next;
            }
            try self.quads(gpa, i, i + needle.len - 1, out);
            i += needle.len - 1;
        }
    }

    /// Plain text of chars lo..hi with whitespace collapsed, at most 200 bytes.
    pub fn snippet(self: PageText, gpa: std.mem.Allocator, a: usize, b: usize) ![]u8 {
        if (self.chars.len == 0) return gpa.dupe(u8, "");
        const lo = @min(a, b);
        const hi = @min(@max(a, b), self.chars.len - 1);
        var cps: std.ArrayList(u21) = .empty;
        defer cps.deinit(gpa);
        for (self.chars[lo .. hi + 1]) |ch| try cps.append(gpa, ch.cp);
        return collapse(gpa, cps.items);
    }

    /// Plain text of the chars whose centers fall inside any of the rects.
    pub fn snippetIn(self: PageText, gpa: std.mem.Allocator, rects: []const Rect) ![]u8 {
        var cps: std.ArrayList(u21) = .empty;
        defer cps.deinit(gpa);
        for (self.chars) |ch| {
            const cx = ch.rect.centerX();
            const cy = ch.rect.centerY();
            for (rects) |r| {
                if (r.contains(cx, cy, 0)) {
                    try cps.append(gpa, ch.cp);
                    break;
                }
            } else if (ch.cp == '\n' and cps.items.len > 0) try cps.append(gpa, '\n');
        }
        return collapse(gpa, cps.items);
    }

    /// Starts of words inside region, thinned so that labels drawn at
    /// them do not overlap: a start is skipped when it is closer than
    /// min_dx to the previous start on its line, and a line is skipped
    /// when it is closer than min_dy to the previous labelled line.
    pub fn wordStarts(self: PageText, gpa: std.mem.Allocator, region: Rect, min_dx: f64, min_dy: f64, out: *std.ArrayList(u32)) !void {
        var line: ?u32 = null;
        var line_ok = false;
        var last_y = -std.math.inf(f64);
        var last_x = -std.math.inf(f64);
        for (self.chars, 0..) |ch, i| {
            if (!self.isWord(i)) continue;
            if (i > 0 and self.isWord(i - 1)) continue;
            if (!region.contains(ch.rect.centerX(), ch.rect.centerY(), 0)) continue;
            if (line == null or line.? != ch.line) {
                line = ch.line;
                line_ok = @abs(ch.rect.y1 - last_y) >= min_dy;
                if (line_ok) last_y = ch.rect.y1;
                last_x = -std.math.inf(f64);
            }
            if (!line_ok or ch.rect.x1 - last_x < min_dx) continue;
            last_x = ch.rect.x1;
            try out.append(gpa, @intCast(i));
        }
    }
};

/// Glyph boxes span the font's full ascent and descent, so the boxes of
/// consecutive lines often overlap. Split each such overlap at its middle
/// so that the highlights of consecutive lines meet without overlapping.
fn trimLineOverlaps(chars: []Char) void {
    var prev: ?Rect = null;
    var prev_lo: usize = 0;
    var prev_hi: usize = 0;
    var lo: usize = 0;
    while (lo < chars.len) {
        var hi = lo;
        var box: ?Rect = null;
        while (hi < chars.len and chars[hi].line == chars[lo].line) : (hi += 1) {
            const r = chars[hi].rect;
            if (chars[hi].cp == '\n' or r.x2 <= r.x1) continue;
            box = if (box) |b| b.unite(r) else r;
        }
        if (box) |*b| {
            // Trim only when this line lies below the previous one, shares
            // columns with it, and neither center is inside the other box.
            if (prev) |p| if (b.x1 < p.x2 and p.x1 < b.x2 and b.y1 < p.y2 and p.centerY() <= b.y1 and b.centerY() >= p.y2) {
                const mid = (p.y2 + b.y1) / 2;
                for (chars[prev_lo..prev_hi]) |*ch| ch.rect.y2 = @max(ch.rect.y1, @min(ch.rect.y2, mid));
                for (chars[lo..hi]) |*ch| ch.rect.y1 = @min(ch.rect.y2, @max(ch.rect.y1, mid));
                b.y1 = mid;
            };
            prev = b.*;
            prev_lo = lo;
            prev_hi = hi;
        }
        lo = hi;
    }
}

const max_snippet = 200;

fn collapse(gpa: std.mem.Allocator, cps: []const u21) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var space = false;
    var newline = false;
    for (cps) |cp| {
        if (isSpace(cp)) {
            space = out.items.len > 0;
            newline = newline or cp == '\n';
            continue;
        }
        // Join words hyphenated across a line break: "sig-\nnificant".
        if (newline and std.ascii.isLower(std.math.cast(u8, cp) orelse 0) and
            out.items.len > 1 and out.items[out.items.len - 1] == '-' and std.ascii.isAlphabetic(out.items[out.items.len - 2]))
        {
            out.items.len -= 1;
            space = false;
        }
        newline = false;
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch continue;
        if (out.items.len + len + @intFromBool(space) > max_snippet) break;
        if (space) try out.append(gpa, ' ');
        space = false;
        try out.appendSlice(gpa, buf[0..len]);
    }
    return out.toOwnedSlice(gpa);
}

pub var hint_alphabet: []const u8 = "sadfjklewcmpgh";

pub fn hintWidth(n: usize) usize {
    var w: usize = 1;
    var cap: usize = hint_alphabet.len;
    while (cap < n) : (w += 1) cap *= hint_alphabet.len;
    return w;
}

pub fn hintLabel(i: usize, width: usize, buf: []u8) []const u8 {
    var v = i;
    var k = width;
    while (k > 0) {
        k -= 1;
        buf[k] = hint_alphabet[v % hint_alphabet.len];
        v /= hint_alphabet.len;
    }
    return buf[0..width];
}

fn testPage(gpa: std.mem.Allocator, s: []const u8) !PageText {
    var cps: std.ArrayList(u21) = .empty;
    defer cps.deinit(gpa);
    var rects: std.ArrayList(Rect) = .empty;
    defer rects.deinit(gpa);
    var x: f64 = 0;
    var y: f64 = 0;
    for (s) |ch| {
        try cps.append(gpa, ch);
        if (ch == '\n') {
            try rects.append(gpa, .{ .x1 = x, .y1 = y, .x2 = x, .y2 = y + 10 });
            x = 0;
            y += 12;
        } else {
            try rects.append(gpa, .{ .x1 = x, .y1 = y, .x2 = x + 6, .y2 = y + 10 });
            x += 6;
        }
    }
    return PageText.init(gpa, cps.items, rects.items);
}

test "motions" {
    const gpa = std.testing.allocator;
    var t = try testPage(gpa, "hello big world\nsecond line here");
    defer t.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 6), t.move(0, .word_next));
    try std.testing.expectEqual(@as(usize, 4), t.move(0, .word_end));
    try std.testing.expectEqual(@as(usize, 6), t.move(9, .word_prev));
    try std.testing.expectEqual(@as(usize, 16), t.move(15, .word_next));
    try std.testing.expectEqual(@as(usize, 14), t.move(16, .left));
    try std.testing.expectEqual(@as(usize, 16), t.move(14, .right));
    try std.testing.expectEqual(@as(usize, 14), t.move(3, .line_end));
    try std.testing.expectEqual(@as(usize, 16), t.move(20, .line_start));
    try std.testing.expectEqual(@as(usize, 16 + 7), t.move(7, .down));
    try std.testing.expectEqual(@as(usize, 7), t.move(16 + 7, .up));
    try std.testing.expectEqual(@as(usize, 2), t.move(2, .up));
}

test "words, quads and snippets" {
    const gpa = std.testing.allocator;
    var t = try testPage(gpa, "hello big world\nsecond line here");
    defer t.deinit(gpa);
    try std.testing.expectEqual([2]usize{ 6, 8 }, t.wordAt(7));
    try std.testing.expectEqual([2]usize{ 16, 31 }, t.lineAt(20));
    try std.testing.expectEqual(@as(?usize, 7), t.hit(45, 5, 0));
    try std.testing.expectEqual(@as(?usize, 14), t.nearest(200, 5));

    var q: std.ArrayList(Rect) = .empty;
    defer q.deinit(gpa);
    try t.quads(gpa, 22, 6, &q);
    try std.testing.expectEqual(@as(usize, 2), q.items.len);
    try std.testing.expectEqual(Rect{ .x1 = 36, .y1 = 0, .x2 = 90, .y2 = 10 }, q.items[0]);
    try std.testing.expectEqual(Rect{ .x1 = 0, .y1 = 12, .x2 = 42, .y2 = 22 }, q.items[1]);

    const s = try t.snippet(gpa, 6, 22);
    defer gpa.free(s);
    try std.testing.expectEqualStrings("big world second", s);

    const s2 = try t.snippetIn(gpa, q.items);
    defer gpa.free(s2);
    try std.testing.expectEqualStrings("big world second", s2);

    var h = try testPage(gpa, "a sig-\nnificant co-\nAuthor");
    defer h.deinit(gpa);
    const s3 = try h.snippet(gpa, 0, h.chars.len);
    defer gpa.free(s3);
    try std.testing.expectEqualStrings("a significant co- Author", s3);

    var starts: std.ArrayList(u32) = .empty;
    defer starts.deinit(gpa);
    try t.wordStarts(gpa, .{ .x1 = 0, .y1 = 0, .x2 = 1000, .y2 = 11 }, 0, 0, &starts);
    try std.testing.expectEqualSlices(u32, &.{ 0, 6, 10 }, starts.items);
    starts.clearRetainingCapacity();
    try t.wordStarts(gpa, .{ .x1 = 0, .y1 = 0, .x2 = 1000, .y2 = 11 }, 1000, 0, &starts);
    try std.testing.expectEqualSlices(u32, &.{0}, starts.items);
}

fn asciiLower(cp: u21) u21 {
    return if (cp < 128) std.ascii.toLower(@intCast(cp)) else cp;
}

test "find" {
    const gpa = std.testing.allocator;
    var t = try testPage(gpa, "Big world big\nWorld");
    defer t.deinit(gpa);
    var q: std.ArrayList(Rect) = .empty;
    defer q.deinit(gpa);
    const needle = [_]u21{ 'b', 'i', 'g', ' ', 'w', 'o', 'r', 'l', 'd' };
    try t.find(gpa, &needle, &asciiLower, &q);
    // "Big world" on line one, and "big\nWorld" split over two lines.
    try std.testing.expectEqual(@as(usize, 3), q.items.len);
    try std.testing.expectEqual(Rect{ .x1 = 0, .y1 = 0, .x2 = 54, .y2 = 10 }, q.items[0]);
    try std.testing.expectEqual(Rect{ .x1 = 60, .y1 = 0, .x2 = 78, .y2 = 10 }, q.items[1]);
    try std.testing.expectEqual(Rect{ .x1 = 0, .y1 = 12, .x2 = 30, .y2 = 22 }, q.items[2]);
    q.clearRetainingCapacity();
    const exact = [_]u21{ 'b', 'i', 'g' };
    try t.find(gpa, &exact, &struct {
        fn f(cp: u21) u21 {
            return cp;
        }
    }.f, &q);
    try std.testing.expectEqual(@as(usize, 1), q.items.len);
}

test "boxes of consecutive lines do not overlap" {
    const gpa = std.testing.allocator;
    // Glyph boxes 14 high on a 12-point line pitch overlap by 2.
    const cps = [_]u21{ 'a', 'b', '\n', 'c', 'd' };
    const rects = [_]Rect{
        .{ .x1 = 0, .y1 = 0, .x2 = 6, .y2 = 14 },
        .{ .x1 = 6, .y1 = 0, .x2 = 12, .y2 = 14 },
        .{ .x1 = 12, .y1 = 0, .x2 = 12, .y2 = 14 },
        .{ .x1 = 0, .y1 = 12, .x2 = 6, .y2 = 26 },
        .{ .x1 = 6, .y1 = 12, .x2 = 12, .y2 = 26 },
    };
    var t = try PageText.init(gpa, &cps, &rects);
    defer t.deinit(gpa);
    var q: std.ArrayList(Rect) = .empty;
    defer q.deinit(gpa);
    try t.quads(gpa, 0, 4, &q);
    try std.testing.expectEqual(@as(usize, 2), q.items.len);
    try std.testing.expectEqual(Rect{ .x1 = 0, .y1 = 0, .x2 = 12, .y2 = 13 }, q.items[0]);
    try std.testing.expectEqual(Rect{ .x1 = 0, .y1 = 13, .x2 = 12, .y2 = 26 }, q.items[1]);
}

test "hint labels" {
    try std.testing.expectEqual(@as(usize, 1), hintWidth(14));
    try std.testing.expectEqual(@as(usize, 2), hintWidth(15));
    try std.testing.expectEqual(@as(usize, 3), hintWidth(197));
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("ss", hintLabel(0, 2, &buf));
    try std.testing.expectEqualStrings("as", hintLabel(14, 2, &buf));
    try std.testing.expectEqualStrings("sh", hintLabel(13, 2, &buf));
}
