const std = @import("std");
const text = @import("text.zig");
const Rect = text.Rect;

// Find the figure a link leads to, so a preview can show all of it.
//
// LaTeX puts a figure's link target at its caption, which sits below the
// figure, or with the caption package at the top of the float. Either way
// the caption is the first line at or below the target that starts like
// "Figure 3:". The figure fills the space above the caption, up to the
// nearest line of body text or caption in the same column.

const Line = struct {
    rect: Rect,
    /// Index of the first character that is not a space.
    first: usize,
    kind: Kind,
};

const Kind = enum { text, figure, table };

const pad: f64 = 4;

/// The part of a page that holds the figure whose caption starts at or
/// below (x, y), with the first line of the caption, or null when the
/// target is not a figure. images are the areas of the page's raster
/// images; all coordinates are page points with a top-left origin.
pub fn find(gpa: std.mem.Allocator, t: text.PageText, images: []const Rect, page_w: f64, page_h: f64, x: ?f64, y: f64) !?Rect {
    const lines = try collectLines(gpa, t);
    defer gpa.free(lines);
    const body = bodyWidth(lines, page_w);
    const wide = body * 0.75;

    // The nearest caption below the target, in the column of the target.
    var cap: Line = undefined;
    var c: [2]f64 = undefined;
    var best = std.math.inf(f64);
    for (lines) |l| {
        if (l.kind != .figure) continue;
        const dy = l.rect.y1 - y;
        if (dy < -6 or dy > page_h * 0.8 or dy >= best) continue;
        const lc = column(lines, l, wide, page_w);
        if (x) |px| if (px < lc[0] - 10 or px > lc[1] + 10) continue;
        cap = l;
        c = lc;
        best = dy;
    }
    if (best == std.math.inf(f64)) return null;

    // Body text between the target and the caption means the target is not
    // this figure.
    for (lines) |l| {
        if (l.rect.y1 < y - 2 or l.rect.y2 > cap.rect.y1 or !inCol(c, l.rect)) continue;
        if (l.kind != .text or width(l) >= wide) return null;
    }

    // The rest of the caption: the lines right below it in the column.
    var cap_y2 = cap.rect.y2;
    var more = true;
    while (more) {
        more = false;
        for (lines) |l| {
            const gap = l.rect.y1 - cap_y2;
            if (gap <= -1 or gap > (cap.rect.y2 - cap.rect.y1) * 0.6 or !inCol(c, l.rect) or l.kind != .text) continue;
            cap_y2 = l.rect.y2;
            more = true;
        }
    }

    var bound: f64 = 0;
    for (lines) |l| {
        if (l.rect.y2 > cap.rect.y1 or !inCol(c, l.rect)) continue;
        if (l.kind != .text or width(l) >= wide) bound = @max(bound, l.rect.y2);
    }

    var area: Rect = cap.rect;
    area.x1 = @min(area.x1, c[0]);
    area.x2 = @max(area.x2, c[1]);
    var top = cap.rect.y1;
    // With the caption package the target is the top of the float.
    if (y >= bound and y < cap.rect.y1 - 12) top = y;
    for (lines) |l| {
        if (l.rect.y1 < bound or l.rect.y2 > cap.rect.y1 or !inCol(c, l.rect)) continue;
        top = @min(top, l.rect.y1);
        area = area.unite(l.rect);
    }
    for (images) |r| {
        if (r.y2 <= bound or r.y1 >= cap.rect.y1 or !inCol(c, r)) continue;
        top = @min(top, @max(r.y1, bound));
        area.x1 = @min(area.x1, r.x1);
        area.x2 = @max(area.x2, r.x2);
    }
    // Nothing found above the caption: the figure is drawing alone, so show
    // everything up to the bound.
    if (top >= cap.rect.y1 - 1) top = bound;
    return .{
        .x1 = @max(0, area.x1 - pad),
        .y1 = @max(0, top - pad),
        .x2 = @min(page_w, area.x2 + pad),
        .y2 = @min(page_h, cap_y2 + pad),
    };
}

/// The column a caption sits in: the body lines across from it, or the
/// whole text block when there are none (a figure across two columns).
fn column(lines: []const Line, cap: Line, wide: f64, page_w: f64) [2]f64 {
    const cx = cap.rect.centerX();
    var col: ?[2]f64 = null;
    for (lines) |l| {
        if (l.kind != .text or width(l) < wide or l.rect.x1 > cx or l.rect.x2 < cx) continue;
        col = widen(col, l.rect.x1, l.rect.x2);
    }
    if (col == null) for (lines) |l| {
        if (l.kind == .text and width(l) >= wide) col = widen(col, l.rect.x1, l.rect.x2);
    };
    return col orelse .{ 0, page_w };
}

fn inCol(c: [2]f64, r: Rect) bool {
    return r.x1 < c[1] and r.x2 > c[0];
}

fn width(l: Line) f64 {
    return l.rect.x2 - l.rect.x1;
}

fn widen(r: ?[2]f64, x1: f64, x2: f64) [2]f64 {
    return if (r) |v| .{ @min(v[0], x1), @max(v[1], x2) } else .{ x1, x2 };
}

/// The most common width of the longer lines: the width of the body text.
fn bodyWidth(lines: []const Line, page_w: f64) f64 {
    var best: f64 = page_w * 0.6;
    var best_n: usize = 0;
    for (lines) |a| {
        if (width(a) < page_w * 0.2) continue;
        var n: usize = 0;
        for (lines) |b| {
            if (@abs(width(a) - width(b)) <= 3) n += 1;
        }
        if (n > best_n or (n == best_n and width(a) > best)) {
            best = width(a);
            best_n = n;
        }
    }
    return best;
}

fn isSpace(cp: u21) bool {
    return cp == ' ' or cp == '\t' or cp == '\n' or cp == '\r' or cp == 0xa0;
}

fn collectLines(gpa: std.mem.Allocator, t: text.PageText) ![]Line {
    var out: std.ArrayList(Line) = .empty;
    errdefer out.deinit(gpa);
    var cur: ?Line = null;
    var cur_line: u32 = 0;
    for (t.chars, 0..) |ch, i| {
        if (cur != null and ch.line != cur_line) {
            try out.append(gpa, cur.?);
            cur = null;
        }
        if (isSpace(ch.cp)) continue;
        if (cur) |*l| {
            l.rect = l.rect.unite(ch.rect);
        } else {
            cur = .{ .rect = ch.rect, .first = i, .kind = kindOf(t.chars[i..]) };
            cur_line = ch.line;
        }
    }
    if (cur) |l| try out.append(gpa, l);
    return out.toOwnedSlice(gpa);
}

/// Whether the text starts like a caption: "Figure 3:", "Fig. 2.1.",
/// "FIGURE S4 |", "Table 1."
fn kindOf(chars: []const text.Char) Kind {
    var i: usize = 0;
    const kind: Kind = for ([_]struct { []const u8, Kind }{
        .{ "Figure", .figure }, .{ "FIGURE", .figure }, .{ "Fig.", .figure }, .{ "FIG.", .figure },
        .{ "Table", .table },   .{ "TABLE", .table },
    }) |p| {
        if (startsWith(chars, p[0])) {
            i = p[0].len;
            break p[1];
        }
    } else return .text;
    while (i < chars.len and isSpace(chars[i].cp) and chars[i].cp != '\n') i += 1;
    if (i < chars.len and chars[i].cp >= 'A' and chars[i].cp <= 'Z') i += 1;
    var digits: usize = 0;
    while (i < chars.len) : (i += 1) {
        const cp = chars[i].cp;
        if (cp >= '0' and cp <= '9') {
            digits += 1;
        } else if ((cp == '.' or cp == '-') and digits > 0 and i + 1 < chars.len and chars[i + 1].cp >= '0' and chars[i + 1].cp <= '9') {
            continue;
        } else break;
    }
    if (digits == 0) return .text;
    while (i < chars.len and (chars[i].cp == ' ' or chars[i].cp == 0xa0)) i += 1;
    if (i == chars.len) return .text;
    return switch (chars[i].cp) {
        ':', '.', '|', 0x2013, 0x2014 => kind,
        else => .text,
    };
}

fn startsWith(chars: []const text.Char, s: []const u8) bool {
    if (chars.len < s.len) return false;
    for (s, 0..) |b, i| if (chars[i].cp != b) return false;
    return true;
}

// ----- tests -----

const Page = struct {
    cps: std.ArrayList(u21) = .empty,
    rects: std.ArrayList(Rect) = .empty,

    /// Add a line of text in a fixed 5-point-wide font.
    fn line(p: *Page, s: []const u8, x: f64, y: f64) !void {
        const gpa = std.testing.allocator;
        for (s, 0..) |b, i| {
            const fx = x + @as(f64, @floatFromInt(i)) * 5;
            try p.cps.append(gpa, b);
            try p.rects.append(gpa, .{ .x1 = fx, .y1 = y, .x2 = fx + 5, .y2 = y + 9 });
        }
        try p.cps.append(gpa, '\n');
        try p.rects.append(gpa, .{ .x1 = x, .y1 = y, .x2 = x, .y2 = y + 9 });
    }

    /// Add n lines of body text, 230 points wide, 12 points apart.
    fn body(p: *Page, x: f64, y: f64, n: usize) !void {
        for (0..n) |i| try p.line("x".* ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", x, y + @as(f64, @floatFromInt(i)) * 12);
    }

    fn text_(p: *Page) !text.PageText {
        return text.PageText.init(std.testing.allocator, p.cps.items, p.rects.items);
    }

    fn deinit(p: *Page) void {
        p.cps.deinit(std.testing.allocator);
        p.rects.deinit(std.testing.allocator);
    }
};

test "kindOf" {
    const cases = [_]struct { []const u8, Kind }{
        .{ "Figure 3: A plot", .figure }, .{ "Fig. 2.1. Setup", .figure }, .{ "FIGURE S4 | Data", .figure },
        .{ "Table 1. Results", .table },  .{ "Figure 3 shows", .text },    .{ "Figures 1 and 2", .text },
        .{ "Figure 12", .text },          .{ "Fig.\u{a0}7: x", .figure },
    };
    var p: Page = .{};
    defer p.deinit();
    for (cases) |cs| {
        p.cps.clearRetainingCapacity();
        p.rects.clearRetainingCapacity();
        const view = try std.unicode.Utf8View.init(cs[0]);
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            try p.cps.append(std.testing.allocator, cp);
            try p.rects.append(std.testing.allocator, .{ .x1 = 0, .y1 = 0, .x2 = 1, .y2 = 1 });
        }
        var t = try p.text_();
        defer t.deinit(std.testing.allocator);
        std.testing.expectEqual(cs[1], kindOf(t.chars)) catch |e| {
            std.debug.print("case: {s}\n", .{cs[0]});
            return e;
        };
    }
}

test "figure above its caption in the right column" {
    var p: Page = .{};
    defer p.deinit();
    try p.body(72, 72, 50); // left column
    try p.body(310, 72, 4); // right column, ends at y 117
    try p.line("y", 330, 140); // a label in the figure
    try p.line("Figure 2: A plot with a caption", 330, 300);
    try p.line("that wraps.", 330, 312);
    try p.body(310, 340, 20);
    var t = try p.text_();
    defer t.deinit(std.testing.allocator);
    const img = [_]Rect{.{ .x1 = 330, .y1 = 130, .x2 = 520, .y2 = 290 }};
    // Plain hyperref: the target is just above the caption.
    const r = (try find(std.testing.allocator, t, &img, 612, 792, 361, 295)).?;
    try std.testing.expectApproxEqAbs(@as(f64, 126), r.y1, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 325), r.y2, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 306), r.x1, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 544), r.x2, 0.01);
    // The caption package: the target is the top of the float.
    const r2 = (try find(std.testing.allocator, t, &img, 612, 792, 311, 128)).?;
    try std.testing.expectApproxEqAbs(@as(f64, 124), r2.y1, 0.01);
    try std.testing.expectEqual(r.y2, r2.y2);
    // A target in the left column does not pick this caption.
    try std.testing.expectEqual(@as(?Rect, null), try find(std.testing.allocator, t, &img, 612, 792, 100, 295));
}

test "drawing without text or images at the top of the page" {
    var p: Page = .{};
    defer p.deinit();
    try p.body(72, 72, 50);
    try p.line("Figure 1. Drawn.", 340, 200);
    try p.body(310, 230, 20);
    var t = try p.text_();
    defer t.deinit(std.testing.allocator);
    const r = (try find(std.testing.allocator, t, &.{}, 612, 792, 340, 195)).?;
    try std.testing.expectEqual(@as(f64, 0), r.y1);
    try std.testing.expectApproxEqAbs(@as(f64, 213), r.y2, 0.01);
}

test "figure across both columns" {
    var p: Page = .{};
    defer p.deinit();
    // The caption is wider than a column; the target is the top of the
    // float at the left margin.
    try p.line("Figure 3: A wide figure spanning both columns.", 191, 250);
    try p.body(72, 283, 30);
    try p.body(310, 283, 30);
    var t = try p.text_();
    defer t.deinit(std.testing.allocator);
    const img = [_]Rect{.{ .x1 = 118, .y1 = 125, .x2 = 493, .y2 = 240 }};
    const r = (try find(std.testing.allocator, t, &img, 612, 792, 72, 119)).?;
    try std.testing.expectApproxEqAbs(@as(f64, 115), r.y1, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 263), r.y2, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 68), r.x1, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 544), r.x2, 0.01);
}

test "not a figure" {
    var p: Page = .{};
    defer p.deinit();
    try p.line("3 Target", 72, 72);
    try p.body(72, 90, 10);
    try p.line("Figure 4: Far below the target.", 72, 300);
    try p.body(72, 320, 10);
    var t = try p.text_();
    defer t.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?Rect, null), try find(std.testing.allocator, t, &.{}, 612, 792, 72, 70));
}
