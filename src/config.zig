//! The config file: ~/.config/folio/config.ini.
//!
//! An INI file with the sections [view], [colors], [night],
//! [annotations], [text], [keys] and [visual-keys]. Lines starting with
//! # or ; are comments. parse() never fails on bad input: it keeps the
//! default for every line it cannot use and reports the line.
const std = @import("std");
const annotations = @import("annotations.zig");
const commands = @import("commands.zig");
const keymap = @import("keymap.zig");
const layout = @import("layout.zig");

const Allocator = std.mem.Allocator;

pub const Theme = commands.Theme;

/// Night mode when Folio starts.
pub const NightStart = enum { remember, on, off };

/// A fill color: a fixed color or the desktop accent color, with opacity.
pub const Paint = struct {
    accent: bool = false,
    rgb: u32 = 0,
    alpha: f64 = 1,
};

pub const Config = struct {
    // [view]
    theme: Theme = .system,
    fit: layout.Fit = .width,
    /// Zoom in percent when fit is none.
    zoom: f64 = 100,
    smooth_scroll: bool = true,
    /// Pixels per j/k press or wheel notch.
    scroll_step: f64 = 64,
    /// Percent added or removed by one zoom step.
    zoom_step: f64 = 15,
    page_gap: f64 = 18,
    /// Width of the overview thumbnails, in pixels.
    thumbnail_size: f64 = 180,
    /// Put the tab bar in the header bar when there are two or more tabs.
    tabs_in_header: commands.TabsHeader = .never,
    margin: f64 = 28,
    hint_chars: []const u8 = "sadfjklewcmpgh",

    // [colors]
    background_light: u32 = 0xdedee2,
    background_dark: u32 = 0x1e1e21,
    search: Paint = .{ .rgb = 0xffd600, .alpha = 0.38 },
    search_current: Paint = .{ .accent = true, .alpha = 0.35 },
    selection: Paint = .{ .accent = true, .alpha = 0.28 },
    hints: Paint = .{ .accent = true, .alpha = 0.96 },
    hint_text: u32 = 0xffffff,

    // [night]
    night: NightStart = .remember,
    night_paper: u32 = 0x242429,
    night_ink: u32 = 0xdcdce2,
    night_highlight_opacity: f64 = 0.42,

    // [annotations]
    palette: [annotations.default_palette.len]annotations.Color = annotations.default_palette,
    /// Palette index of the first color.
    default_color: usize = 0,
    highlight_opacity: f64 = 1,

    // [text]
    /// Font family of new text boxes; empty means the interface font.
    text_font: []const u8 = "",
    text_size: f64 = 12,
    text_color: u32 = annotations.text_black,
    text_box: annotations.Box = .none,

    // [draw]
    /// Widths of new pen strokes and shapes, and of marker strokes, in points.
    pen_width: f64 = 2,
    marker_width: f64 = 12,
    /// Passes of smoothing applied to freehand strokes.
    smoothing: f64 = 2,
    /// Vary the width of freehand strokes with the pressure of a tablet pen.
    pressure: bool = true,

    // [keys], [visual-keys] and [draw-keys]
    normal_keys: []const keymap.NormalBinding = keymap.default_normal,
    visual_keys: []const keymap.VisualBinding = keymap.default_visual,
    draw_keys: []const keymap.DrawBinding = keymap.default_draw,
};

/// The config in use; app.zig replaces it when the file changes.
pub var current: Config = .{};

pub const Diag = struct { line: usize, msg: []const u8 };

/// A parsed config file; its strings live in the arena.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    config: Config,
    diags: []const Diag,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
    }
};

const Section = enum { none, view, colors, night, annotations, text, draw, keys, visual_keys, draw_keys, unknown };

const Parser = struct {
    arena: Allocator,
    cfg: Config = .{},
    diags: std.ArrayList(Diag) = .empty,
    line: usize = 0,
    /// Actions given in [keys] / [visual-keys], with their lines.
    normal: std.ArrayList(UserBinding(keymap.Id)) = .empty,
    visual: std.ArrayList(UserBinding(keymap.VisualId)) = .empty,
    normal_set: std.EnumSet(keymap.Id) = .empty,
    visual_set: std.EnumSet(keymap.VisualId) = .empty,
    draws: std.ArrayList(UserBinding(keymap.DrawId)) = .empty,
    draw_set: std.EnumSet(keymap.DrawId) = .empty,

    fn warn(self: *Parser, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.arena, fmt, args) catch return;
        self.diags.append(self.arena, .{ .line = self.line, .msg = msg }) catch {};
    }
};

fn UserBinding(comptime I: type) type {
    return struct { seq: keymap.Seq, id: I, line: usize };
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r");
}

pub fn parseColor(s: []const u8) ?u32 {
    var t = trim(s);
    if (t.len > 0 and t[0] == '#') t = t[1..];
    if (t.len == 3) {
        var out: u32 = 0;
        for (t) |ch| {
            const v = std.fmt.charToDigit(ch, 16) catch return null;
            out = out << 8 | (v * 17);
        }
        return out;
    }
    if (t.len != 6) return null;
    return std.fmt.parseInt(u32, t, 16) catch null;
}

fn parseBool(s: []const u8) ?bool {
    const t = trim(s);
    inline for (.{ "true", "yes", "on", "1" }) |w| if (std.ascii.eqlIgnoreCase(t, w)) return true;
    inline for (.{ "false", "no", "off", "0" }) |w| if (std.ascii.eqlIgnoreCase(t, w)) return false;
    return null;
}

fn parseFloat(s: []const u8) ?f64 {
    var t = trim(s);
    if (t.len > 0 and t[t.len - 1] == '%') t = trim(t[0 .. t.len - 1]);
    const v = std.fmt.parseFloat(f64, t) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

fn parseEnum(comptime E: type, s: []const u8) ?E {
    var buf: [32]u8 = undefined;
    const t = trim(s);
    if (t.len > buf.len) return null;
    for (t, buf[0..t.len]) |ch, *o| o.* = if (ch == '-') '_' else std.ascii.toLower(ch);
    return std.meta.stringToEnum(E, buf[0..t.len]);
}

/// "accent [opacity]" or "#rrggbb [opacity]"; a missing opacity keeps old.
fn parsePaint(s: []const u8, old: Paint) ?Paint {
    var it = std.mem.tokenizeAny(u8, s, " \t");
    const first = it.next() orelse return null;
    var p = old;
    if (std.ascii.eqlIgnoreCase(first, "accent")) {
        p.accent = true;
    } else {
        p.accent = false;
        p.rgb = parseColor(first) orelse return null;
    }
    if (it.next()) |a| {
        const v = parseFloat(a) orelse return null;
        p.alpha = if (std.mem.endsWith(u8, a, "%")) v / 100 else v;
        if (p.alpha < 0 or p.alpha > 1) return null;
    }
    if (it.next() != null) return null;
    return p;
}

fn inRange(p: *Parser, key: []const u8, v: ?f64, lo: f64, hi: f64) ?f64 {
    const x = v orelse {
        p.warn("{s}: expected a number", .{key});
        return null;
    };
    if (x < lo or x > hi) {
        p.warn("{s}: {d} is outside {d}\u{2013}{d}", .{ key, x, lo, hi });
        return null;
    }
    return x;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn setColor(p: *Parser, key: []const u8, val: []const u8, out: *u32) void {
    out.* = parseColor(val) orelse return p.warn("{s}: expected a color such as #1e1e21", .{key});
}

fn setPaint(p: *Parser, key: []const u8, val: []const u8, out: *Paint) void {
    out.* = parsePaint(val, out.*) orelse return p.warn("{s}: expected \"accent\" or a color, then an optional opacity from 0 to 1", .{key});
}

fn setEnum(comptime E: type, p: *Parser, key: []const u8, val: []const u8, out: *E) void {
    out.* = parseEnum(E, val) orelse {
        var names: std.ArrayList(u8) = .empty;
        for (std.meta.fieldNames(E), 0..) |name, i| {
            names.appendSlice(p.arena, if (i == 0) "" else ", ") catch {};
            names.appendSlice(p.arena, name) catch {};
        }
        return p.warn("{s}: expected one of {s}", .{ key, names.items });
    };
}

fn setNum(p: *Parser, key: []const u8, val: []const u8, out: *f64, lo: f64, hi: f64) void {
    out.* = inRange(p, key, parseFloat(val), lo, hi) orelse return;
}

fn unknownKey(p: *Parser, key: []const u8) void {
    p.warn("unknown setting \"{s}\"", .{key});
}

fn view(p: *Parser, key: []const u8, val: []const u8) void {
    const cfg = &p.cfg;
    if (eql(key, "theme")) return setEnum(Theme, p, key, val, &cfg.theme);
    if (eql(key, "fit")) {
        if (std.ascii.eqlIgnoreCase(trim(val), "none") or std.ascii.eqlIgnoreCase(trim(val), "zoom")) {
            cfg.fit = .none;
            return;
        }
        return setEnum(layout.Fit, p, key, val, &cfg.fit);
    }
    if (eql(key, "zoom")) return setNum(p, key, val, &cfg.zoom, 10, 800);
    if (eql(key, "smooth-scroll")) {
        cfg.smooth_scroll = parseBool(val) orelse return p.warn("{s}: expected true or false", .{key});
        return;
    }
    if (eql(key, "scroll-step")) return setNum(p, key, val, &cfg.scroll_step, 4, 1000);
    if (eql(key, "zoom-step")) return setNum(p, key, val, &cfg.zoom_step, 1, 100);
    if (eql(key, "page-gap")) return setNum(p, key, val, &cfg.page_gap, 0, 400);
    if (eql(key, "margin")) return setNum(p, key, val, &cfg.margin, 0, 400);
    if (eql(key, "thumbnail-size")) return setNum(p, key, val, &cfg.thumbnail_size, 60, 600);
    if (eql(key, "tabs-in-header")) return setEnum(commands.TabsHeader, p, key, val, &cfg.tabs_in_header);
    if (eql(key, "hint-chars")) {
        const t = trim(val);
        if (t.len < 2) return p.warn("{s}: give at least 2 characters", .{key});
        for (t, 0..) |ch, i| {
            if (ch <= ' ' or ch > '~') return p.warn("{s}: use printable ASCII characters only", .{key});
            if (std.mem.indexOfScalar(u8, t[0..i], ch) != null) return p.warn("{s}: \"{c}\" appears twice", .{ key, ch });
        }
        cfg.hint_chars = p.arena.dupe(u8, t) catch return;
        return;
    }
    unknownKey(p, key);
}

fn colors(p: *Parser, key: []const u8, val: []const u8) void {
    const cfg = &p.cfg;
    if (eql(key, "background-light")) return setColor(p, key, val, &cfg.background_light);
    if (eql(key, "background-dark")) return setColor(p, key, val, &cfg.background_dark);
    if (eql(key, "search")) return setPaint(p, key, val, &cfg.search);
    if (eql(key, "search-current")) return setPaint(p, key, val, &cfg.search_current);
    if (eql(key, "selection")) return setPaint(p, key, val, &cfg.selection);
    if (eql(key, "hints")) return setPaint(p, key, val, &cfg.hints);
    if (eql(key, "hint-text")) return setColor(p, key, val, &cfg.hint_text);
    unknownKey(p, key);
}

fn night(p: *Parser, key: []const u8, val: []const u8) void {
    const cfg = &p.cfg;
    if (eql(key, "start")) return setEnum(NightStart, p, key, val, &cfg.night);
    if (eql(key, "paper")) return setColor(p, key, val, &cfg.night_paper);
    if (eql(key, "ink")) return setColor(p, key, val, &cfg.night_ink);
    if (eql(key, "highlight-opacity")) return setNum(p, key, val, &cfg.night_highlight_opacity, 0, 1);
    unknownKey(p, key);
}

fn annots(p: *Parser, key: []const u8, val: []const u8) void {
    const cfg = &p.cfg;
    if (std.mem.startsWith(u8, key, "color-") and key.len == 7 and key[6] >= '1' and key[6] <= '0' + cfg.palette.len) {
        const idx = key[6] - '1';
        var it = std.mem.tokenizeAny(u8, val, " \t");
        const name = it.next() orelse return p.warn("{s}: expected a name and colors", .{key});
        if (parseColor(name) != null) return p.warn("{s}: start with a name, for example: teal #96f2d7 #0ca678", .{key});
        const light = parseColor(it.next() orelse return p.warn("{s}: give at least the highlight color after the name", .{key})) orelse return p.warn("{s}: bad highlight color", .{key});
        var col: annotations.Color = .{ .name = p.arena.dupe(u8, name) catch return, .light = light, .strong = light, .dark = light };
        if (it.next()) |s| {
            col.strong = parseColor(s) orelse return p.warn("{s}: bad mark color", .{key});
            col.dark = col.strong;
        } else col.strong = darken(light, 0.25);
        if (it.next()) |s| {
            col.dark = parseColor(s) orelse return p.warn("{s}: bad text color", .{key});
        } else col.dark = darken(col.strong, 0.3);
        if (it.next() != null) return p.warn("{s}: too many values", .{key});
        cfg.palette[idx] = col;
        return;
    }
    if (eql(key, "default-color")) {
        const t = trim(val);
        if (std.fmt.parseInt(usize, t, 10)) |n| {
            if (n < 1 or n > cfg.palette.len) return p.warn("{s}: use 1\u{2013}{d}", .{ key, cfg.palette.len });
            cfg.default_color = n - 1;
            return;
        } else |_| {}
        for (cfg.palette, 0..) |col, i| if (std.ascii.eqlIgnoreCase(col.name, t)) {
            cfg.default_color = i;
            return;
        };
        return p.warn("{s}: no palette color named \"{s}\"", .{ key, t });
    }
    if (eql(key, "highlight-opacity")) return setNum(p, key, val, &cfg.highlight_opacity, 0, 1);
    unknownKey(p, key);
}

fn darken(color: u32, amount: f64) u32 {
    var out: u32 = 0;
    inline for (.{ 16, 8, 0 }) |sh| {
        const v: f64 = @floatFromInt((color >> sh) & 0xff);
        out |= @as(u32, @intFromFloat(@round(v * (1 - amount)))) << sh;
    }
    return out;
}

fn textSection(p: *Parser, key: []const u8, val: []const u8) void {
    const cfg = &p.cfg;
    if (eql(key, "font")) {
        const t = trim(val);
        cfg.text_font = if (std.ascii.eqlIgnoreCase(t, "system")) "" else p.arena.dupe(u8, t) catch return;
        return;
    }
    if (eql(key, "size")) return setNum(p, key, val, &cfg.text_size, 4, 144);
    if (eql(key, "color")) {
        const t = trim(val);
        for (cfg.palette) |col| if (std.ascii.eqlIgnoreCase(col.name, t)) {
            cfg.text_color = col.dark;
            return;
        };
        if (std.ascii.eqlIgnoreCase(t, "black")) {
            cfg.text_color = annotations.text_black;
            return;
        }
        return setColor(p, key, val, &cfg.text_color);
    }
    if (eql(key, "box")) {
        const t = trim(val);
        if (std.ascii.eqlIgnoreCase(t, "filled")) {
            cfg.text_box = .fill;
            return;
        }
        if (std.ascii.eqlIgnoreCase(t, "bordered")) {
            cfg.text_box = .border;
            return;
        }
        return setEnum(annotations.Box, p, key, val, &cfg.text_box);
    }
    unknownKey(p, key);
}

fn drawSection(p: *Parser, key: []const u8, val: []const u8) void {
    const cfg = &p.cfg;
    if (eql(key, "pen-width")) return setNum(p, key, val, &cfg.pen_width, 0.25, 50);
    if (eql(key, "marker-width")) return setNum(p, key, val, &cfg.marker_width, 1, 80);
    if (eql(key, "smoothing")) return setNum(p, key, val, &cfg.smoothing, 0, 6);
    if (eql(key, "pressure")) {
        cfg.pressure = parseBool(val) orelse return p.warn("{s}: expected true or false", .{key});
        return;
    }
    unknownKey(p, key);
}

fn keysLine(comptime I: type, p: *Parser, key: []const u8, val: []const u8, list: *std.ArrayList(UserBinding(I)), set: *std.EnumSet(I), single: bool) void {
    const id = keymap.parseId(I, key) orelse return p.warn("unknown action \"{s}\"", .{key});
    if (set.contains(id)) p.warn("{s} is set twice; the last line wins", .{key});
    // A later line for the same action replaces the earlier one.
    var i: usize = 0;
    while (i < list.items.len) {
        if (list.items[i].id == id) _ = list.orderedRemove(i) else i += 1;
    }
    var it = std.mem.tokenizeAny(u8, val, " \t");
    var good = it.peek() == null;
    while (it.next()) |tok| {
        const seq = keymap.parseSeq(tok) catch |e| {
            p.warn("{s}: cannot read \"{s}\" ({s})", .{ key, tok, switch (e) {
                error.Empty => "empty",
                error.BadKey => "unknown key; Alt is not supported",
                error.TooLong => "at most 4 keys",
            } });
            continue;
        };
        if (single and seq.len != 1) {
            p.warn("{s}: \"{s}\" must be a single key", .{ key, tok });
            continue;
        }
        const k0 = seq.keys[0];
        if (!single and k0.special == .none and !k0.ctrl and k0.char >= '1' and k0.char <= '9') {
            p.warn("{s}: \"{s}\" starts with a digit, which types a count", .{ key, tok });
            continue;
        }
        list.append(p.arena, .{ .seq = seq, .id = id, .line = p.line }) catch return;
        good = true;
    }
    // Keep the default keys when none of the given ones can be used.
    if (good) set.insert(id);
}

/// Merge the user's bindings into the defaults: an action given in the
/// file loses its default keys, and a default key that the file binds
/// to another action moves to that action.
fn merge(comptime I: type, p: *Parser, defaults: []const keymap.Binding(I), user: []const UserBinding(I), set: std.EnumSet(I)) []const keymap.Binding(I) {
    var out: std.ArrayList(keymap.Binding(I)) = .empty;
    for (user, 0..) |u, i| {
        var dup = false;
        for (user[0..i]) |o| {
            if (!o.seq.eql(u.seq)) continue;
            dup = true;
            if (o.id != u.id) {
                var b1: [32]u8 = undefined;
                var b2: [32]u8 = undefined;
                var b3: [48]u8 = undefined;
                const saved = p.line;
                p.line = u.line;
                p.warn("{s} is bound to both {s} and {s}; {s} wins", .{ keymap.formatSeq(u.seq, .vim, &b3), keymap.idName(o.id, &b1), keymap.idName(u.id, &b2), keymap.idName(o.id, &b1) });
                p.line = saved;
            }
        }
        if (!dup) out.append(p.arena, .{ .seq = u.seq, .id = u.id }) catch return defaults;
    }
    const n_user = out.items.len;
    for (defaults) |d| {
        if (set.contains(d.id)) continue;
        var taken = false;
        for (out.items[0..n_user]) |u| if (u.seq.eql(d.seq)) {
            taken = true;
        };
        if (!taken) out.append(p.arena, d) catch return defaults;
    }
    // A key sequence that starts another one hides it.
    for (user) |u| {
        for (out.items) |o| {
            if (!u.seq.prefixOf(o.seq) and !o.seq.prefixOf(u.seq)) continue;
            var b1: [48]u8 = undefined;
            var b2: [48]u8 = undefined;
            var n1: [32]u8 = undefined;
            var n2: [32]u8 = undefined;
            const short = if (u.seq.len < o.seq.len) u.seq else o.seq;
            const long = if (u.seq.len < o.seq.len) o.seq else u.seq;
            const sid = if (u.seq.len < o.seq.len) u.id else o.id;
            const lid = if (u.seq.len < o.seq.len) o.id else u.id;
            const saved = p.line;
            p.line = u.line;
            p.warn("{s} ({s}) hides {s} ({s})", .{ keymap.formatSeq(short, .vim, &b1), keymap.idName(sid, &n1), keymap.formatSeq(long, .vim, &b2), keymap.idName(lid, &n2) });
            p.line = saved;
        }
    }
    return out.items;
}

/// Parse a config file. The result owns its strings; deinit it.
pub fn parse(gpa: Allocator, src: []const u8) Allocator.Error!Loaded {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    var p: Parser = .{ .arena = arena.allocator() };
    var section: Section = .none;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        p.line += 1;
        const line = trim(raw);
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            if (line[line.len - 1] != ']') {
                p.warn("a section header needs a closing ]", .{});
                section = .unknown;
                continue;
            }
            section = parseEnum(Section, line[1 .. line.len - 1]) orelse .unknown;
            if (section == .unknown or section == .none) {
                p.warn("unknown section {s}", .{line});
                section = .unknown;
            }
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
            p.warn("expected key = value", .{});
            continue;
        };
        const key = trim(line[0..eq]);
        const val = trim(line[eq + 1 ..]);
        if (key.len == 0) {
            p.warn("expected key = value", .{});
            continue;
        }
        var kbuf: [64]u8 = undefined;
        if (key.len > kbuf.len) {
            unknownKey(&p, key);
            continue;
        }
        // Accept both "page-gap" and "page_gap".
        for (key, kbuf[0..key.len]) |ch, *o| o.* = if (ch == '_') '-' else std.ascii.toLower(ch);
        const k = kbuf[0..key.len];
        switch (section) {
            .none => p.warn("\"{s}\" is outside a section; add [view] or another section above it", .{key}),
            .unknown => {},
            .view => view(&p, k, val),
            .colors => colors(&p, k, val),
            .night => night(&p, k, val),
            .annotations => annots(&p, k, val),
            .text => textSection(&p, k, val),
            .keys => keysLine(keymap.Id, &p, k, val, &p.normal, &p.normal_set, false),
            .draw => drawSection(&p, k, val),
            .visual_keys => keysLine(keymap.VisualId, &p, k, val, &p.visual, &p.visual_set, true),
            .draw_keys => keysLine(keymap.DrawId, &p, k, val, &p.draws, &p.draw_set, true),
        }
    }
    p.line = 0;
    if (p.normal.items.len > 0 or p.normal_set.count() > 0) p.cfg.normal_keys = merge(keymap.Id, &p, keymap.default_normal, p.normal.items, p.normal_set);
    if (p.visual.items.len > 0 or p.visual_set.count() > 0) p.cfg.visual_keys = merge(keymap.VisualId, &p, keymap.default_visual, p.visual.items, p.visual_set);
    if (p.draws.items.len > 0 or p.draw_set.count() > 0) p.cfg.draw_keys = merge(keymap.DrawId, &p, keymap.default_draw, p.draws.items, p.draw_set);
    return .{ .arena = arena, .config = p.cfg, .diags = p.diags.items };
}

fn hex(c: u32, buf: *[7]u8) []const u8 {
    return std.fmt.bufPrint(buf, "#{x:0>6}", .{c}) catch unreachable;
}

fn writePaint(w: *std.Io.Writer, p: Paint) !void {
    var b: [7]u8 = undefined;
    if (p.accent) try w.print("accent {d}", .{p.alpha}) else try w.print("{s} {d}", .{ hex(p.rgb, &b), p.alpha });
}

/// A config file that lists every setting with its default, commented out.
pub fn template(gpa: Allocator) Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    writeTemplate(&aw.writer) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeTemplate(w: *std.Io.Writer) std.Io.Writer.Error!void {
    const d: Config = .{};
    var b: [7]u8 = undefined;
    try w.writeAll(
        \\# Folio configuration.
        \\#
        \\# Every setting below is commented out and shows its default. Remove
        \\# the leading "# " from a line to change it. Folio reloads this file
        \\# when you save it. Colors are written #rrggbb.
        \\
        \\[view]
        \\# system, light or dark
        \\
    );
    try w.print("# theme = {s}\n", .{@tagName(d.theme)});
    try w.writeAll("# How documents open the first time: width, page or none (use zoom).\n");
    try w.print("# fit = {s}\n# zoom = {d}\n", .{ @tagName(d.fit), d.zoom });
    try w.print("# smooth-scroll = {s}\n", .{if (d.smooth_scroll) "true" else "false"});
    try w.writeAll("# Pixels per j/k press or wheel notch, and percent per zoom step.\n");
    try w.print("# scroll-step = {d}\n# zoom-step = {d}\n", .{ d.scroll_step, d.zoom_step });
    try w.writeAll("# Space between pages and around the document, in pixels at 100%.\n");
    try w.print("# page-gap = {d}\n# margin = {d}\n", .{ d.page_gap, d.margin });
    try w.writeAll("# Width of the page thumbnails in the overview (O), in pixels.\n");
    try w.print("# thumbnail-size = {d}\n", .{d.thumbnail_size});
    try w.writeAll("# With auto, the tabs take the place of the window title when there\n# are two or more tabs (never keeps them in a bar below the header).\n");
    try w.print("# tabs-in-header = {s}\n", .{@tagName(d.tabs_in_header)});
    try w.writeAll("# Characters used for the word labels of v, c and T.\n");
    try w.print("# hint-chars = {s}\n", .{d.hint_chars});

    try w.writeAll("\n[colors]\n# Behind the pages.\n");
    try w.print("# background-light = {s}\n", .{hex(d.background_light, &b)});
    try w.print("# background-dark = {s}\n", .{hex(d.background_dark, &b)});
    try w.writeAll("# Fills: \"accent\" (the desktop accent color) or a color, then an opacity.\n");
    inline for (.{ .{ "search", d.search }, .{ "search-current", d.search_current }, .{ "selection", d.selection }, .{ "hints", d.hints } }) |e| {
        try w.print("# {s} = ", .{e[0]});
        try writePaint(w, e[1]);
        try w.writeAll("\n");
    }
    try w.print("# hint-text = {s}\n", .{hex(d.hint_text, &b)});

    try w.writeAll("\n[night]\n# Night mode at start: remember (the last state), on or off.\n");
    try w.print("# start = {s}\n", .{@tagName(d.night)});
    try w.writeAll("# Night mode maps white paper to paper and black text to ink.\n");
    try w.print("# paper = {s}\n", .{hex(d.night_paper, &b)});
    try w.print("# ink = {s}\n", .{hex(d.night_ink, &b)});
    try w.print("# highlight-opacity = {d}\n", .{d.night_highlight_opacity});

    try w.writeAll(
        \\
        \\[annotations]
        \\# The six colors of keys 1-6: a name, the highlight color, then
        \\# optionally the color of underlines, notes and ink, and the color of
        \\# text in text boxes. Left out colors are darker shades of the first.
        \\
    );
    for (d.palette, 0..) |col, i| {
        var b2: [7]u8 = undefined;
        var b3: [7]u8 = undefined;
        try w.print("# color-{d} = {s} {s} {s} {s}\n", .{ i + 1, col.name, hex(col.light, &b), hex(col.strong, &b2), hex(col.dark, &b3) });
    }
    try w.writeAll("# The color selected at start: a number or a name.\n");
    try w.print("# default-color = {d}\n", .{d.default_color + 1});
    try w.print("# highlight-opacity = {d}\n", .{d.highlight_opacity});

    try w.writeAll("\n[text]\n# New text boxes. font: a family name, or system for the interface font.\n");
    try w.writeAll("# font = system\n");
    try w.print("# size = {d}\n", .{d.text_size});
    try w.writeAll("# color: black, a palette color name or #rrggbb.\n# color = black\n");
    try w.writeAll("# box: none, filled or bordered.\n# box = none\n");

    try w.writeAll("\n[draw]\n# Freehand drawing and shapes (D). Widths are in points.\n");
    try w.print("# pen-width = {d}\n# marker-width = {d}\n", .{ d.pen_width, d.marker_width });
    try w.writeAll("# Passes of smoothing for freehand strokes, 0 to 6.\n");
    try w.print("# smoothing = {d}\n", .{d.smoothing});
    try w.writeAll("# Vary the width of freehand strokes with tablet pen pressure.\n");
    try w.print("# pressure = {s}\n", .{if (d.pressure) "true" else "false"});

    try w.writeAll(
        \\
        \\[keys]
        \\# Each line gives an action its keys, separated by spaces. Giving an
        \\# action replaces all its default keys; leave the value empty to unbind
        \\# it, and give a key to another action to move it there. Key notation:
        \\# letters as typed (G is Shift-g), <C-x> for Ctrl, <S-x> for Shift and
        \\# names such as <Space> <Tab> <CR> <Esc> <BS> <Del> <Up> <Down> <Left>
        \\# <Right> <PageUp> <PageDown> <Home> <End> <F1>-<F12> <lt> <gt> <bar>.
        \\# Several keys in a row make a sequence, like gg or <C-w>v.
        \\
    );
    for (std.meta.tags(keymap.Id)) |id| {
        var nb: [32]u8 = undefined;
        try w.print("# {s} = {s}\n", .{ keymap.idName(id, &nb), keymap.defaultKeys(id) });
    }
    try w.writeAll("\n[visual-keys]\n# Single keys of visual mode (v), in the same notation.\n");
    for (std.meta.tags(keymap.VisualId)) |id| {
        var nb: [32]u8 = undefined;
        try w.print("# {s} = {s}\n", .{ keymap.idName(id, &nb), keymap.defaultVisualKeys(id) });
    }
    try w.writeAll("\n[draw-keys]\n# Single keys of draw mode (D). Other keys keep their normal meaning.\n");
    for (std.meta.tags(keymap.DrawId)) |id| {
        var nb: [32]u8 = undefined;
        try w.print("# {s} = {s}\n", .{ keymap.idName(id, &nb), keymap.defaultDrawKeys(id) });
    }
}

const testing = std.testing;

fn expectSameBindings(comptime I: type, a: []const keymap.Binding(I), b: []const keymap.Binding(I)) !void {
    try testing.expectEqual(a.len, b.len);
    outer: for (a) |x| {
        for (b) |y| if (x.id == y.id and x.seq.eql(y.seq)) continue :outer;
        return error.TestExpectedEqual;
    }
}

test "the template parses back to the defaults" {
    const t = try template(testing.allocator);
    defer testing.allocator.free(t);
    // Uncomment every setting line.
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(testing.allocator);
    var it = std.mem.splitScalar(u8, t, '\n');
    while (it.next()) |line| {
        const body = if (std.mem.startsWith(u8, line, "# ") and std.mem.indexOfScalar(u8, line, '=') != null) line[2..] else line;
        try src.appendSlice(testing.allocator, body);
        try src.append(testing.allocator, '\n');
    }
    var l = try parse(testing.allocator, src.items);
    defer l.deinit();
    for (l.diags) |d| std.debug.print("line {d}: {s}\n", .{ d.line, d.msg });
    try testing.expectEqual(@as(usize, 0), l.diags.len);
    const d: Config = .{};
    const cfg = l.config;
    try testing.expectEqual(d.fit, cfg.fit);
    try testing.expectEqual(d.night_paper, cfg.night_paper);
    try testing.expectEqual(d.search, cfg.search);
    try testing.expectEqual(d.selection, cfg.selection);
    try testing.expectEqualStrings(d.hint_chars, cfg.hint_chars);
    for (d.palette, cfg.palette) |x, y| {
        try testing.expectEqualStrings(x.name, y.name);
        try testing.expectEqual(x.dark, y.dark);
    }
    try testing.expectEqual(d.text_color, cfg.text_color);
    try expectSameBindings(keymap.Id, keymap.default_normal, cfg.normal_keys);
    try expectSameBindings(keymap.VisualId, keymap.default_visual, cfg.visual_keys);
    try expectSameBindings(keymap.DrawId, keymap.default_draw, cfg.draw_keys);
}

test "settings, errors and key bindings" {
    const src =
        \\# comment
        \\[view]
        \\fit = page
        \\zoom = 125%
        \\page_gap = 30
        \\scroll-step = huge
        \\[colors]
        \\background-dark = #000
        \\selection = #ff0000 0.5
        \\search = accent
        \\[night]
        \\paper = #1b1b1b
        \\start = on
        \\[annotations]
        \\color-1 = teal #96f2d7
        \\default-color = teal
        \\[text]
        \\color = blue
        \\box = bordered
        \\[keys]
        \\scroll-down = n <Down>
        \\first-page = <Home>
        \\redo = U
        \\undo = 5u
        \\nonsense = x
        \\[visual-keys]
        \\copy = yy
        \\[bogus]
        \\x = 1
    ;
    var l = try parse(testing.allocator, src);
    defer l.deinit();
    const cfg = l.config;
    try testing.expectEqual(layout.Fit.page, cfg.fit);
    try testing.expectEqual(@as(f64, 125), cfg.zoom);
    try testing.expectEqual(@as(f64, 30), cfg.page_gap);
    try testing.expectEqual(@as(f64, 64), cfg.scroll_step);
    try testing.expectEqual(@as(u32, 0), cfg.background_dark);
    try testing.expectEqual(Paint{ .rgb = 0xff0000, .alpha = 0.5 }, cfg.selection);
    try testing.expect(cfg.search.accent);
    try testing.expectEqual(@as(f64, 0.38), cfg.search.alpha);
    try testing.expectEqual(@as(u32, 0x1b1b1b), cfg.night_paper);
    try testing.expectEqual(NightStart.on, cfg.night);
    try testing.expectEqualStrings("teal", cfg.palette[0].name);
    try testing.expectEqual(@as(u32, 0x96f2d7), cfg.palette[0].light);
    try testing.expectEqual(@as(usize, 0), cfg.default_color);
    try testing.expectEqual(annotations.default_palette[2].dark, cfg.text_color);
    try testing.expectEqual(annotations.Box.border, cfg.text_box);

    // scroll-step, undo, nonsense, copy, [bogus]; plus n hiding nothing.
    var lines: [8]usize = undefined;
    for (l.diags, 0..) |d, i| if (i < lines.len) {
        lines[i] = d.line;
    };
    try testing.expectEqual(@as(usize, 5), l.diags.len);
    try testing.expectEqualSlices(usize, &.{ 6, 24, 25, 27, 28 }, lines[0..5]);

    const old_n = keymap.normal_bindings;
    const old_v = keymap.visual_bindings;
    defer {
        keymap.normal_bindings = old_n;
        keymap.visual_bindings = old_v;
    }
    keymap.normal_bindings = cfg.normal_keys;
    keymap.visual_bindings = cfg.visual_keys;
    var km: keymap.Keymap = .{};
    // n moved from search-next to scroll-down; N still finds backwards.
    try testing.expectEqual(keymap.Action{ .scroll_down = 1 }, km.feed(.{ .char = 'n' }).?);
    try testing.expectEqual(keymap.Action{ .search_prev = 1 }, km.feed(.{ .char = 'N', .shift = true }).?);
    // j lost its binding; gg is gone, G still works.
    try testing.expectEqual(@as(?keymap.Action, null), km.feed(.{ .char = 'j' }));
    try testing.expectEqual(@as(?keymap.Action, null), km.feed(.{ .char = 'g' }));
    try testing.expectEqual(@as(?keymap.Action, null), km.feed(.{ .char = 'g' }));
    try testing.expectEqual(keymap.Action.last_page, km.feed(.{ .char = 'G', .shift = true }).?);
    try testing.expectEqual(keymap.Action{ .redo = 1 }, km.feed(.{ .char = 'U', .shift = true }).?);
    // Ctrl-r stays redo only when redo is not set: here it is unbound.
    try testing.expectEqual(@as(?keymap.Action, null), km.feed(.{ .char = 'r', .ctrl = true }));
    try testing.expectEqual(keymap.VisualAction.copy, keymap.visualKey(.{ .char = 'y' }).?);
}

test "colors and paints" {
    try testing.expectEqual(@as(?u32, 0xaabbcc), parseColor("#abc"));
    try testing.expectEqual(@as(?u32, 0x1e1e21), parseColor(" 1e1e21 "));
    try testing.expectEqual(@as(?u32, null), parseColor("#12345"));
    try testing.expectEqual(@as(?Paint, null), parsePaint("accent 2", .{}));
    try testing.expectEqual(Paint{ .accent = true, .alpha = 0.5 }, parsePaint("accent 50%", .{}).?);
}
