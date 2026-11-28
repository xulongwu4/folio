//! Vim-style key handling: counts (12G), the g prefix (gg) and single keys.
const std = @import("std");
const text = @import("text.zig");
const Kind = @import("annotations.zig").Kind;

pub const Special = enum { none, up, down, left, right, page_up, page_down, home, end, escape, tab, delete, f1, f9, f11 };

pub const Key = struct {
    /// Unicode character produced by the key; 0 for non-printing keys.
    char: u21 = 0,
    special: Special = .none,
    ctrl: bool = false,
    shift: bool = false,
};

pub const Action = union(enum) {
    scroll_down: u32,
    scroll_up: u32,
    scroll_left: u32,
    scroll_right: u32,
    half_down: u32,
    half_up: u32,
    screen_down: u32,
    screen_up: u32,
    next_page: u32,
    prev_page: u32,
    first_page,
    last_page,
    goto_page: u32,
    zoom_in: u32,
    zoom_out: u32,
    zoom_reset,
    fit_width,
    fit_page,
    search,
    search_next: u32,
    search_prev: u32,
    command,
    toggle_outline,
    toggle_recolor,
    toggle_fullscreen,
    toggle_chrome,
    open_file,
    reload,
    help,
    quit,
    escape,
    visual,
    add_note,
    draw,
    toggle_annotations,
    delete_annot,
    edit_annot,
    undo: u32,
    redo: u32,
    write,
};

pub const Keymap = struct {
    count: u32 = 0,
    g_prefix: bool = false,

    pub fn reset(self: *Keymap) void {
        self.* = .{};
    }

    pub fn isPending(self: Keymap) bool {
        return self.count > 0 or self.g_prefix;
    }

    /// Text of the pending prefix, e.g. "12g".
    pub fn describe(self: Keymap, buf: []u8) []const u8 {
        var len: usize = 0;
        if (self.count > 0) len = (std.fmt.bufPrint(buf, "{d}", .{self.count}) catch return "").len;
        if (self.g_prefix and len < buf.len) {
            buf[len] = 'g';
            len += 1;
        }
        return buf[0..len];
    }

    /// Feed one key press. Returns an action once a binding is complete.
    pub fn feed(self: *Keymap, key: Key) ?Action {
        const plain = !key.ctrl and key.special == .none;
        const digit = key.char >= '0' and key.char <= '9';
        if (plain and digit and !self.g_prefix and (key.char != '0' or self.count > 0)) {
            self.count = @min(self.count * 10 + (key.char - '0'), 999_999);
            return null;
        }
        const n: u32 = if (self.count == 0) 1 else self.count;
        const counted = self.count > 0;
        if (self.g_prefix) {
            self.reset();
            if (plain and key.char == 'g') return if (counted) .{ .goto_page = n } else .first_page;
            return null;
        }
        if (plain and key.char == 'g') {
            self.g_prefix = true;
            return null;
        }
        self.reset();
        if (key.ctrl) return switch (key.char) {
            'd' => .{ .half_down = n },
            'u' => .{ .half_up = n },
            'f' => .{ .screen_down = n },
            'b' => .{ .screen_up = n },
            '=', '+' => .{ .zoom_in = n },
            '-' => .{ .zoom_out = n },
            '0' => .zoom_reset,
            'o' => .open_file,
            'r' => .{ .redo = n },
            'z' => if (key.shift) .{ .redo = n } else .{ .undo = n },
            'Z' => .{ .redo = n },
            's' => .write,
            'q' => .quit,
            else => null,
        };
        return switch (key.special) {
            .none => plainKey(key, n, counted),
            .down => .{ .scroll_down = n },
            .up => .{ .scroll_up = n },
            .left => .{ .scroll_left = n },
            .right => .{ .scroll_right = n },
            .page_down => .{ .screen_down = n },
            .page_up => .{ .screen_up = n },
            .home => .first_page,
            .end => if (counted) .{ .goto_page = n } else .last_page,
            .escape => .escape,
            .tab, .f9 => .toggle_outline,
            .delete => .delete_annot,
            .f1 => .help,
            .f11 => .toggle_fullscreen,
        };
    }
};

fn plainKey(key: Key, n: u32, counted: bool) ?Action {
    return switch (key.char) {
        'j' => .{ .scroll_down = n },
        'k' => .{ .scroll_up = n },
        'h' => .{ .scroll_left = n },
        'l' => .{ .scroll_right = n },
        ' ' => if (key.shift) .{ .screen_up = n } else .{ .screen_down = n },
        'J', ']' => .{ .next_page = n },
        'K', '[' => .{ .prev_page = n },
        'G' => if (counted) .{ .goto_page = n } else .last_page,
        '+', '=' => .{ .zoom_in = n },
        '-' => .{ .zoom_out = n },
        's' => .fit_width,
        'a' => .fit_page,
        '/' => .search,
        'n' => .{ .search_next = n },
        'N' => .{ .search_prev = n },
        ':' => .command,
        't' => .toggle_outline,
        'i' => .toggle_recolor,
        'F' => .toggle_fullscreen,
        'b' => .toggle_chrome,
        'o' => .open_file,
        'R' => .reload,
        '?' => .help,
        'q' => .quit,
        'v' => .visual,
        'c' => .add_note,
        'D' => .draw,
        'A' => .toggle_annotations,
        'd' => .delete_annot,
        'e' => .edit_annot,
        'u' => .{ .undo = n },
        else => null,
    };
}

/// Keys of visual (text selection) mode.
pub const VisualAction = union(enum) {
    move: text.Motion,
    swap,
    /// Palette index.
    color: u8,
    annotate: Kind,
    /// Highlight the selection and open its note editor.
    annotate_note,
    copy,
    cancel,
};

pub fn visualKey(key: Key) ?VisualAction {
    if (key.ctrl) return if (key.char == 'c' or key.char == '[') .cancel else null;
    return switch (key.special) {
        .left => .{ .move = .left },
        .right => .{ .move = .right },
        .up => .{ .move = .up },
        .down => .{ .move = .down },
        .home => .{ .move = .line_start },
        .end => .{ .move = .line_end },
        .escape => .cancel,
        .none => switch (key.char) {
            'h' => .{ .move = .left },
            'l' => .{ .move = .right },
            'k' => .{ .move = .up },
            'j' => .{ .move = .down },
            'w' => .{ .move = .word_next },
            'b' => .{ .move = .word_prev },
            'e' => .{ .move = .word_end },
            '0', '^' => .{ .move = .line_start },
            '$' => .{ .move = .line_end },
            'o' => .swap,
            '1'...'6' => .{ .color = @intCast(key.char - '1') },
            'a', '\r', '\n' => .{ .annotate = .highlight },
            'u' => .{ .annotate = .underline },
            'x', 's' => .{ .annotate = .strikeout },
            'n' => .annotate_note,
            'y' => .copy,
            'v', 'q' => .cancel,
            else => null,
        },
        else => null,
    };
}

const testing = std.testing;

fn feedAll(km: *Keymap, chars: []const u8) ?Action {
    var last: ?Action = null;
    for (chars) |ch| last = km.feed(.{ .char = ch });
    return last;
}

test "counts prefix motions and page jumps" {
    var km: Keymap = .{};
    try testing.expectEqual(Action{ .scroll_down = 5 }, feedAll(&km, "5j").?);
    try testing.expectEqual(Action{ .goto_page = 12 }, feedAll(&km, "12G").?);
    try testing.expectEqual(Action{ .goto_page = 3 }, feedAll(&km, "3gg").?);
    try testing.expectEqual(Action.first_page, feedAll(&km, "gg").?);
    try testing.expectEqual(Action.last_page, feedAll(&km, "G").?);
    try testing.expect(!km.isPending());
}

test "zero is a count digit only after another digit" {
    var km: Keymap = .{};
    try testing.expectEqual(@as(?Action, null), km.feed(.{ .char = '0' }));
    try testing.expectEqual(Action{ .goto_page = 10 }, feedAll(&km, "10G").?);
}

test "pending prefix is described and cleared by escape" {
    var km: Keymap = .{};
    _ = feedAll(&km, "12g");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("12g", km.describe(&buf));
    try testing.expectEqual(@as(?Action, null), km.feed(.{ .char = 'x' }));
    try testing.expect(!km.isPending());
    _ = feedAll(&km, "4");
    try testing.expectEqual(Action.escape, km.feed(.{ .special = .escape }).?);
    try testing.expect(!km.isPending());
}

test "ctrl and special keys" {
    var km: Keymap = .{};
    try testing.expectEqual(Action{ .half_down = 1 }, km.feed(.{ .char = 'd', .ctrl = true }).?);
    try testing.expectEqual(Action{ .screen_up = 1 }, km.feed(.{ .char = ' ', .shift = true }).?);
    try testing.expectEqual(Action.toggle_outline, km.feed(.{ .special = .tab }).?);
    try testing.expectEqual(Action{ .search_prev = 1 }, km.feed(.{ .char = 'N' }).?);
}

test "annotation keys" {
    var km: Keymap = .{};
    try testing.expectEqual(Action{ .undo = 3 }, feedAll(&km, "3u").?);
    try testing.expectEqual(Action{ .redo = 1 }, km.feed(.{ .char = 'r', .ctrl = true }).?);
    try testing.expectEqual(Action.write, km.feed(.{ .char = 's', .ctrl = true }).?);
    try testing.expectEqual(Action.visual, feedAll(&km, "v").?);
    try testing.expectEqual(Action.delete_annot, km.feed(.{ .special = .delete }).?);
    try testing.expectEqual(VisualAction{ .move = .word_next }, visualKey(.{ .char = 'w' }).?);
    try testing.expectEqual(VisualAction{ .color = 2 }, visualKey(.{ .char = '3' }).?);
    try testing.expectEqual(VisualAction{ .annotate = .underline }, visualKey(.{ .char = 'u' }).?);
    try testing.expectEqual(VisualAction{ .annotate = .highlight }, visualKey(.{ .char = '\r' }).?);
    try testing.expectEqual(VisualAction.cancel, visualKey(.{ .special = .escape }).?);
}
