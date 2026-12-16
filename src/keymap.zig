//! Vim-style key handling. Bindings map key sequences, written in Vim
//! notation ("j", "gg", "<C-w>v", "<S-Space>"), to actions. A count typed
//! before a binding (12G) is passed to its action. The config file can
//! replace the default bindings below.
const std = @import("std");
const text = @import("text.zig");
const Kind = @import("annotations.zig").Kind;
const bookmarks = @import("bookmarks.zig");

pub const Special = enum { none, up, down, left, right, page_up, page_down, home, end, escape, tab, delete, f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12 };

pub const Key = struct {
    /// Unicode character produced by the key; 0 for non-printing keys.
    char: u21 = 0,
    special: Special = .none,
    ctrl: bool = false,
    /// In a binding: Shift must be held. Shift is part of most characters
    /// already ("J"), so it only matters for space and the special keys.
    shift: bool = false,
};

/// Pane commands of the Ctrl-w prefix.
pub const PaneOp = enum {
    /// Split side by side.
    vsplit,
    /// Split one above the other.
    split,
    left,
    down,
    up,
    right,
    next,
    prev,
    close,
    only,
    equalize,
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
    follow_link,
    preview_link,
    visual,
    add_note,
    add_text,
    draw,
    toggle_annotations,
    toggle_pages,
    toggle_overview,
    delete_annot,
    edit_annot,
    undo: u32,
    redo: u32,
    write,
    /// Close the focused pane; closes the window with its last pane.
    close_pane,
    pane: PaneOp,
    tab_new,
    tab_next: u32,
    tab_prev: u32,
    /// Tab number, from 1.
    tab_goto: u32,
    add_bookmark,
    toggle_bookmarks,
    next_bookmark: u32,
    prev_bookmark: u32,
    /// Letter of the mark.
    set_mark: u8,
    goto_mark: u8,
};

/// Actions that keys can be bound to; the config file names them with
/// dashes ("scroll-down").
pub const Id = enum {
    scroll_down,
    scroll_up,
    scroll_left,
    scroll_right,
    half_down,
    half_up,
    screen_down,
    screen_up,
    next_page,
    prev_page,
    first_page,
    last_page,
    zoom_in,
    zoom_out,
    zoom_reset,
    fit_width,
    fit_page,
    search,
    search_next,
    search_prev,
    command,
    outline,
    annotations,
    pages,
    overview,
    night,
    fullscreen,
    chrome,
    open,
    reload,
    help,
    close_pane,
    quit,
    escape,
    follow_link,
    preview_link,
    visual,
    add_note,
    add_text,
    draw,
    delete,
    edit,
    undo,
    redo,
    write,
    tab_new,
    tab_next,
    tab_prev,
    tab_1,
    tab_2,
    tab_3,
    tab_4,
    tab_5,
    tab_6,
    tab_7,
    tab_8,
    tab_9,
    pane_vsplit,
    pane_split,
    pane_left,
    pane_down,
    pane_up,
    pane_right,
    pane_next,
    pane_prev,
    pane_only,
    pane_equalize,
    bookmark,
    bookmarks,
    bookmark_next,
    bookmark_prev,
    mark,
    goto_mark,
};

/// Default keys of each action, separated by spaces.
pub fn defaultKeys(id: Id) []const u8 {
    return switch (id) {
        .scroll_down => "j <Down>",
        .scroll_up => "k <Up>",
        .scroll_left => "h <Left>",
        .scroll_right => "l <Right>",
        .half_down => "<C-d>",
        .half_up => "<C-u>",
        .screen_down => "<Space> <PageDown> <C-f>",
        .screen_up => "<S-Space> <PageUp> <C-b>",
        .next_page => "J ]",
        .prev_page => "K [",
        .first_page => "gg <Home>",
        .last_page => "G <End>",
        .zoom_in => "+ = <C-=> <C-+>",
        .zoom_out => "- <C-->",
        .zoom_reset => "<C-0>",
        .fit_width => "s",
        .fit_page => "a",
        .search => "/",
        .search_next => "n",
        .search_prev => "N",
        .command => ":",
        .outline => "t <Tab> <F9>",
        .annotations => "A",
        .pages => "P",
        .overview => "O",
        .night => "i",
        .fullscreen => "F <F11>",
        .chrome => "b",
        .open => "o <C-o>",
        .reload => "R",
        .help => "? <F1>",
        .close_pane => "q <C-w>q <C-w>c",
        .quit => "<C-q>",
        .escape => "<Esc>",
        .follow_link => "f",
        .preview_link => "p",
        .visual => "v",
        .add_note => "c",
        .add_text => "T",
        .draw => "D",
        .delete => "d <Del>",
        .edit => "e",
        .undo => "u <C-z>",
        .redo => "<C-r> <C-S-z>",
        .write => "<C-s>",
        .tab_new => "<C-t>",
        .tab_next => "gt <C-PageDown>",
        .tab_prev => "gT <C-PageUp>",
        .tab_1 => "<C-1>",
        .tab_2 => "<C-2>",
        .tab_3 => "<C-3>",
        .tab_4 => "<C-4>",
        .tab_5 => "<C-5>",
        .tab_6 => "<C-6>",
        .tab_7 => "<C-7>",
        .tab_8 => "<C-8>",
        .tab_9 => "<C-9>",
        .pane_vsplit => "<C-w>v",
        .pane_split => "<C-w>s <C-w>S",
        .pane_left => "<C-w>h <C-w><Left>",
        .pane_down => "<C-w>j <C-w><Down>",
        .pane_up => "<C-w>k <C-w><Up>",
        .pane_right => "<C-w>l <C-w><Right>",
        .pane_next => "<C-w>w",
        .pane_prev => "<C-w>W <C-w>p",
        .pane_only => "<C-w>o",
        .pane_equalize => "<C-w>=",
        .bookmark => "M",
        .bookmarks => "B",
        .bookmark_next => "gb",
        .bookmark_prev => "gB",
        .mark => "m",
        .goto_mark => "' `",
    };
}

/// The action of a binding, given the count typed before it.
pub fn toAction(id: Id, n: u32, counted: bool) Action {
    return switch (id) {
        .scroll_down => .{ .scroll_down = n },
        .scroll_up => .{ .scroll_up = n },
        .scroll_left => .{ .scroll_left = n },
        .scroll_right => .{ .scroll_right = n },
        .half_down => .{ .half_down = n },
        .half_up => .{ .half_up = n },
        .screen_down => .{ .screen_down = n },
        .screen_up => .{ .screen_up = n },
        .next_page => .{ .next_page = n },
        .prev_page => .{ .prev_page = n },
        .first_page => if (counted) .{ .goto_page = n } else .first_page,
        .last_page => if (counted) .{ .goto_page = n } else .last_page,
        .zoom_in => .{ .zoom_in = n },
        .zoom_out => .{ .zoom_out = n },
        .zoom_reset => .zoom_reset,
        .fit_width => .fit_width,
        .fit_page => .fit_page,
        .search => .search,
        .search_next => .{ .search_next = n },
        .search_prev => .{ .search_prev = n },
        .command => .command,
        .outline => .toggle_outline,
        .annotations => .toggle_annotations,
        .pages => .toggle_pages,
        .overview => .toggle_overview,
        .night => .toggle_recolor,
        .fullscreen => .toggle_fullscreen,
        .chrome => .toggle_chrome,
        .open => .open_file,
        .reload => .reload,
        .help => .help,
        .close_pane => .close_pane,
        .quit => .quit,
        .escape => .escape,
        .follow_link => .follow_link,
        .preview_link => .preview_link,
        .visual => .visual,
        .add_note => .add_note,
        .add_text => .add_text,
        .draw => .draw,
        .delete => .delete_annot,
        .edit => .edit_annot,
        .undo => .{ .undo = n },
        .redo => .{ .redo = n },
        .write => .write,
        .tab_new => .tab_new,
        // As in Vim, a count goes to that tab.
        .tab_next => if (counted) .{ .tab_goto = n } else .{ .tab_next = 1 },
        .tab_prev => .{ .tab_prev = n },
        .tab_1, .tab_2, .tab_3, .tab_4, .tab_5, .tab_6, .tab_7, .tab_8, .tab_9 => .{ .tab_goto = @intFromEnum(id) - @intFromEnum(Id.tab_1) + 1 },
        .pane_vsplit => .{ .pane = .vsplit },
        .pane_split => .{ .pane = .split },
        .pane_left => .{ .pane = .left },
        .pane_down => .{ .pane = .down },
        .pane_up => .{ .pane = .up },
        .pane_right => .{ .pane = .right },
        .pane_next => .{ .pane = .next },
        .pane_prev => .{ .pane = .prev },
        .pane_only => .{ .pane = .only },
        .pane_equalize => .{ .pane = .equalize },
        .bookmark => .add_bookmark,
        .bookmarks => .toggle_bookmarks,
        .bookmark_next => .{ .next_bookmark = n },
        .bookmark_prev => .{ .prev_bookmark = n },
        // Keymap.feed fills in the letter from the next key.
        .mark => .{ .set_mark = 0 },
        .goto_mark => .{ .goto_mark = 0 },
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

/// Visual mode actions that keys can be bound to.
pub const VisualId = enum {
    left,
    right,
    up,
    down,
    word_next,
    word_prev,
    word_end,
    line_start,
    line_end,
    swap,
    color_1,
    color_2,
    color_3,
    color_4,
    color_5,
    color_6,
    highlight,
    underline,
    strikeout,
    highlight_note,
    copy,
    cancel,
};

pub fn defaultVisualKeys(id: VisualId) []const u8 {
    return switch (id) {
        .left => "h <Left>",
        .right => "l <Right>",
        .up => "k <Up>",
        .down => "j <Down>",
        .word_next => "w",
        .word_prev => "b",
        .word_end => "e",
        .line_start => "0 ^ <Home>",
        .line_end => "$ <End>",
        .swap => "o",
        .color_1 => "1",
        .color_2 => "2",
        .color_3 => "3",
        .color_4 => "4",
        .color_5 => "5",
        .color_6 => "6",
        .highlight => "a <CR>",
        .underline => "u",
        .strikeout => "x s",
        .highlight_note => "n",
        .copy => "y",
        .cancel => "<Esc> v q <C-c> <C-[>",
    };
}

fn toVisual(id: VisualId) VisualAction {
    return switch (id) {
        .left => .{ .move = .left },
        .right => .{ .move = .right },
        .up => .{ .move = .up },
        .down => .{ .move = .down },
        .word_next => .{ .move = .word_next },
        .word_prev => .{ .move = .word_prev },
        .word_end => .{ .move = .word_end },
        .line_start => .{ .move = .line_start },
        .line_end => .{ .move = .line_end },
        .swap => .swap,
        .color_1, .color_2, .color_3, .color_4, .color_5, .color_6 => .{ .color = @intCast(@intFromEnum(id) - @intFromEnum(VisualId.color_1)) },
        .highlight => .{ .annotate = .highlight },
        .underline => .{ .annotate = .underline },
        .strikeout => .{ .annotate = .strikeout },
        .highlight_note => .annotate_note,
        .copy => .copy,
        .cancel => .cancel,
    };
}

/// Keys of draw mode (D) that pick tools, widths and colors. Other keys
/// keep their normal meaning, so the page still scrolls.
pub const DrawId = enum {
    pen,
    marker,
    line,
    arrow,
    rect,
    ellipse,
    eraser,
    thinner,
    thicker,
    color_1,
    color_2,
    color_3,
    color_4,
    color_5,
    color_6,
    done,

    /// Palette index of a color action.
    pub fn color(id: DrawId) ?u8 {
        const i = @intFromEnum(id);
        const c1 = @intFromEnum(DrawId.color_1);
        return if (i >= c1 and i <= @intFromEnum(DrawId.color_6)) @intCast(i - c1) else null;
    }
};

pub fn defaultDrawKeys(id: DrawId) []const u8 {
    return switch (id) {
        .pen => "p",
        .marker => "m",
        .line => "l",
        .arrow => "a",
        .rect => "r",
        .ellipse => "o",
        .eraser => "e",
        .thinner => "[",
        .thicker => "]",
        .color_1 => "1",
        .color_2 => "2",
        .color_3 => "3",
        .color_4 => "4",
        .color_5 => "5",
        .color_6 => "6",
        .done => "<Esc>",
    };
}

// ----- key sequences -----

pub const max_seq = 4;

pub const Seq = struct {
    keys: [max_seq]Key = @splat(.{}),
    len: u8 = 0,

    pub fn slice(self: *const Seq) []const Key {
        return self.keys[0..self.len];
    }

    pub fn eql(a: Seq, b: Seq) bool {
        if (a.len != b.len) return false;
        for (a.keys[0..a.len], b.keys[0..b.len]) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }

    /// a is shorter than b and b starts with a.
    pub fn prefixOf(a: Seq, b: Seq) bool {
        if (a.len >= b.len) return false;
        for (a.keys[0..a.len], b.keys[0..a.len]) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }
};

pub fn Binding(comptime I: type) type {
    return struct { seq: Seq, id: I };
}

pub const NormalBinding = Binding(Id);
pub const VisualBinding = Binding(VisualId);
pub const DrawBinding = Binding(DrawId);

pub const ParseError = error{ Empty, BadKey, TooLong };

const names = [_]struct { name: []const u8, key: Key }{
    .{ .name = "space", .key = .{ .char = ' ' } },
    .{ .name = "tab", .key = .{ .special = .tab } },
    .{ .name = "esc", .key = .{ .special = .escape } },
    .{ .name = "escape", .key = .{ .special = .escape } },
    .{ .name = "cr", .key = .{ .char = '\r' } },
    .{ .name = "enter", .key = .{ .char = '\r' } },
    .{ .name = "return", .key = .{ .char = '\r' } },
    .{ .name = "bs", .key = .{ .char = 8 } },
    .{ .name = "backspace", .key = .{ .char = 8 } },
    .{ .name = "del", .key = .{ .special = .delete } },
    .{ .name = "delete", .key = .{ .special = .delete } },
    .{ .name = "up", .key = .{ .special = .up } },
    .{ .name = "down", .key = .{ .special = .down } },
    .{ .name = "left", .key = .{ .special = .left } },
    .{ .name = "right", .key = .{ .special = .right } },
    .{ .name = "pageup", .key = .{ .special = .page_up } },
    .{ .name = "pagedown", .key = .{ .special = .page_down } },
    .{ .name = "home", .key = .{ .special = .home } },
    .{ .name = "end", .key = .{ .special = .end } },
    .{ .name = "lt", .key = .{ .char = '<' } },
    .{ .name = "gt", .key = .{ .char = '>' } },
    .{ .name = "bar", .key = .{ .char = '|' } },
    .{ .name = "bslash", .key = .{ .char = '\\' } },
};

fn lowerAscii(ch: u21) u21 {
    return if (ch >= 'A' and ch <= 'Z') ch + 32 else ch;
}

fn upperAscii(ch: u21) u21 {
    return if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
}

/// The key inside angle brackets, such as "C-d", "S-Space" or "F5".
fn parseAngle(body: []const u8) ParseError!Key {
    var rest = body;
    var ctrl = false;
    var shift = false;
    while (rest.len > 2 and rest[1] == '-') {
        switch (rest[0]) {
            'c', 'C' => ctrl = true,
            's', 'S' => shift = true,
            else => return error.BadKey,
        }
        rest = rest[2..];
    }
    var key: Key = blk: {
        const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch return error.BadKey;
        if (n == rest.len) break :blk .{ .char = std.unicode.utf8Decode(rest) catch return error.BadKey };
        if (rest.len >= 2 and rest.len <= 3 and (rest[0] == 'f' or rest[0] == 'F')) {
            const num = std.fmt.parseInt(u8, rest[1..], 10) catch return error.BadKey;
            if (num < 1 or num > 12) return error.BadKey;
            break :blk .{ .special = @enumFromInt(@intFromEnum(Special.f1) + num - 1) };
        }
        for (names) |e| if (std.ascii.eqlIgnoreCase(e.name, rest)) break :blk e.key;
        return error.BadKey;
    };
    key.ctrl = ctrl;
    if (shift and key.special == .none and key.char < 128 and std.ascii.isAlphabetic(@intCast(key.char))) {
        key.char = upperAscii(key.char);
    } else key.shift = shift;
    return key;
}

/// Parse one binding in Vim notation, such as "gg", "<C-w>v" or "<S-Tab>".
pub fn parseSeq(tok: []const u8) ParseError!Seq {
    var seq: Seq = .{};
    var i: usize = 0;
    while (i < tok.len) {
        if (seq.len == max_seq) return error.TooLong;
        var key: Key = .{};
        const close = if (tok[i] == '<') std.mem.indexOfScalarPos(u8, tok, i + 1, '>') else null;
        if (close != null and close.? > i + 1) {
            key = try parseAngle(tok[i + 1 .. close.?]);
            i = close.? + 1;
        } else {
            const n = std.unicode.utf8ByteSequenceLength(tok[i]) catch return error.BadKey;
            if (i + n > tok.len) return error.BadKey;
            key.char = std.unicode.utf8Decode(tok[i .. i + n]) catch return error.BadKey;
            if (key.char < ' ') return error.BadKey;
            i += n;
        }
        seq.keys[seq.len] = key;
        seq.len += 1;
    }
    if (seq.len == 0) return error.Empty;
    return seq;
}

fn countDefaults(comptime I: type, comptime keysOf: fn (I) []const u8) usize {
    var n: usize = 0;
    for (std.enums.values(I)) |id| {
        var it = std.mem.tokenizeScalar(u8, keysOf(id), ' ');
        while (it.next()) |_| n += 1;
    }
    return n;
}

fn buildDefaults(comptime I: type, comptime keysOf: fn (I) []const u8) [countDefaults(I, keysOf)]Binding(I) {
    @setEvalBranchQuota(200_000);
    var out: [countDefaults(I, keysOf)]Binding(I) = undefined;
    var k: usize = 0;
    for (std.enums.values(I)) |id| {
        var it = std.mem.tokenizeScalar(u8, keysOf(id), ' ');
        while (it.next()) |tok| {
            out[k] = .{ .seq = parseSeq(tok) catch @compileError("bad default key " ++ tok), .id = id };
            k += 1;
        }
    }
    return out;
}

const default_normal_array = blk: {
    @setEvalBranchQuota(200_000);
    break :blk buildDefaults(Id, defaultKeys);
};
const default_visual_array = blk: {
    @setEvalBranchQuota(200_000);
    break :blk buildDefaults(VisualId, defaultVisualKeys);
};
const default_draw_array = blk: {
    @setEvalBranchQuota(200_000);
    break :blk buildDefaults(DrawId, defaultDrawKeys);
};
pub const default_normal: []const NormalBinding = &default_normal_array;
pub const default_draw: []const DrawBinding = &default_draw_array;
pub const default_visual: []const VisualBinding = &default_visual_array;

/// Bindings in effect; the config file replaces them.
pub var normal_bindings: []const NormalBinding = default_normal;
pub var visual_bindings: []const VisualBinding = default_visual;
pub var draw_bindings: []const DrawBinding = default_draw;

/// The name of an action in the config file: "scroll-down".
pub fn idName(id: anytype, buf: []u8) []const u8 {
    const tag = @tagName(id);
    const n = @min(tag.len, buf.len);
    for (tag[0..n], buf[0..n]) |ch, *o| o.* = if (ch == '_') '-' else ch;
    return buf[0..n];
}

pub fn parseId(comptime I: type, name: []const u8) ?I {
    var buf: [32]u8 = undefined;
    if (name.len > buf.len) return null;
    for (name, buf[0..name.len]) |ch, *o| o.* = if (ch == '-') '_' else ch;
    return std.meta.stringToEnum(I, buf[0..name.len]);
}

// ----- matching -----

/// Shift with a lowercase letter types the uppercase one.
fn normalize(key: Key) Key {
    var k = key;
    if (k.shift and k.special == .none and k.char >= 'a' and k.char <= 'z') k.char = upperAscii(k.char);
    return k;
}

fn keyMatches(spec: Key, ev: Key, ctrl_optional: bool) bool {
    if (spec.special != ev.special) return false;
    if (spec.special == .none and spec.char != ev.char) return false;
    if (spec.ctrl != ev.ctrl and !(ctrl_optional and !spec.ctrl)) return false;
    if (spec.shift) return ev.shift;
    if (spec.special != .none or spec.char == ' ') return !ev.shift;
    return true;
}

const Match = enum { none, prefix, exact };

/// relax: as in Vim, Ctrl may stay held for the rest of a sequence that
/// starts with a Ctrl key (Ctrl-w Ctrl-v).
fn matchSeq(spec: []const Key, typed: []const Key, relax: bool) Match {
    if (typed.len > spec.len) return .none;
    const relax_rest = relax and spec[0].ctrl;
    for (typed, 0..) |k, i| if (!keyMatches(spec[i], k, i > 0 and relax_rest)) return .none;
    return if (typed.len == spec.len) .exact else .prefix;
}

fn Lookup(comptime I: type) type {
    return struct { exact: ?I = null, prefix: bool = false };
}

fn lookup(comptime I: type, bindings: []const Binding(I), typed: []const Key) Lookup(I) {
    var r: Lookup(I) = .{};
    for (bindings) |*b| switch (matchSeq(b.seq.slice(), typed, false)) {
        .exact => return .{ .exact = b.id },
        .prefix => r.prefix = true,
        .none => {},
    };
    for (bindings) |*b| switch (matchSeq(b.seq.slice(), typed, true)) {
        .exact => if (r.exact == null) {
            r.exact = b.id;
        },
        .prefix => r.prefix = true,
        .none => {},
    };
    return r;
}

pub const Keymap = struct {
    count: u32 = 0,
    typed: [max_seq]Key = undefined,
    len: u8 = 0,
    /// The mark action that waits for its letter.
    wait: ?Id = null,

    pub fn reset(self: *Keymap) void {
        self.* = .{};
    }

    pub fn isPending(self: Keymap) bool {
        return self.count > 0 or self.len > 0;
    }

    /// Text of the pending prefix, e.g. "12g" or "Ctrl-w".
    pub fn describe(self: *const Keymap, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        if (self.count > 0) w.print("{d}", .{self.count}) catch {};
        writeKeys(&w, self.typed[0..self.len], .human) catch {};
        return w.buffered();
    }

    /// Feed one key press. Returns an action once a binding is complete.
    pub fn feed(self: *Keymap, raw: Key) ?Action {
        const key = normalize(raw);
        const plain = !key.ctrl and key.special == .none;
        if (self.wait) |id| {
            self.reset();
            if (!plain or !bookmarks.isMark(key.char)) return null;
            const letter: u8 = @intCast(key.char);
            return if (id == .mark) .{ .set_mark = letter } else .{ .goto_mark = letter };
        }
        if (self.len == 0 and plain and key.char >= '0' and key.char <= '9' and (key.char != '0' or self.count > 0)) {
            self.count = @min(self.count * 10 + @as(u32, @intCast(key.char - '0')), 999_999);
            return null;
        }
        self.typed[self.len] = key;
        self.len += 1;
        const r = lookup(Id, normal_bindings, self.typed[0..self.len]);
        if (r.exact) |id| {
            if (id == .mark or id == .goto_mark) {
                self.wait = id;
                return null;
            }
            const counted = self.count > 0;
            const n: u32 = if (counted) self.count else 1;
            self.reset();
            return toAction(id, n, counted);
        }
        if (r.prefix and self.len < max_seq) return null;
        self.reset();
        return null;
    }
};

pub fn drawKey(key: Key) ?DrawId {
    const one = [1]Key{normalize(key)};
    return lookup(DrawId, draw_bindings, &one).exact;
}

pub fn visualKey(key: Key) ?VisualAction {
    const one = [1]Key{normalize(key)};
    const id = lookup(VisualId, visual_bindings, &one).exact orelse return null;
    return toVisual(id);
}

// ----- writing keys -----

pub const Style = enum {
    /// Vim notation, as in the config file: <C-w>v.
    vim,
    /// For people: Ctrl-w v.
    human,
    /// GTK accelerators for AdwShortcutLabel: <ctrl>w+v.
    gtk,
};

const gtk_names = [_]struct { ch: u8, name: []const u8 }{
    .{ .ch = ' ', .name = "space" },
    .{ .ch = '!', .name = "exclam" },
    .{ .ch = '"', .name = "quotedbl" },
    .{ .ch = '#', .name = "numbersign" },
    .{ .ch = '$', .name = "dollar" },
    .{ .ch = '%', .name = "percent" },
    .{ .ch = '&', .name = "ampersand" },
    .{ .ch = '\'', .name = "apostrophe" },
    .{ .ch = '(', .name = "parenleft" },
    .{ .ch = ')', .name = "parenright" },
    .{ .ch = '*', .name = "asterisk" },
    .{ .ch = '+', .name = "plus" },
    .{ .ch = ',', .name = "comma" },
    .{ .ch = '-', .name = "minus" },
    .{ .ch = '.', .name = "period" },
    .{ .ch = '/', .name = "slash" },
    .{ .ch = ':', .name = "colon" },
    .{ .ch = ';', .name = "semicolon" },
    .{ .ch = '<', .name = "less" },
    .{ .ch = '=', .name = "equal" },
    .{ .ch = '>', .name = "greater" },
    .{ .ch = '?', .name = "question" },
    .{ .ch = '@', .name = "at" },
    .{ .ch = '[', .name = "bracketleft" },
    .{ .ch = '\\', .name = "backslash" },
    .{ .ch = ']', .name = "bracketright" },
    .{ .ch = '^', .name = "asciicircum" },
    .{ .ch = '_', .name = "underscore" },
    .{ .ch = 0x60, .name = "grave" },
    .{ .ch = '{', .name = "braceleft" },
    .{ .ch = '|', .name = "bar" },
    .{ .ch = '}', .name = "braceright" },
    .{ .ch = '~', .name = "asciitilde" },
};

fn specialName(s: Special, style: Style) []const u8 {
    return switch (s) {
        .none => "",
        .up => "Up",
        .down => "Down",
        .left => "Left",
        .right => "Right",
        .page_up => switch (style) {
            .vim => "PageUp",
            .human => "PgUp",
            .gtk => "Page_Up",
        },
        .page_down => switch (style) {
            .vim => "PageDown",
            .human => "PgDn",
            .gtk => "Page_Down",
        },
        .home => "Home",
        .end => "End",
        .escape => if (style == .gtk) "Escape" else "Esc",
        .tab => "Tab",
        .delete => if (style == .gtk) "Delete" else "Del",
        .f1 => "F1",
        .f2 => "F2",
        .f3 => "F3",
        .f4 => "F4",
        .f5 => "F5",
        .f6 => "F6",
        .f7 => "F7",
        .f8 => "F8",
        .f9 => "F9",
        .f10 => "F10",
        .f11 => "F11",
        .f12 => "F12",
    };
}

fn writeChar(w: *std.Io.Writer, ch: u21) std.Io.Writer.Error!void {
    var enc: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(ch, &enc) catch return;
    try w.writeAll(enc[0..n]);
}

pub fn writeKey(w: *std.Io.Writer, key: Key, style: Style) std.Io.Writer.Error!void {
    const named: ?[]const u8 = if (key.special != .none) specialName(key.special, style) else switch (key.char) {
        ' ' => if (style == .gtk) "space" else "Space",
        '\r' => switch (style) {
            .vim => "CR",
            .human => "Enter",
            .gtk => "Return",
        },
        8 => if (style == .gtk) "BackSpace" else "BS",
        else => null,
    };
    switch (style) {
        .vim => {
            const plain = !key.ctrl and !key.shift;
            if (plain and named == null) {
                if (key.char == '<') return w.writeAll("<lt>");
                return writeChar(w, key.char);
            }
            try w.writeAll("<");
            if (key.ctrl) try w.writeAll("C-");
            if (key.shift) try w.writeAll("S-");
            if (named) |n| try w.writeAll(n) else if (key.char == '>') try w.writeAll("gt") else try writeChar(w, key.char);
            try w.writeAll(">");
        },
        .human => {
            if (key.ctrl) try w.writeAll("Ctrl-");
            if (key.shift) try w.writeAll("Shift-");
            if (named) |n| try w.writeAll(n) else try writeChar(w, key.char);
        },
        .gtk => {
            if (key.ctrl) try w.writeAll("<ctrl>");
            const upper = key.special == .none and key.char >= 'A' and key.char <= 'Z';
            if (key.shift or upper) try w.writeAll("<shift>");
            if (named) |n| return w.writeAll(n);
            if (upper) return writeChar(w, lowerAscii(key.char));
            if (key.char < 128) for (gtk_names) |e| if (e.ch == key.char) return w.writeAll(e.name);
            if (key.char < 128) return writeChar(w, key.char);
            try w.print("U{X:0>4}", .{key.char});
        },
    }
}

pub fn writeKeys(w: *std.Io.Writer, keys: []const Key, style: Style) std.Io.Writer.Error!void {
    for (keys, 0..) |k, i| {
        if (i > 0) switch (style) {
            .vim => {},
            .human => if (keys[i - 1].ctrl or keys[i - 1].special != .none or k.ctrl or k.special != .none) try w.writeAll(" "),
            .gtk => try w.writeAll("+"),
        };
        try writeKey(w, k, style);
    }
}

/// A binding written in a style; returns "" when buf is too small.
pub fn formatSeq(seq: Seq, style: Style, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    writeKeys(&w, seq.slice(), style) catch return "";
    return w.buffered();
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
    try testing.expectEqual(Action.follow_link, feedAll(&km, "f").?);
    try testing.expectEqual(Action.preview_link, feedAll(&km, "p").?);
    try testing.expectEqual(Action.add_text, feedAll(&km, "T").?);
    try testing.expectEqual(Action.delete_annot, km.feed(.{ .special = .delete }).?);
    try testing.expectEqual(VisualAction{ .move = .word_next }, visualKey(.{ .char = 'w' }).?);
    try testing.expectEqual(VisualAction{ .color = 2 }, visualKey(.{ .char = '3' }).?);
    try testing.expectEqual(VisualAction{ .annotate = .underline }, visualKey(.{ .char = 'u' }).?);
    try testing.expectEqual(VisualAction{ .annotate = .highlight }, visualKey(.{ .char = '\r' }).?);
    try testing.expectEqual(VisualAction.cancel, visualKey(.{ .special = .escape }).?);
    try testing.expectEqual(DrawId.marker, drawKey(.{ .char = 'm' }).?);
    try testing.expectEqual(DrawId.thicker, drawKey(.{ .char = ']' }).?);
    try testing.expectEqual(@as(?u8, 2), drawKey(.{ .char = '3' }).?.color());
    try testing.expectEqual(DrawId.done, drawKey(.{ .special = .escape }).?);
    try testing.expectEqual(@as(?DrawId, null), drawKey(.{ .char = 'j' }));
}

test "bookmark and mark keys" {
    var km: Keymap = .{};
    try testing.expectEqual(Action.add_bookmark, feedAll(&km, "M").?);
    try testing.expectEqual(Action.toggle_bookmarks, feedAll(&km, "B").?);
    try testing.expectEqual(Action{ .next_bookmark = 1 }, feedAll(&km, "gb").?);
    try testing.expectEqual(Action{ .prev_bookmark = 3 }, feedAll(&km, "3gB").?);
    // A mark key waits for its letter.
    try testing.expectEqual(@as(?Action, null), feedAll(&km, "m"));
    try testing.expect(km.isPending());
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("m", km.describe(&buf));
    try testing.expectEqual(Action{ .set_mark = 'a' }, feedAll(&km, "a").?);
    try testing.expect(!km.isPending());
    try testing.expectEqual(Action{ .goto_mark = 'Q' }, feedAll(&km, "'Q").?);
    try testing.expectEqual(Action{ .goto_mark = 'j' }, feedAll(&km, "`j").?);
    // Anything but a letter cancels, and is not a count or a binding.
    try testing.expectEqual(@as(?Action, null), feedAll(&km, "m5"));
    try testing.expect(!km.isPending());
    try testing.expectEqual(@as(?Action, null), feedAll(&km, "'"));
    try testing.expectEqual(@as(?Action, null), km.feed(.{ .special = .escape }));
    try testing.expectEqual(@as(?Action, null), feedAll(&km, "m"));
    try testing.expectEqual(@as(?Action, null), km.feed(.{ .char = 'a', .ctrl = true }));
    try testing.expectEqual(Action{ .scroll_down = 1 }, feedAll(&km, "j").?);
}

test "tab and pane keys" {
    var km: Keymap = .{};
    try testing.expectEqual(Action{ .tab_next = 1 }, feedAll(&km, "gt").?);
    try testing.expectEqual(Action{ .tab_goto = 3 }, feedAll(&km, "3gt").?);
    try testing.expectEqual(Action{ .tab_prev = 2 }, feedAll(&km, "2gT").?);
    try testing.expectEqual(Action.tab_new, km.feed(.{ .char = 't', .ctrl = true }).?);
    try testing.expectEqual(Action{ .tab_goto = 4 }, km.feed(.{ .char = '4', .ctrl = true }).?);
    try testing.expectEqual(Action{ .tab_next = 1 }, km.feed(.{ .special = .page_down, .ctrl = true }).?);
    try testing.expectEqual(Action.close_pane, km.feed(.{ .char = 'q' }).?);
    try testing.expectEqual(Action.quit, km.feed(.{ .char = 'q', .ctrl = true }).?);

    try testing.expectEqual(@as(?Action, null), km.feed(.{ .char = 'w', .ctrl = true }));
    try testing.expect(km.isPending());
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("Ctrl-w", km.describe(&buf));
    try testing.expectEqual(Action{ .pane = .vsplit }, km.feed(.{ .char = 'v' }).?);
    try testing.expect(!km.isPending());
    _ = km.feed(.{ .char = 'w', .ctrl = true });
    try testing.expectEqual(Action{ .pane = .split }, km.feed(.{ .char = 's', .ctrl = true }).?);
    _ = km.feed(.{ .char = 'w', .ctrl = true });
    try testing.expectEqual(Action{ .pane = .left }, km.feed(.{ .char = 'h' }).?);
    _ = km.feed(.{ .char = 'w', .ctrl = true });
    try testing.expectEqual(Action{ .pane = .next }, km.feed(.{ .char = 'w', .ctrl = true }).?);
    _ = km.feed(.{ .char = 'w', .ctrl = true });
    try testing.expectEqual(Action{ .pane = .equalize }, km.feed(.{ .char = '=' }).?);
    _ = km.feed(.{ .char = 'w', .ctrl = true });
    try testing.expectEqual(@as(?Action, null), km.feed(.{ .char = 'x' }));
    try testing.expect(!km.isPending());
}

test "vim notation" {
    const s = try parseSeq("<C-w>v");
    try testing.expectEqual(@as(u8, 2), s.len);
    try testing.expect(s.keys[0].ctrl and s.keys[0].char == 'w');
    try testing.expectEqual(@as(u21, 'Z'), (try parseSeq("<C-S-z>")).keys[0].char);
    try testing.expect((try parseSeq("<S-Space>")).keys[0].shift);
    try testing.expectEqual(Special.f5, (try parseSeq("<F5>")).keys[0].special);
    try testing.expectEqual(@as(u21, '<'), (try parseSeq("<")).keys[0].char);
    try testing.expectEqual(@as(u21, '-'), (try parseSeq("<C-->")).keys[0].char);
    try testing.expectError(error.BadKey, parseSeq("<Foo>"));
    try testing.expectError(error.BadKey, parseSeq("<A-x>"));
    try testing.expectError(error.TooLong, parseSeq("abcde"));
    var buf: [32]u8 = undefined;
    for ([_][]const u8{ "<C-w>v", "gg", "<S-Space>", "<lt>", "<C-PageDown>", "<CR>", "J" }) |t| {
        try testing.expectEqualStrings(t, formatSeq(try parseSeq(t), .vim, &buf));
    }
    try testing.expectEqualStrings("<ctrl>w+v", formatSeq(try parseSeq("<C-w>v"), .gtk, &buf));
    try testing.expectEqualStrings("<shift>j", formatSeq(try parseSeq("J"), .gtk, &buf));
    try testing.expectEqualStrings("bracketright", formatSeq(try parseSeq("]"), .gtk, &buf));
    try testing.expectEqualStrings("Ctrl-w v", formatSeq(try parseSeq("<C-w>v"), .human, &buf));
    try testing.expectEqual(Id.scroll_down, parseId(Id, "scroll-down").?);
    try testing.expectEqualStrings("tab-next", idName(Id.tab_next, &buf));
}

test "custom bindings" {
    const custom = [_]NormalBinding{
        .{ .seq = try parseSeq("x"), .id = .next_page },
        .{ .seq = try parseSeq("<S-Down>"), .id = .last_page },
        .{ .seq = try parseSeq(",t"), .id = .night },
    };
    normal_bindings = &custom;
    defer normal_bindings = default_normal;
    var km: Keymap = .{};
    try testing.expectEqual(Action{ .next_page = 3 }, feedAll(&km, "3x").?);
    try testing.expectEqual(@as(?Action, null), km.feed(.{ .char = 'j' }));
    try testing.expectEqual(@as(?Action, null), km.feed(.{ .special = .down }));
    try testing.expectEqual(Action.last_page, km.feed(.{ .special = .down, .shift = true }).?);
    try testing.expectEqual(Action.toggle_recolor, feedAll(&km, ",t").?);
    // Shift with a lowercase letter counts as the uppercase letter.
    normal_bindings = default_normal;
    try testing.expectEqual(Action{ .next_page = 1 }, km.feed(.{ .char = 'j', .shift = true }).?);
    try testing.expectEqual(Action{ .redo = 1 }, km.feed(.{ .char = 'z', .ctrl = true, .shift = true }).?);
}
