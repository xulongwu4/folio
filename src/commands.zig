//! Parser for the ":" command bar.
const std = @import("std");
const annotations = @import("annotations.zig");

pub const Theme = enum { system, light, dark };

/// Where the tab bar goes: under the header bar, or in it when there are
/// two or more tabs.
pub const TabsHeader = enum { never, auto };

pub const ConfigAction = enum { edit, reload };

pub const Command = union(enum) {
    none,
    goto: u32,
    /// Zoom in percent.
    zoom: f64,
    fit_width,
    fit_page,
    find: []const u8,
    open: ?[]const u8,
    reload,
    outline,
    recolor,
    theme: Theme,
    fullscreen,
    help,
    quit,
    /// Save annotations into the PDF, or into a copy at the given path.
    write: ?[]const u8,
    annotations,
    /// Page thumbnails in the sidebar.
    pages,
    /// Page thumbnails over the whole pane.
    overview,
    /// Bookmark the place in view, or rename its bookmark; the title may be empty.
    bookmark: []const u8,
    /// Bookmarks in the sidebar.
    bookmarks,
    /// Remove the bookmark of the place in view.
    delbookmark,
    /// Palette index.
    color: u8,
    /// Font family for text boxes; null shows the current one.
    font: ?[]const u8,
    draw,
    /// Put the tab bar in the header bar when there are two or more tabs;
    /// null toggles.
    tabsheader: ?TabsHeader,
    /// Open a new tab with the file at the path, or an empty tab.
    tabnew: ?[]const u8,
    /// Split the pane one above the other; the new pane shows the path or the same document.
    split: ?[]const u8,
    /// Split the pane side by side.
    vsplit: ?[]const u8,
    /// Close the focused pane.
    close,
    /// Close all other panes of the tab.
    only,
    tabclose,
    /// Close the window.
    quitall,
    /// Open the config file in the default editor (creating it), or reload it.
    config: ConfigAction,
    /// Known command with bad arguments; the payload is its usage text.
    usage: []const u8,
    unknown: []const u8,
};

pub const Spec = struct { name: []const u8, usage: []const u8 };

pub const specs = [_]Spec{
    .{ .name = "goto", .usage = "goto <page>" },
    .{ .name = "zoom", .usage = "zoom <percent>" },
    .{ .name = "fit", .usage = "fit width|page" },
    .{ .name = "find", .usage = "find <text>" },
    .{ .name = "open", .usage = "open [path]" },
    .{ .name = "reload", .usage = "reload" },
    .{ .name = "outline", .usage = "outline" },
    .{ .name = "recolor", .usage = "recolor" },
    .{ .name = "theme", .usage = "theme light|dark|system" },
    .{ .name = "fullscreen", .usage = "fullscreen" },
    .{ .name = "help", .usage = "help" },
    .{ .name = "quit", .usage = "quit" },
    .{ .name = "write", .usage = "write [path]" },
    .{ .name = "annotations", .usage = "annotations" },
    .{ .name = "pages", .usage = "pages" },
    .{ .name = "overview", .usage = "overview" },
    .{ .name = "bookmark", .usage = "bookmark [title]" },
    .{ .name = "bookmarks", .usage = "bookmarks" },
    .{ .name = "delbookmark", .usage = "delbookmark" },
    .{ .name = "color", .usage = "color yellow|green|blue|pink|orange|purple" },
    .{ .name = "font", .usage = "font [family|system|sans|serif|monospace]" },
    .{ .name = "draw", .usage = "draw" },
    .{ .name = "tabnew", .usage = "tabnew [path]" },
    .{ .name = "tabsheader", .usage = "tabsheader [auto|never]" },
    .{ .name = "tabclose", .usage = "tabclose" },
    .{ .name = "split", .usage = "split [path]" },
    .{ .name = "vsplit", .usage = "vsplit [path]" },
    .{ .name = "close", .usage = "close" },
    .{ .name = "only", .usage = "only" },
    .{ .name = "quitall", .usage = "quitall" },
    .{ .name = "config", .usage = "config [edit|reload]" },
};

const aliases = [_][2][]const u8{
    .{ "q", "quit" },
    .{ "page", "goto" },
    .{ "toc", "outline" },
    .{ "invert", "recolor" },
    .{ "w", "write" },
    .{ "colour", "color" },
    .{ "o", "open" },
    .{ "e", "open" },
    .{ "tabe", "tabnew" },
    .{ "tabedit", "tabnew" },
    .{ "tabc", "tabclose" },
    .{ "sp", "split" },
    .{ "vs", "vsplit" },
    .{ "clo", "close" },
    .{ "on", "only" },
    .{ "qa", "quitall" },
    .{ "bm", "bookmark" },
    .{ "delbm", "delbookmark" },
};

const eql = std.mem.eql;
const startsWith = std.mem.startsWith;

/// Resolve a command word: exact name, alias, or unique prefix.
pub fn resolve(word: []const u8) ?*const Spec {
    if (word.len == 0) return null;
    for (&specs) |*s| if (eql(u8, s.name, word)) return s;
    for (aliases) |a| if (eql(u8, a[0], word)) return resolve(a[1]);
    var found: ?*const Spec = null;
    for (&specs) |*s| if (startsWith(u8, s.name, word)) {
        if (found != null) return null;
        found = s;
    };
    return found;
}

pub fn parse(line: []const u8) Command {
    const text = std.mem.trim(u8, line, " \t");
    if (text.len == 0) return .none;
    const split = std.mem.indexOfScalar(u8, text, ' ') orelse text.len;
    const word = text[0..split];
    const arg = std.mem.trim(u8, text[split..], " \t");
    if (std.fmt.parseInt(u32, word, 10)) |n| return .{ .goto = n } else |_| {}

    const spec = resolve(word) orelse return .{ .unknown = word };
    const name = spec.name;
    const usage: Command = .{ .usage = spec.usage };
    if (eql(u8, name, "goto")) {
        return .{ .goto = std.fmt.parseInt(u32, arg, 10) catch return usage };
    }
    if (eql(u8, name, "zoom")) {
        const pct = std.fmt.parseFloat(f64, std.mem.trim(u8, arg, "% ")) catch return usage;
        if (!(pct > 0)) return usage;
        return .{ .zoom = pct };
    }
    if (eql(u8, name, "fit")) {
        if (arg.len > 0 and startsWith(u8, "width", arg)) return .fit_width;
        if (arg.len > 0 and startsWith(u8, "page", arg)) return .fit_page;
        return usage;
    }
    if (eql(u8, name, "find")) return if (arg.len > 0) .{ .find = arg } else usage;
    if (eql(u8, name, "open")) return .{ .open = if (arg.len > 0) arg else null };
    if (eql(u8, name, "theme")) {
        return .{ .theme = std.meta.stringToEnum(Theme, arg) orelse return usage };
    }
    if (eql(u8, name, "reload")) return .reload;
    if (eql(u8, name, "outline")) return .outline;
    if (eql(u8, name, "recolor")) return .recolor;
    if (eql(u8, name, "fullscreen")) return .fullscreen;
    if (eql(u8, name, "help")) return .help;
    if (eql(u8, name, "quit")) return .quit;
    if (eql(u8, name, "write")) return .{ .write = if (arg.len > 0) arg else null };
    if (eql(u8, name, "annotations")) return .annotations;
    if (eql(u8, name, "pages")) return .pages;
    if (eql(u8, name, "overview")) return .overview;
    if (eql(u8, name, "bookmark")) return .{ .bookmark = arg };
    if (eql(u8, name, "bookmarks")) return .bookmarks;
    if (eql(u8, name, "delbookmark")) return .delbookmark;
    if (eql(u8, name, "color")) return .{ .color = @intCast(annotations.colorIndex(arg) orelse return usage) };
    if (eql(u8, name, "font")) return .{ .font = if (arg.len > 0) arg else null };
    if (eql(u8, name, "draw")) return .draw;
    if (eql(u8, name, "tabsheader")) {
        if (arg.len == 0) return .{ .tabsheader = null };
        return .{ .tabsheader = std.meta.stringToEnum(TabsHeader, arg) orelse return usage };
    }
    const path: ?[]const u8 = if (arg.len > 0) arg else null;
    if (eql(u8, name, "tabnew")) return .{ .tabnew = path };
    if (eql(u8, name, "split")) return .{ .split = path };
    if (eql(u8, name, "vsplit")) return .{ .vsplit = path };
    if (eql(u8, name, "tabclose")) return .tabclose;
    if (eql(u8, name, "close")) return .close;
    if (eql(u8, name, "only")) return .only;
    if (eql(u8, name, "quitall")) return .quitall;
    if (eql(u8, name, "config")) {
        if (arg.len == 0) return .{ .config = .edit };
        return .{ .config = std.meta.stringToEnum(ConfigAction, arg) orelse return usage };
    }
    unreachable;
}

/// Tab completion of the command word; null unless exactly one command matches.
pub fn complete(input: []const u8) ?[]const u8 {
    const word = std.mem.trimStart(u8, input, " ");
    if (word.len == 0 or std.mem.indexOfScalar(u8, word, ' ') != null) return null;
    var found: ?[]const u8 = null;
    for (specs) |s| if (startsWith(u8, s.name, word)) {
        if (found != null) return null;
        found = s.name;
    };
    return found;
}

/// One-line help for the current input: usages of all matching commands.
pub fn hint(input: []const u8, buf: []u8) [:0]const u8 {
    const text = std.mem.trimStart(u8, input, " ");
    const word = text[0 .. std.mem.indexOfScalar(u8, text, ' ') orelse text.len];
    var len: usize = 0;
    if (word.len > 0 and std.fmt.parseInt(u32, word, 10) != error.InvalidCharacter) {
        len = append(buf, len, "Enter to go to that page");
    } else {
        const exact = if (word.len > 0) resolve(word) else null;
        for (&specs) |*s| {
            const match = if (text.len > word.len) exact == s else startsWith(u8, s.name, word) or exact == s;
            if (!match) continue;
            if (len > 0) len = append(buf, len, "   ·   ");
            len = append(buf, len, s.usage);
        }
        if (len == 0) len = append(buf, len, "No matching command");
    }
    buf[len] = 0;
    return buf[0..len :0];
}

fn append(buf: []u8, len: usize, s: []const u8) usize {
    const n = @min(s.len, buf.len - 1 - len);
    @memcpy(buf[len..][0..n], s[0..n]);
    return len + n;
}

const testing = std.testing;

test "page numbers and goto" {
    try testing.expectEqual(Command{ .goto = 12 }, parse(" 12 "));
    try testing.expectEqual(Command{ .goto = 7 }, parse("goto 7"));
    try testing.expectEqualStrings("goto <page>", parse("goto x").usage);
    try testing.expectEqual(Command.none, parse("   "));
}

test "zoom, fit and prefixes" {
    try testing.expectEqual(Command{ .zoom = 150 }, parse("zoom 150%"));
    try testing.expectEqual(Command{ .zoom = 80 }, parse("zo 80"));
    try testing.expectEqual(Command.fit_page, parse("fit page"));
    try testing.expectEqual(Command.fit_width, parse("fit w"));
    try testing.expectEqualStrings("zoom <percent>", parse("zoom -3").usage);
    try testing.expectEqualStrings("f", parse("f").unknown); // ambiguous
    try testing.expectEqual(Command.quit, parse("q"));
    try testing.expectEqual(Command{ .theme = .dark }, parse("theme dark"));
    try testing.expectEqualStrings("hello world", parse("find hello world").find);
    try testing.expectEqual(@as(?[]const u8, null), parse("open").open);
}

test "completion and hints" {
    try testing.expectEqualStrings("fullscreen", complete("fu").?);
    try testing.expectEqual(@as(?[]const u8, null), complete("f"));
    try testing.expectEqual(@as(?[]const u8, null), complete("zoom 1"));
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("fit width|page   ·   find <text>   ·   fullscreen   ·   font [family|system|sans|serif|monospace]", hint("f", &buf));
    try testing.expectEqualStrings("zoom <percent>", hint("zoom 12", &buf));
    try testing.expectEqualStrings("No matching command", hint("xyz", &buf));
}

test "annotation commands" {
    try std.testing.expectEqual(@as(?[]const u8, null), parse("w").write);
    try std.testing.expectEqualStrings("copy.pdf", parse("write copy.pdf").write.?);
    try std.testing.expectEqual(Command{ .color = 2 }, parse("color blue"));
    try std.testing.expectEqual(Command.annotations, parse("ann"));
    try std.testing.expectEqual(Command.draw, parse("dr"));
    try std.testing.expectEqual(Command.pages, parse("pages"));
    try std.testing.expectEqual(Command{ .tabsheader = null }, parse("tabsheader"));
    try std.testing.expectEqual(Command{ .tabsheader = .auto }, parse("tabsh auto"));
    try std.testing.expectEqual(Command{ .usage = "tabsheader [auto|never]" }, parse("tabsheader sometimes"));
    try std.testing.expectEqual(Command.overview, parse("ov"));
    try std.testing.expectEqualStrings("Google Sans Text", parse("font Google Sans Text").font.?);
    try std.testing.expectEqual(@as(?[]const u8, null), parse("fo").font);
}

test "tab and pane commands" {
    try std.testing.expectEqualStrings("b.pdf", parse("tabnew b.pdf").tabnew.?);
    try std.testing.expectEqual(@as(?[]const u8, null), parse("tabe").tabnew);
    try std.testing.expectEqual(@as(?[]const u8, null), parse("vs").vsplit);
    try std.testing.expectEqualStrings("~/x.pdf", parse("sp ~/x.pdf").split.?);
    try std.testing.expectEqual(Command.only, parse("on"));
    try std.testing.expectEqual(Command.close, parse("clo"));
    try std.testing.expectEqual(Command.quitall, parse("qa"));
    try std.testing.expectEqual(@as(?[]const u8, null), parse("o").open);
}

test "bookmark commands" {
    try testing.expectEqualStrings("", parse("bookmark").bookmark);
    try testing.expectEqualStrings("Chapter 3: proofs", parse("bookmark  Chapter 3: proofs ").bookmark);
    try testing.expectEqualStrings("x", parse("bm x").bookmark);
    try testing.expectEqual(Command.bookmarks, parse("bookmarks"));
    try testing.expectEqual(Command.delbookmark, parse("delb"));
    try testing.expectEqual(Command.delbookmark, parse("delbm"));
    try testing.expectEqualStrings("book", parse("book").unknown); // ambiguous
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("bookmark [title]   ·   bookmarks", hint("bookm", &buf));
    try testing.expectEqualStrings("bookmark [title]", hint("bookmark Intro", &buf));
}

test "config command" {
    try std.testing.expectEqual(Command{ .config = .edit }, parse("config"));
    try std.testing.expectEqual(Command{ .config = .reload }, parse("conf reload"));
    try std.testing.expectEqualStrings("config [edit|reload]", parse("config x").usage);
}
