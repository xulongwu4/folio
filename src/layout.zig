//! Page layout for a vertically stacked, horizontally centered document.
//! Pure math, so it is unit tested without GTK.
const std = @import("std");

/// Space around the document and between pages, in logical pixels.
pub const margin: f64 = 28;
pub const gap: f64 = 18;

pub const Size = struct { w: f64, h: f64 };

pub const Fit = enum { none, width, page };

/// Reading position that survives zoom changes and restarts.
pub const ViewState = struct {
    page: u32 = 0,
    /// Offset of the viewport top inside the page, as a fraction of its height.
    frac: f64 = 0,
    /// Logical pixels per PDF point.
    scale: f64 = 1,
    fit: Fit = .width,
};

pub const Layout = struct {
    sizes: []Size,
    /// cum[i] is the summed height, in points, of the pages before page i.
    cum: []f64,
    max_w: f64,

    pub fn init(gpa: std.mem.Allocator, sizes: []const Size) !Layout {
        const own = try gpa.dupe(Size, sizes);
        errdefer gpa.free(own);
        const cum = try gpa.alloc(f64, sizes.len + 1);
        var acc: f64 = 0;
        var max_w: f64 = 1;
        for (sizes, 0..) |s, i| {
            cum[i] = acc;
            acc += s.h;
            max_w = @max(max_w, s.w);
        }
        cum[sizes.len] = acc;
        return .{ .sizes = own, .cum = cum, .max_w = max_w };
    }

    pub fn deinit(self: *Layout, gpa: std.mem.Allocator) void {
        gpa.free(self.sizes);
        gpa.free(self.cum);
    }

    pub fn count(self: Layout) usize {
        return self.sizes.len;
    }

    /// Content offset of the top edge of page i.
    pub fn top(self: Layout, i: usize, scale: f64) f64 {
        return margin + self.cum[i] * scale + @as(f64, @floatFromInt(i)) * gap;
    }

    pub fn width(self: Layout, i: usize, scale: f64) f64 {
        return self.sizes[i].w * scale;
    }

    pub fn height(self: Layout, i: usize, scale: f64) f64 {
        return self.sizes[i].h * scale;
    }

    pub fn contentHeight(self: Layout, scale: f64) f64 {
        const n = self.sizes.len;
        if (n == 0) return 0;
        return 2 * margin + self.cum[n] * scale + @as(f64, @floatFromInt(n - 1)) * gap;
    }

    pub fn contentWidth(self: Layout, scale: f64) f64 {
        return 2 * margin + self.max_w * scale;
    }

    /// Page whose slot (the page plus the gap below it) contains content offset y.
    pub fn pageAt(self: Layout, y: f64, scale: f64) usize {
        var lo: usize = 0;
        var hi: usize = self.sizes.len;
        if (hi == 0) return 0;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (self.top(mid, scale) <= y) lo = mid else hi = mid;
        }
        return lo;
    }

    pub fn fitWidthScale(self: Layout, view_w: f64) f64 {
        return (view_w - 2 * margin) / self.max_w;
    }

    pub fn fitPageScale(self: Layout, i: usize, view_w: f64, view_h: f64) f64 {
        const s = self.sizes[i];
        return @min((view_w - 2 * margin) / s.w, (view_h - 2 * margin) / s.h);
    }
};

const testing = std.testing;

fn sample() !Layout {
    return Layout.init(testing.allocator, &.{
        .{ .w = 100, .h = 200 },
        .{ .w = 50, .h = 100 },
        .{ .w = 100, .h = 200 },
    });
}

test "pages stack with margins and gaps" {
    var lay = try sample();
    defer lay.deinit(testing.allocator);
    try testing.expectEqual(margin, lay.top(0, 1));
    try testing.expectEqual(margin + 200 + gap, lay.top(1, 1));
    try testing.expectEqual(margin + 150 + 2 * gap, lay.top(2, 0.5));
    try testing.expectEqual(2 * margin + 500 + 2 * gap, lay.contentHeight(1));
    try testing.expectEqual(2 * margin + 200, lay.contentWidth(2));
}

test "pageAt finds the slot that contains y" {
    var lay = try sample();
    defer lay.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), lay.pageAt(0, 1));
    try testing.expectEqual(@as(usize, 0), lay.pageAt(margin + 200 + gap - 1, 1));
    try testing.expectEqual(@as(usize, 1), lay.pageAt(margin + 200 + gap, 1));
    try testing.expectEqual(@as(usize, 2), lay.pageAt(1e9, 1));
}

test "fit scales" {
    var lay = try sample();
    defer lay.deinit(testing.allocator);
    try testing.expectEqual(@as(f64, 2), lay.fitWidthScale(200 + 2 * margin));
    // Height is the tighter constraint for page 0 here.
    try testing.expectEqual(@as(f64, 0.5), lay.fitPageScale(0, 1000, 100 + 2 * margin));
}
