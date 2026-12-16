//! Application, windows, tabs and panes. A window holds tabs; each tab
//! holds a tree of panes (GtkPaned); each pane shows one book (document
//! plus annotations and bookmarks), which panes showing the same file share.
const std = @import("std");
const c = @import("c");
const gtk = @import("gtk.zig");
const layout = @import("layout.zig");
const keymap = @import("keymap.zig");
const commands = @import("commands.zig");
const document = @import("document.zig");
const viewer_mod = @import("viewer.zig");
const Viewer = viewer_mod.Viewer;
const annotations = @import("annotations.zig");
const bookmarks = @import("bookmarks.zig");
const freetext = @import("freetext.zig");
const Book = @import("book.zig").Book;
const Session = @import("session.zig").Session;
const config = @import("config.zig");
const text_mod = @import("text.zig");
const Thumbs = @import("thumbs.zig").Thumbs;

const gpa = std.heap.c_allocator;
const css = @embedFile("style.css");
const version = "0.3.0";

var session: Session = undefined;
/// Every window.
var readers: std.ArrayList(*Reader) = .empty;
/// Every pane of every window.
var panes: std.ArrayList(*Pane) = .empty;
/// Increases on each pane activation; orders panes by recent use.
var focus_clock: u64 = 0;
/// Where the tab bar goes; set from the config and by :tabsheader.
var tabs_header: commands.TabsHeader = .never;

pub fn run(argc: c_int, argv: [*c][*c]u8) u8 {
    session = Session.load();
    defer session.deinit();
    const app = c.adw_application_new("dev.folio.Reader", c.G_APPLICATION_HANDLES_OPEN);
    defer c.g_object_unref(app);
    gtk.connect(app, "startup", &onStartup, null);
    gtk.connect(app, "activate", &onActivate, null);
    gtk.connect(app, "open", &onOpen, null);
    const status = c.g_application_run(@ptrCast(@alignCast(app)), argc, argv);
    session.save();
    return @intCast(status);
}

fn onStartup(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const provider = c.gtk_css_provider_new();
    c.gtk_css_provider_load_from_string(provider, css);
    c.gtk_style_context_add_provider_for_display(c.gdk_display_get_default(), @ptrCast(@alignCast(provider)), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    c.g_object_unref(provider);
    swatch_css = c.gtk_css_provider_new();
    c.gtk_style_context_add_provider_for_display(c.gdk_display_get_default(), @ptrCast(@alignCast(swatch_css)), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    const sm = c.adw_style_manager_get_default();
    gtk.connect(sm, "notify::dark", &onStyleChanged, null);
    gtk.connect(sm, "notify::accent-color-rgba", &onStyleChanged, null);
    if (c.g_getenv("FOLIO_CONFIG")) |env| {
        config_path = c.g_strdup(env);
    } else {
        config_path = c.g_build_filename(c.g_get_user_config_dir(), "folio", "config.ini", @as(?*anyopaque, null));
    }
    loadConfig(true);
    watchConfig();
}

// ----- config file -----

var config_path: [*c]u8 = null;
var config_loaded: ?config.Loaded = null;
var config_monitor: ?*c.GFileMonitor = null;
var config_timeout: c_uint = 0;
var swatch_css: ?*c.GtkCssProvider = null;
/// A config problem to show in the first window, when none was open yet.
var config_notice: [320]u8 = undefined;
var config_notice_len: usize = 0;

fn configName() []const u8 {
    return std.fs.path.basename(gtk.cstr(config_path));
}

/// Read the config file, or the defaults when it does not exist, and
/// apply it to everything.
fn loadConfig(initial: bool) void {
    var contents: [*c]u8 = null;
    var len: c.gsize = 0;
    const src: []const u8 = if (c.g_file_get_contents(config_path, &contents, &len, null) != 0) contents[0..len] else "";
    defer if (contents != null) c.g_free(contents);
    const loaded = config.parse(gpa, src) catch return;
    const old = config.current;
    config.current = loaded.config;
    applyConfig(old, initial);
    if (config_loaded) |*l| l.deinit();
    config_loaded = loaded;
    reportConfig(loaded.diags);
}

fn reportConfig(diags: []const config.Diag) void {
    config_notice_len = 0;
    for (diags) |d| std.log.warn("{s}:{d}: {s}", .{ gtk.cstr(config_path), d.line, d.msg });
    if (diags.len == 0) return;
    const d = diags[0];
    var w: std.Io.Writer = .fixed(&config_notice);
    w.print("{s}:{d}: {s}", .{ configName(), d.line, d.msg }) catch {};
    if (diags.len > 1) w.print("  (+{d} more)", .{diags.len - 1}) catch {};
    config_notice_len = w.end;
    if (readers.items.len == 0) return;
    for (readers.items) |r| r.toast("{s}", .{config_notice[0..config_notice_len]});
    config_notice_len = 0;
}

fn rgbBytes(v: u32) [3]u8 {
    return .{ @truncate(v >> 16), @truncate(v >> 8), @truncate(v) };
}

fn applyConfig(old: config.Config, initial: bool) void {
    const cur = &config.current;
    keymap.normal_bindings = cur.normal_keys;
    keymap.visual_bindings = cur.visual_keys;
    keymap.draw_bindings = cur.draw_keys;
    for (readers.items) |r| r.keys.reset();
    const relayout = initial or old.margin != cur.margin or old.page_gap != cur.page_gap;
    layout.margin = cur.margin;
    layout.gap = cur.page_gap;
    text_mod.hint_alphabet = cur.hint_chars;
    annotations.palette = cur.palette;
    document.night_paper = rgbBytes(cur.night_paper);
    document.night_ink = rgbBytes(cur.night_ink);
    updateSwatchCss();
    if (initial or old.theme != cur.theme) {
        c.adw_style_manager_set_color_scheme(c.adw_style_manager_get_default(), switch (cur.theme) {
            .system => c.ADW_COLOR_SCHEME_DEFAULT,
            .light => c.ADW_COLOR_SCHEME_FORCE_LIGHT,
            .dark => c.ADW_COLOR_SCHEME_FORCE_DARK,
        });
    }
    const text_changed = old.text_color != cur.text_color or old.text_size != cur.text_size or old.text_box != cur.text_box or !std.mem.eql(u8, old.text_font, cur.text_font);
    if (initial or text_changed) {
        ft_last.color = cur.text_color;
        ft_last.size = cur.text_size;
        ft_last.box = cur.text_box;
        ft_last.font = .{};
        if (cur.text_font.len > 0 and !matchFamily(cur.text_font, &ft_last.font)) ft_last.font.set(cur.text_font);
    }
    for (panes.items) |p| {
        p.viewer.refresh(relayout);
        p.syncPopovers();
        if (p.overview) |t| {
            if (old.thumbnail_size != cur.thumbnail_size) t.setSize(cur.thumbnail_size);
            t.refresh();
        }
    }
    for (readers.items) |r| r.thumbs.refresh();
    if (initial or old.tabs_in_header != cur.tabs_in_header) {
        tabs_header = cur.tabs_in_header;
        for (readers.items) |r| r.syncTabBar();
    }
}

/// Colors of the swatch buttons, between the highlight and the ink
/// color, and the sidebar background, which matches the page view.
fn updateSwatchCss() void {
    const provider = swatch_css orelse return;
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (annotations.palette, 0..) |col, i| {
        var mixed: u32 = 0;
        for (0..3) |k| {
            const sh: u5 = @intCast(16 - 8 * k);
            const a = (col.light >> sh) & 0xff;
            const b = (col.strong >> sh) & 0xff;
            mixed |= ((a + b) / 2) << sh;
        }
        w.print("button.swatch-{d} {{ background: #{x:0>6}; }}\n", .{ i, mixed }) catch {};
    }
    const bg = if (uiStyle().dark) config.current.background_dark else config.current.background_light;
    w.print(".side-content, .empty-page {{ background-color: #{x:0>6}; }}\n", .{bg}) catch {};
    w.writeByte(0) catch return;
    c.gtk_css_provider_load_from_string(provider, @ptrCast(w.buffered().ptr));
}

/// Watch the config file and reload it when it changes.
fn watchConfig() void {
    if (config_monitor) |m| {
        _ = c.g_file_monitor_cancel(m);
        c.g_object_unref(m);
        config_monitor = null;
    }
    const file = c.g_file_new_for_path(config_path);
    defer c.g_object_unref(file);
    config_monitor = c.g_file_monitor_file(file, c.G_FILE_MONITOR_WATCH_MOVES, null, null);
    if (config_monitor) |m| gtk.connect(m, "changed", &onConfigChanged, null);
}

fn onConfigChanged(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: c.GFileMonitorEvent, _: ?*anyopaque) callconv(.c) void {
    // Editors save in several steps; wait for the last one.
    if (config_timeout != 0) _ = c.g_source_remove(config_timeout);
    config_timeout = c.g_timeout_add(150, @ptrCast(&onConfigTimeout), null);
}

fn onConfigTimeout(_: ?*anyopaque) callconv(.c) c.gboolean {
    config_timeout = 0;
    loadConfig(false);
    return 0;
}

/// Night mode for new windows and panes.
fn nightStart() bool {
    return switch (config.current.night) {
        .remember => session.recolor(),
        .on => true,
        .off => false,
    };
}

/// The view of a document opened for the first time.
fn defaultView() layout.ViewState {
    return .{ .fit = config.current.fit, .scale = config.current.zoom / 100 * 96.0 / 72.0 };
}

fn onStyleChanged(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    updateSwatchCss();
    for (panes.items) |p| p.syncStyle();
    const st = uiStyle();
    for (readers.items) |r| r.thumbs.setStyle(st.dark, st.accent);
}

const UiStyle = struct { dark: bool, accent: [3]f64 };

/// Dark mode and the accent color of the desktop.
fn uiStyle() UiStyle {
    const sm = c.adw_style_manager_get_default();
    var accent: [3]f64 = .{ 0.21, 0.52, 0.89 };
    if (c.adw_style_manager_get_accent_color_rgba(sm)) |rgba| {
        accent = .{ rgba.*.red, rgba.*.green, rgba.*.blue };
        c.gdk_rgba_free(rgba);
    }
    return .{ .dark = c.adw_style_manager_get_dark(sm) != 0, .accent = accent };
}

fn onActivate(app: ?*c.GtkApplication, _: ?*anyopaque) callconv(.c) void {
    if (readers.items.len > 0) return c.gtk_window_present(readers.items[0].window);
    const r = Reader.create(app) catch return;
    _ = r.newTab();
    c.gtk_window_present(r.window);
}

/// Open files as tabs of the most recently used window.
fn onOpen(app: ?*c.GtkApplication, files: [*c]?*c.GFile, n: c_int, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    var target: ?*Reader = null;
    if (c.gtk_application_get_active_window(app)) |w| {
        for (readers.items) |r| if (r.window == w) {
            target = r;
        };
    }
    const r = target orelse blk: {
        const fresh = Reader.create(app) catch return;
        _ = fresh.newTab();
        break :blk fresh;
    };
    for (0..@intCast(n)) |i| r.openInTab(files[i].?);
    c.gtk_window_present(r.window);
}

const BarMode = enum { command, search };

/// What the note editor is editing.
const NoteTarget = union(enum) { none, annot: u64, new: viewer_mod.PagePoint };

/// What the inline text box editor is editing.
const FtTarget = NoteTarget;

/// Style of the last text box, used for the next new one.
var ft_last: struct {
    color: u32 = annotations.text_black,
    size: f64 = 12,
    box: annotations.Box = .none,
    font: freetext.FontName = .{},
} = .{};

/// Font family for the next new text box: the last one used, at first
/// the interface font.
fn lastFont() []const u8 {
    if (ft_last.font.len == 0) freetext.systemFamily(&ft_last.font);
    return ft_last.font.get();
}

fn setLast(a: annotations.Annot) void {
    ft_last.color = a.color;
    ft_last.size = a.font_size;
    ft_last.box = a.box;
    ft_last.font.set(freetext.family(a));
}

/// Fonts that Ctrl+F cycles through: the interface, document, serif and
/// monospace fonts, without repeats.
var font_ring: [4]freetext.FontName = undefined;
var font_ring_len: usize = 0;

fn fontRing() []const freetext.FontName {
    if (font_ring_len > 0) return font_ring[0..font_ring_len];
    var cands: [4]freetext.FontName = .{ .{}, .{}, .{}, .{} };
    freetext.systemFamily(&cands[0]);
    documentFamily(&cands[1]);
    freetext.resolveFamily("Serif", &cands[2]);
    freetext.resolveFamily("Monospace", &cands[3]);
    for (cands) |cand| {
        if (cand.len == 0) continue;
        var dup = false;
        for (font_ring[0..font_ring_len]) |fm| {
            if (std.ascii.eqlIgnoreCase(fm.get(), cand.get())) dup = true;
        }
        if (!dup) {
            font_ring[font_ring_len] = cand;
            font_ring_len += 1;
        }
    }
    return font_ring[0..font_ring_len];
}

/// The GNOME document font, if the desktop has one.
fn documentFamily(out: *freetext.FontName) void {
    const src = c.g_settings_schema_source_get_default() orelse return;
    const schema = c.g_settings_schema_source_lookup(src, "org.gnome.desktop.interface", 1) orelse return;
    defer c.g_settings_schema_unref(schema);
    if (c.g_settings_schema_has_key(schema, "document-font-name") == 0) return;
    const settings = c.g_settings_new_full(schema, null, null) orelse return;
    defer c.g_object_unref(settings);
    const name = c.g_settings_get_string(settings, "document-font-name");
    defer c.g_free(name);
    const desc = c.pango_font_description_from_string(name) orelse return;
    defer c.pango_font_description_free(desc);
    const fam = c.pango_font_description_get_family(desc) orelse return;
    freetext.resolveFamily(std.mem.span(fam), out);
}

/// The next font after name in the Ctrl+F ring.
fn nextFont(name: []const u8) []const u8 {
    const ring = fontRing();
    if (ring.len == 0) return name;
    for (ring, 0..) |*fm, i| {
        if (std.ascii.eqlIgnoreCase(fm.get(), name)) return ring[(i + 1) % ring.len].get();
    }
    return ring[0].get();
}

/// The installed family named by a ":font" argument: a family name or a
/// unique prefix of one, ignoring case, or system, sans, serif or monospace.
fn matchFamily(arg: []const u8, out: *freetext.FontName) bool {
    if (std.ascii.eqlIgnoreCase(arg, "system")) {
        freetext.systemFamily(out);
        return true;
    }
    for ([_][]const u8{ "sans", "sans-serif", "serif", "monospace", "mono" }) |alias| {
        if (std.ascii.eqlIgnoreCase(arg, alias)) {
            freetext.resolveFamily(if (alias[0] == 'm') "Monospace" else if (alias.len == 5) "Serif" else "Sans", out);
            return true;
        }
    }
    const fams = freetext.listFamilies(gpa) catch return false;
    defer freetext.freeFamilies(gpa, fams);
    var found: ?[]const u8 = null;
    var count: usize = 0;
    for (fams) |fm| {
        if (std.ascii.eqlIgnoreCase(fm, arg)) {
            out.set(fm);
            return true;
        }
        if (fm.len >= arg.len and std.ascii.eqlIgnoreCase(fm[0..arg.len], arg)) {
            found = fm;
            count += 1;
        }
    }
    if (count != 1) return false;
    out.set(found.?);
    return true;
}
/// Numbers for the per-pane CSS class of the text box editor.
var ft_counter: u32 = 0;

/// Refresh every view of a book after its annotations changed.
fn bookEdited(book: *Book) void {
    book.scheduleSave();
    for (panes.items) |p| if (p.book == book) {
        p.viewer.annotsChanged();
        p.syncPopovers();
        if (p.overview) |t| t.annotsChanged();
    };
    refreshReaders(book);
}

fn refreshReaders(book: *Book) void {
    for (readers.items) |r| if (r.shown_book == book) {
        r.rebuildAnnotList();
        r.updateTitle();
        r.thumbs.annotsChanged();
    };
}

/// Save and redraw after the bookmarks of a book changed.
fn bookmarksEdited(book: *Book) void {
    book.scheduleSave();
    for (panes.items) |p| if (p.book == book) {
        p.viewer.bookmarksChanged();
        if (p.overview) |t| t.annotsChanged();
    };
    for (readers.items) |r| if (r.shown_book == book) {
        r.rebuildBookmarkList();
        r.thumbs.annotsChanged();
    };
}

/// Stop showing a book that is about to be freed.
fn forgetBook(book: *Book) void {
    for (readers.items) |r| if (r.shown_book == book and !r.closing) {
        r.shown_book = null;
        r.loadOutline();
        r.rebuildAnnotList();
        r.rebuildBookmarkList();
        r.syncThumbs();
    };
}

/// A place in a document: a page and the offset inside it as a fraction of
/// its height.
const Place = struct { page: u32, frac: f64 };

/// One document view inside a tab.
const Pane = struct {
    win: *Reader,
    tab: ?*c.AdwTabPage = null,
    book: ?*Book = null,
    viewer: *Viewer,
    root: *c.GtkWidget,
    stack: *c.GtkStack,
    empty_btn: *c.GtkWidget,
    /// Accent frame around the active pane of a split tab.
    ring: *c.GtkWidget,
    /// Document name in the corner of a split pane.
    chip: *c.GtkLabel,
    controllers: [3]*c.GtkEventController,
    focus_time: u64 = 0,
    /// Page thumbnails over the whole pane, made when first shown.
    overview: ?*Thumbs = null,
    overview_shown: bool = false,

    pill: *c.GtkRevealer,
    pill_label: *c.GtkLabel,
    pill_timeout: c_uint = 0,
    save_timeout: c_uint = 0,
    shown_page: usize = std.math.maxInt(usize),
    /// The bookmarked place the view last jumped to, and the view right after
    /// the jump. While the view stays there, the place in view is the
    /// bookmark's, also where the document ends before the view gets that far.
    jumped: ?struct { place: Place, view: Place } = null,

    sel_pop: *c.GtkPopover,
    annot_pop: *c.GtkPopover,
    note_pop: *c.GtkPopover,
    note_view: *c.GtkTextView,
    note_title: *c.GtkLabel,
    note_target: NoteTarget = .none,
    /// Inline editor for text boxes, an overlay child of ft_overlay.
    ft_view: *c.GtkTextView,
    ft_overlay: *c.GtkOverlay,
    ft_css: *c.GtkCssProvider,
    ft_ctls: [2]*c.GtkEventController,
    ft_id: u32,
    ft_btns: [4]*c.GtkWidget,
    /// Thinner and thicker buttons of annot_pop, shown for drawings.
    width_btns: [2]*c.GtkWidget,
    /// The note of the annotation, shown above the annot_pop buttons.
    annot_note: *c.GtkLabel,
    /// Floating toolbar of draw mode.
    draw_bar: *c.GtkRevealer,
    tool_btns: [tool_count]*c.GtkToggleButton,
    draw_swatches: [6]*c.GtkWidget,
    width_label: *c.GtkLabel,
    draw_syncing: bool = false,
    ft_target: FtTarget = .none,
    ft_page: u32 = 0,
    ft_x: f64 = 0,
    ft_y: f64 = 0,
    ft_color: u32 = annotations.text_black,
    ft_size: f64 = 12,
    ft_box: annotations.Box = .none,
    ft_width: f64 = 0,
    ft_font: freetext.FontName = .{},
    /// Zoom and night mode the editor style was made for.
    ft_scale: f64 = 0,
    ft_night: bool = false,
    mode_pill: bool = false,
    mode_buf: [192]u8 = undefined,

    fn create(win: *Reader) !*Pane {
        const self = try gpa.create(Pane);
        errdefer gpa.destroy(self);
        const viewer = try Viewer.create(gpa);
        // Hold the drawing area so the viewer outlives the widget tree until deinit.
        _ = c.g_object_ref_sink(viewer.area);

        // Document view with overlays.
        const overlay = c.gtk_overlay_new();
        c.gtk_overlay_set_child(@ptrCast(@alignCast(overlay)), viewer.area);

        // Popovers over the pages: selection toolbar, annotation actions, note editor.
        const sel_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 2);
        gtk.addClass(sel_box, "annot-toolbar");
        actionButton(sel_box, null, "Highlight", "Highlight (a)", 1, &onSelAction, self);
        actionButton(sel_box, "format-text-underline-symbolic", null, "Underline (u)", 2, &onSelAction, self);
        actionButton(sel_box, "format-text-strikethrough-symbolic", null, "Strike Out (x)", 3, &onSelAction, self);
        actionButton(sel_box, "chat-message-new-symbolic", null, "Highlight with Note (n)", 4, &onSelAction, self);
        actionButton(sel_box, "edit-copy-symbolic", null, "Copy (y)", 5, &onSelAction, self);
        c.gtk_box_append(@ptrCast(@alignCast(sel_box)), c.gtk_separator_new(c.GTK_ORIENTATION_VERTICAL));
        appendSwatches(sel_box, self);
        const sel_pop = makePopover(viewer.area, sel_box, false);

        const annot_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 2);
        gtk.addClass(annot_box, "annot-toolbar");
        appendSwatches(annot_box, self);
        c.gtk_box_append(@ptrCast(@alignCast(annot_box)), c.gtk_separator_new(c.GTK_ORIENTATION_VERTICAL));
        actionButton(annot_box, "document-edit-symbolic", null, "Edit Note (e)", 1, &onAnnotAction, self);
        actionButton(annot_box, "user-trash-symbolic", null, "Delete (d)", 2, &onAnnotAction, self);
        var ft_btns: [4]*c.GtkWidget = undefined;
        for ([_][*:0]const u8{ "A\u{2212}", "A+", "Box", "Font\u{2026}" }, [_][*:0]const u8{ "Smaller Text (<)", "Larger Text (>)", "Frame: None, Fill or Border (B)", "Font (:font)" }, 0..) |label, tip, i| {
            actionButton(annot_box, null, label, tip, 3 + i, &onAnnotAction, self);
            ft_btns[i] = c.gtk_widget_get_last_child(annot_box).?;
        }
        var width_btns: [2]*c.GtkWidget = undefined;
        for ([_][*:0]const u8{ "\u{2212}", "+" }, [_][*:0]const u8{ "Thinner ([)", "Thicker (])" }, 0..) |label, tip, i| {
            actionButton(annot_box, null, label, tip, 7 + i, &onAnnotAction, self);
            width_btns[i] = c.gtk_widget_get_last_child(annot_box).?;
        }
        const annot_note: *c.GtkLabel = @ptrCast(@alignCast(c.gtk_label_new(null)));
        gtk.addClass(annot_note, "annot-pop-note");
        c.gtk_label_set_xalign(annot_note, 0);
        c.gtk_label_set_wrap(annot_note, 1);
        c.gtk_label_set_wrap_mode(annot_note, c.PANGO_WRAP_WORD_CHAR);
        c.gtk_label_set_max_width_chars(annot_note, 44);
        c.gtk_label_set_lines(annot_note, 12);
        c.gtk_label_set_ellipsize(annot_note, c.PANGO_ELLIPSIZE_END);
        c.gtk_widget_set_visible(@ptrCast(@alignCast(annot_note)), 0);
        const annot_col = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
        c.gtk_box_append(@ptrCast(@alignCast(annot_col)), @ptrCast(@alignCast(annot_note)));
        c.gtk_box_append(@ptrCast(@alignCast(annot_col)), annot_box);
        const annot_pop = makePopover(viewer.area, annot_col, false);

        // Floating toolbar of draw mode: tools, colors, width.
        const draw_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 2);
        gtk.addClass(draw_box, "draw-toolbar");
        var tool_btns: [tool_count]*c.GtkToggleButton = undefined;
        for (std.meta.tags(viewer_mod.Tool), 0..) |t, i| {
            const b: *c.GtkToggleButton = @ptrCast(@alignCast(c.gtk_toggle_button_new()));
            const icon = c.gtk_drawing_area_new();
            c.gtk_drawing_area_set_content_width(@ptrCast(@alignCast(icon)), 16);
            c.gtk_drawing_area_set_content_height(@ptrCast(@alignCast(icon)), 16);
            c.gtk_drawing_area_set_draw_func(@ptrCast(@alignCast(icon)), &drawToolIcon, @ptrFromInt(@intFromEnum(t) + 1), null);
            c.gtk_button_set_child(@ptrCast(b), icon);
            gtk.addClass(b, "flat");
            gtk.addClass(b, "tool");
            var tip: [48]u8 = undefined;
            var kb: [24]u8 = undefined;
            c.gtk_widget_set_tooltip_text(@ptrCast(b), gtk.printZ(&tip, "{s} ({s})", .{ t.label(), drawKeyName(@enumFromInt(i), &kb) }));
            c.gtk_widget_set_focus_on_click(@ptrCast(b), 0);
            c.gtk_widget_set_focusable(@ptrCast(b), 0);
            if (i > 0) c.gtk_toggle_button_set_group(b, tool_btns[0]);
            c.g_object_set_data(@ptrCast(b), "folio-tool", @ptrFromInt(@intFromEnum(t) + 1));
            gtk.connect(b, "toggled", &onToolToggled, self);
            c.gtk_box_append(@ptrCast(@alignCast(draw_box)), @ptrCast(b));
            tool_btns[i] = b;
        }
        c.gtk_box_append(@ptrCast(@alignCast(draw_box)), c.gtk_separator_new(c.GTK_ORIENTATION_VERTICAL));
        appendSwatches(draw_box, self);
        var draw_swatches: [6]*c.GtkWidget = undefined;
        {
            var w = c.gtk_widget_get_last_child(draw_box);
            var k: usize = 6;
            while (k > 0) : (w = c.gtk_widget_get_prev_sibling(w)) {
                k -= 1;
                draw_swatches[k] = w.?;
            }
        }
        c.gtk_box_append(@ptrCast(@alignCast(draw_box)), c.gtk_separator_new(c.GTK_ORIENTATION_VERTICAL));
        actionButton(draw_box, null, "\u{2212}", "Thinner ([)", 1, &onDrawAction, self);
        const width_label: *c.GtkLabel = @ptrCast(c.gtk_label_new("2 pt"));
        gtk.addClass(width_label, "width");
        c.gtk_label_set_width_chars(width_label, 5);
        c.gtk_box_append(@ptrCast(@alignCast(draw_box)), @ptrCast(@alignCast(width_label)));
        actionButton(draw_box, null, "+", "Thicker (])", 2, &onDrawAction, self);
        c.gtk_box_append(@ptrCast(@alignCast(draw_box)), c.gtk_separator_new(c.GTK_ORIENTATION_VERTICAL));
        actionButton(draw_box, null, "Done", "Leave draw mode (Esc)", 3, &onDrawAction, self);
        {
            var w = c.gtk_widget_get_first_child(draw_box);
            while (w) |x| : (w = c.gtk_widget_get_next_sibling(x)) c.gtk_widget_set_focusable(x, 0);
        }
        const draw_bar: *c.GtkRevealer = @ptrCast(@alignCast(c.gtk_revealer_new()));
        c.gtk_revealer_set_transition_type(draw_bar, c.GTK_REVEALER_TRANSITION_TYPE_CROSSFADE);
        c.gtk_revealer_set_child(draw_bar, draw_box);
        c.gtk_widget_set_halign(@ptrCast(@alignCast(draw_bar)), c.GTK_ALIGN_CENTER);
        c.gtk_widget_set_valign(@ptrCast(@alignCast(draw_bar)), c.GTK_ALIGN_START);
        c.gtk_widget_set_margin_top(@ptrCast(@alignCast(draw_bar)), 12);
        c.gtk_overlay_add_overlay(@ptrCast(@alignCast(overlay)), @ptrCast(@alignCast(draw_bar)));

        const note_title: *c.GtkLabel = @ptrCast(c.gtk_label_new("Note"));
        gtk.addClass(note_title, "heading");
        c.gtk_label_set_xalign(note_title, 0);
        const note_view: *c.GtkTextView = @ptrCast(c.gtk_text_view_new());
        c.gtk_text_view_set_wrap_mode(note_view, c.GTK_WRAP_WORD_CHAR);
        c.gtk_text_view_set_top_margin(note_view, 8);
        c.gtk_text_view_set_bottom_margin(note_view, 8);
        c.gtk_text_view_set_left_margin(note_view, 10);
        c.gtk_text_view_set_right_margin(note_view, 10);
        gtk.addClass(note_view, "note-text");
        const note_scroll = c.gtk_scrolled_window_new();
        c.gtk_scrolled_window_set_policy(@ptrCast(@alignCast(note_scroll)), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
        c.gtk_scrolled_window_set_child(@ptrCast(@alignCast(note_scroll)), @ptrCast(@alignCast(note_view)));
        c.gtk_widget_set_size_request(note_scroll, 320, 140);
        gtk.addClass(note_scroll, "note-frame");
        const note_hint = c.gtk_label_new("Ctrl+Enter saves  \u{00b7}  Esc cancels");
        gtk.addClass(note_hint, "caption");
        gtk.addClass(note_hint, "dim-label");
        c.gtk_label_set_xalign(@ptrCast(@alignCast(note_hint)), 0);
        c.gtk_widget_set_hexpand(note_hint, 1);
        const note_cancel = c.gtk_button_new_with_label("Cancel");
        const note_save = c.gtk_button_new_with_label("Save");
        gtk.addClass(note_save, "suggested-action");
        const note_actions = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
        c.gtk_box_append(@ptrCast(@alignCast(note_actions)), note_hint);
        c.gtk_box_append(@ptrCast(@alignCast(note_actions)), note_cancel);
        c.gtk_box_append(@ptrCast(@alignCast(note_actions)), note_save);
        const note_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 10);
        gtk.addClass(note_box, "note-editor");
        c.gtk_box_append(@ptrCast(@alignCast(note_box)), @ptrCast(@alignCast(note_title)));
        c.gtk_box_append(@ptrCast(@alignCast(note_box)), note_scroll);
        c.gtk_box_append(@ptrCast(@alignCast(note_box)), note_actions);
        const note_pop = makePopover(viewer.area, note_box, true);
        gtk.connect(note_cancel, "clicked", &onNoteCancel, self);
        gtk.connect(note_save, "clicked", &onNoteSave, self);
        gtk.connect(note_pop, "closed", &onNoteClosed, self);
        const note_keys = c.gtk_event_controller_key_new();
        c.gtk_event_controller_set_propagation_phase(note_keys, c.GTK_PHASE_CAPTURE);
        gtk.connect(note_keys, "key-pressed", &onNoteKey, self);
        c.gtk_widget_add_controller(@ptrCast(@alignCast(note_view)), note_keys);

        // Inline text box editor, placed over the page by onChildPosition.
        ft_counter += 1;
        const ft_view: *c.GtkTextView = @ptrCast(c.gtk_text_view_new());
        c.gtk_text_view_set_accepts_tab(ft_view, 0);
        gtk.addClass(ft_view, "freetext-editor");
        var cls_buf: [24]u8 = undefined;
        gtk.addClass(ft_view, gtk.printZ(&cls_buf, "ft-{d}", .{ft_counter}));
        c.gtk_widget_set_visible(@ptrCast(@alignCast(ft_view)), 0);
        c.gtk_overlay_add_overlay(@ptrCast(@alignCast(overlay)), @ptrCast(@alignCast(ft_view)));
        c.gtk_widget_set_overflow(overlay, c.GTK_OVERFLOW_HIDDEN);
        const ft_css = c.gtk_css_provider_new();
        c.gtk_style_context_add_provider_for_display(c.gdk_display_get_default(), @ptrCast(@alignCast(ft_css)), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION + 1);
        const ft_keys = c.gtk_event_controller_key_new();
        c.gtk_event_controller_set_propagation_phase(ft_keys, c.GTK_PHASE_CAPTURE);
        c.gtk_widget_add_controller(@ptrCast(@alignCast(ft_view)), ft_keys);
        const ft_focus = c.gtk_event_controller_focus_new();
        c.gtk_widget_add_controller(@ptrCast(@alignCast(ft_view)), ft_focus);
        const pill_label: *c.GtkLabel = @ptrCast(c.gtk_label_new(""));
        gtk.addClass(pill_label, "page-pill");
        const pill: *c.GtkRevealer = @ptrCast(c.gtk_revealer_new());
        c.gtk_revealer_set_transition_type(pill, c.GTK_REVEALER_TRANSITION_TYPE_CROSSFADE);
        c.gtk_revealer_set_transition_duration(pill, 180);
        c.gtk_revealer_set_child(pill, @ptrCast(@alignCast(pill_label)));
        c.gtk_widget_set_halign(@ptrCast(@alignCast(pill)), c.GTK_ALIGN_END);
        c.gtk_widget_set_valign(@ptrCast(@alignCast(pill)), c.GTK_ALIGN_END);
        c.gtk_widget_set_margin_end(@ptrCast(@alignCast(pill)), 22);
        c.gtk_widget_set_margin_bottom(@ptrCast(@alignCast(pill)), 18);
        c.gtk_widget_set_can_target(@ptrCast(@alignCast(pill)), 0);
        // Empty state.
        const empty = c.adw_status_page_new();
        c.adw_status_page_set_icon_name(@ptrCast(@alignCast(empty)), "x-office-document-symbolic");
        c.adw_status_page_set_title(@ptrCast(@alignCast(empty)), "Open a Document");
        c.adw_status_page_set_description(@ptrCast(@alignCast(empty)), "Press o to choose a PDF or DjVu file, or drop one here");
        const empty_btn = c.gtk_button_new_with_label("Open Document…");
        gtk.addClass(empty_btn, "pill");
        gtk.addClass(empty_btn, "suggested-action");
        c.gtk_widget_set_halign(empty_btn, c.GTK_ALIGN_CENTER);
        c.gtk_actionable_set_action_name(@ptrCast(@alignCast(empty_btn)), "win.open");
        c.adw_status_page_set_child(@ptrCast(@alignCast(empty)), empty_btn);
        gtk.addClass(empty, "empty-page");
        const stack: *c.GtkStack = @ptrCast(c.gtk_stack_new());
        c.gtk_stack_set_transition_type(stack, c.GTK_STACK_TRANSITION_TYPE_CROSSFADE);
        _ = c.gtk_stack_add_named(stack, empty, "empty");
        _ = c.gtk_stack_add_named(stack, overlay, "doc");

        const ring = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
        gtk.addClass(ring, "pane-ring");
        c.gtk_widget_set_can_target(ring, 0);
        c.gtk_widget_set_visible(ring, 0);
        const chip: *c.GtkLabel = @ptrCast(c.gtk_label_new(""));
        gtk.addClass(chip, "pane-chip");
        c.gtk_label_set_ellipsize(chip, c.PANGO_ELLIPSIZE_MIDDLE);
        c.gtk_label_set_max_width_chars(chip, 40);
        c.gtk_widget_set_halign(@ptrCast(@alignCast(chip)), c.GTK_ALIGN_START);
        c.gtk_widget_set_valign(@ptrCast(@alignCast(chip)), c.GTK_ALIGN_END);
        c.gtk_widget_set_margin_start(@ptrCast(@alignCast(chip)), 14);
        c.gtk_widget_set_margin_bottom(@ptrCast(@alignCast(chip)), 14);
        c.gtk_widget_set_can_target(@ptrCast(@alignCast(chip)), 0);
        c.gtk_widget_set_visible(@ptrCast(@alignCast(chip)), 0);

        const root: *c.GtkWidget = @ptrCast(@alignCast(c.gtk_overlay_new()));
        // Hold the pane widget too: the window may dispose it before deinit.
        _ = c.g_object_ref_sink(root);
        gtk.addClass(root, "pane");
        c.gtk_widget_set_hexpand(root, 1);
        c.gtk_widget_set_vexpand(root, 1);
        c.gtk_widget_set_size_request(root, 160, 120);
        c.gtk_overlay_set_child(@ptrCast(@alignCast(root)), @ptrCast(@alignCast(stack)));
        c.gtk_overlay_add_overlay(@ptrCast(@alignCast(root)), @ptrCast(@alignCast(pill)));
        c.gtk_overlay_add_overlay(@ptrCast(@alignCast(root)), ring);
        c.gtk_overlay_add_overlay(@ptrCast(@alignCast(root)), @ptrCast(@alignCast(chip)));

        const focus_ctl = c.gtk_event_controller_focus_new();
        c.gtk_widget_add_controller(root, focus_ctl);
        const click: *c.GtkEventController = @ptrCast(@alignCast(c.gtk_gesture_click_new()));
        c.gtk_gesture_single_set_button(@ptrCast(@alignCast(click)), 0);
        c.gtk_event_controller_set_propagation_phase(click, c.GTK_PHASE_CAPTURE);
        c.gtk_widget_add_controller(root, click);
        const drop: *c.GtkEventController = @ptrCast(@alignCast(c.gtk_drop_target_new(c.g_file_get_type(), c.GDK_ACTION_COPY)));
        c.gtk_widget_add_controller(root, drop);

        self.* = .{
            .win = win,
            .viewer = viewer,
            .root = root,
            .stack = stack,
            .empty_btn = empty_btn,
            .ring = ring,
            .chip = chip,
            .controllers = .{ focus_ctl.?, click, drop },
            .pill = pill,
            .pill_label = pill_label,
            .sel_pop = sel_pop,
            .annot_pop = annot_pop,
            .note_pop = note_pop,
            .note_view = note_view,
            .note_title = note_title,
            .ft_view = ft_view,
            .ft_overlay = @ptrCast(@alignCast(overlay)),
            .ft_css = ft_css.?,
            .ft_ctls = .{ ft_keys.?, ft_focus.? },
            .ft_id = ft_counter,
            .ft_btns = ft_btns,
            .width_btns = width_btns,
            .annot_note = annot_note,
            .draw_bar = draw_bar,
            .tool_btns = tool_btns,
            .draw_swatches = draw_swatches,
            .width_label = width_label,
        };
        gtk.connect(overlay, "get-child-position", &onChildPosition, self);
        gtk.connect(c.gtk_text_view_get_buffer(ft_view), "changed", &onFtChanged, self);
        gtk.connect(ft_keys, "key-pressed", &onFtKey, self);
        gtk.connect(ft_focus, "leave", &onFtLeave, self);
        gtk.connect(focus_ctl, "enter", &onFocusEnter, self);
        gtk.connect(click, "pressed", &onPressed, self);
        gtk.connect(drop, "drop", &onDrop, self);
        viewer.listener = .{
            .ctx = self,
            .changed = &onViewerChanged,
            .search_done = &onSearchDone,
            .annots_changed = &onAnnotsChanged,
            .mode_changed = &onModeChanged,
            .selection_done = &onSelectionDone,
            .annot_clicked = &onAnnotClicked,
            .note_requested = &onNoteRequested,
            .moved = &onViewerMoved,
            .text_requested = &onTextRequested,
            .text_edit = &onTextEdit,
        };
        viewer.color_idx = config.current.default_color % annotations.palette.len;
        self.syncStyle();
        viewer.setRecolor(nightStart());
        try panes.append(gpa, self);
        return self;
    }

    /// Free the pane. The caller removes its widget from the tree.
    fn deinit(self: *Pane) void {
        if (std.mem.indexOfScalar(*Pane, panes.items, self)) |i| _ = panes.swapRemove(i);
        if (self.win.active == self) self.win.active = null;
        for (self.controllers) |ctl| _ = c.g_signal_handlers_disconnect_matched(ctl, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
        if (self.pill_timeout != 0) _ = c.g_source_remove(self.pill_timeout);
        if (self.save_timeout != 0) _ = c.g_source_remove(self.save_timeout);
        for (self.ft_ctls) |ctl| _ = c.g_signal_handlers_disconnect_matched(ctl, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
        _ = c.g_signal_handlers_disconnect_matched(c.gtk_text_view_get_buffer(self.ft_view), c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
        _ = c.g_signal_handlers_disconnect_matched(self.ft_overlay, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
        self.detach();
        self.ft_target = .none;
        c.gtk_style_context_remove_provider_for_display(c.gdk_display_get_default(), @ptrCast(@alignCast(self.ft_css)));
        c.g_object_unref(self.ft_css);
        self.viewer.listener = .{};
        for ([_]*c.GtkPopover{ self.sel_pop, self.annot_pop, self.note_pop }) |pop| {
            const w: *c.GtkWidget = @ptrCast(@alignCast(pop));
            if (c.gtk_widget_get_parent(w) != null) c.gtk_widget_unparent(w);
        }
        if (self.overview) |t| t.destroy();
        c.g_object_unref(self.viewer.area);
        c.g_object_unref(self.root);
        gpa.destroy(self);
    }

    fn from(data: ?*anyopaque) *Pane {
        return @ptrCast(@alignCast(data));
    }

    fn store(self: *Pane) *annotations.Store {
        return &self.book.?.store;
    }

    fn toast(self: *Pane, comptime fmt: []const u8, args: anytype) void {
        self.win.toast(fmt, args);
    }

    fn isActive(self: *Pane) bool {
        return self.win.active == self;
    }

    fn isSplit(self: *Pane) bool {
        return isPaned(c.gtk_widget_get_parent(self.root));
    }

    fn grabFocus(self: *Pane) void {
        if (self.overview_shown) if (self.overview) |t| {
            _ = c.gtk_widget_grab_focus(t.area);
            return;
        };
        _ = c.gtk_widget_grab_focus(if (self.book != null) self.viewer.area else self.empty_btn);
    }

    /// Show the overview of all pages, or go back to the page.
    fn toggleOverview(self: *Pane) void {
        if (self.overview_shown) return self.closeOverview(true);
        const b = self.book orelse return;
        const v = self.viewer;
        v.cancelMode();
        v.selectAnnot(null);
        const t = self.overview orelse blk: {
            const t = Thumbs.create(gpa, config.current.thumbnail_size) catch return;
            t.listener = .{ .ctx = self, .activate = &onOverviewActivate };
            _ = c.gtk_stack_add_named(self.stack, t.area, "overview");
            self.overview = t;
            break :blk t;
        };
        if (t.doc != &b.doc) t.setDocument(&b.doc, &b.store, &b.bookmarks);
        const st = uiStyle();
        t.setStyle(st.dark, st.accent);
        t.setRecolor(v.recolor);
        t.setCurrent(v.currentPage());
        t.cursorTo(v.currentPage());
        self.overview_shown = true;
        c.gtk_stack_set_visible_child_name(self.stack, "overview");
        _ = c.gtk_widget_grab_focus(t.area);
        self.showPill("Overview  \u{00b7}  h j k l move  \u{00b7}  Enter opens  \u{00b7}  + \u{2212} size  \u{00b7}  Esc back");
    }

    fn closeOverview(self: *Pane, focus: bool) void {
        if (!self.overview_shown) return;
        self.overview_shown = false;
        c.gtk_revealer_set_reveal_child(self.pill, 0);
        c.gtk_stack_set_visible_child_name(self.stack, if (self.book != null) "doc" else "empty");
        if (focus) self.grabFocus();
    }

    fn onOverviewActivate(ctx: ?*anyopaque, page: usize) void {
        const self = from(ctx);
        self.viewer.gotoPage(page);
        self.closeOverview(true);
    }

    /// Show the focus ring only when the tab is split, and the name chip
    /// only when the panes of the tab show different documents.
    fn updateChrome(self: *Pane) void {
        const split = self.isSplit();
        c.gtk_widget_set_visible(self.ring, @intFromBool(split and self.isActive()));
        var mixed = false;
        for (panes.items) |q| {
            if (q.tab == self.tab and q.book != self.book) mixed = true;
        }
        c.gtk_widget_set_visible(@ptrCast(@alignCast(self.chip)), @intFromBool(split and mixed and self.book != null));
        if (self.book) |b| c.gtk_label_set_text(self.chip, b.title);
    }

    /// Update the chrome of every pane in this pane's tab.
    fn updateTabChrome(self: *Pane) void {
        for (panes.items) |q| {
            if (q.tab == self.tab) q.updateChrome();
        }
    }

    /// Hide the pill that showed a pending key sequence.
    fn endPendingPill(self: *Pane) void {
        if (self.pill_timeout != 0) _ = c.g_source_remove(self.pill_timeout);
        self.pill_timeout = 0;
        if (self.modeText()) |t| return c.gtk_label_set_text(self.pill_label, t.ptr);
        c.gtk_revealer_set_reveal_child(self.pill, 0);
    }

    // ----- documents -----

    fn openFile(self: *Pane, file: *c.GFile, st: ?layout.ViewState) void {
        var err: ?*c.GError = null;
        const book = Book.acquire(file, &err) catch {
            const name = c.g_file_get_basename(file);
            defer c.g_free(name);
            self.toast("Could not open {s}: {s}", .{ gtk.cstr(name), if (err) |e| gtk.cstr(e.message) else "unknown error" });
            if (err) |e| c.g_error_free(e);
            return;
        };
        if (book.notice) |n| {
            self.toast("{s}", .{n});
            book.notice = null;
        }
        self.attach(book, st);
        self.grabFocus();
    }

    fn openPath(self: *Pane, path: []const u8) void {
        var buf: [4096]u8 = undefined;
        const file = c.g_file_new_for_commandline_arg(expandPath(&buf, path));
        defer c.g_object_unref(file);
        self.openFile(file.?, null);
    }

    /// Show book, which already counts this pane in its references.
    fn attach(self: *Pane, book: *Book, st: ?layout.ViewState) void {
        self.closeOverview(false);
        self.detach();
        self.book = book;
        self.shown_page = std.math.maxInt(usize);
        self.reattach(st orelse session.get(@ptrCast(book.uri)) orelse defaultView());
        self.updateTabChrome();
        if (self.isActive()) self.win.paneChanged() else if (self.tab) |t| self.win.updateTabTitle(t);
    }

    /// Point the viewer at the book's current document.
    fn reattach(self: *Pane, st: ?layout.ViewState) void {
        const b = self.book.?;
        self.viewer.setStore(&b.store);
        self.viewer.setBookmarks(&b.bookmarks);
        self.jumped = null;
        c.gtk_stack_set_visible_child_name(self.stack, if (self.overview_shown) "overview" else "doc");
        self.viewer.setDocument(&b.doc, st);
        if (self.overview) |t| {
            t.setDocument(&b.doc, &b.store, &b.bookmarks);
            t.setCurrent(self.viewer.currentPage());
        }
        onModeChanged(self);
    }

    fn detachViewer(self: *Pane) void {
        self.ftCommit(true, false);
        self.note_target = .none;
        c.gtk_popover_popdown(self.note_pop);
        c.gtk_popover_popdown(self.sel_pop);
        c.gtk_popover_popdown(self.annot_pop);
        self.viewer.setDocument(null, null);
        self.viewer.setStore(null);
        self.viewer.setBookmarks(null);
        if (self.overview) |t| t.setDocument(null, null, null);
    }

    /// Save the reading position and let go of the book.
    fn detach(self: *Pane) void {
        const book = self.book orelse return;
        self.closeOverview(false);
        self.saveSession();
        self.detachViewer();
        self.book = null;
        if (book.refs == 1) forgetBook(book);
        book.release();
        self.updateTabChrome();
    }

    fn saveSession(self: *Pane) void {
        const b = self.book orelse return;
        session.put(@ptrCast(b.uri), self.viewer.state());
        session.save();
    }

    /// Save the annotations into the PDF, or into a copy at path.
    fn writeAnnots(self: *Pane, path: ?[]const u8) void {
        const book = self.book orelse return self.toast("No document", .{});
        var target: ?*c.GFile = null;
        defer if (target) |t| c.g_object_unref(t);
        if (path) |p| {
            var buf: [4096]u8 = undefined;
            target = c.g_file_new_for_commandline_arg(expandPath(&buf, p));
        }
        var err: ?*c.GError = null;
        defer if (err) |e| c.g_error_free(e);
        const w = book.write(target, &err) catch |e| {
            return self.toast("Could not save: {s}", .{if (err) |x| gtk.cstr(x.message) else @errorName(e)});
        };
        const note = if (w.fonts) "" else "  \u{00b7}  text box fonts not embedded";
        if (!w.in_place) return self.toast("Saved a copy with annotations to {s}{s}", .{ path.?, note });
        refreshReaders(book);
        self.toast("Saved annotations into the PDF{s}", .{note});
    }

    fn annotsEdited(self: *Pane) void {
        bookEdited(self.book orelse return);
    }

    fn pagePill(self: *Pane) void {
        const n = self.viewer.pageCount();
        if (self.book == null or n == 0) return;
        const page = self.viewer.currentPage();
        if (page == self.shown_page) return;
        const first = self.shown_page == std.math.maxInt(usize);
        self.shown_page = page;
        if (first) return;
        var buf: [32]u8 = undefined;
        self.showPill(gtk.printZ(&buf, "{d} / {d}", .{ page + 1, n }));
    }

    fn showPill(self: *Pane, text: [*:0]const u8) void {
        c.gtk_label_set_text(self.pill_label, text);
        c.gtk_revealer_set_reveal_child(self.pill, 1);
        if (self.pill_timeout != 0) _ = c.g_source_remove(self.pill_timeout);
        self.pill_timeout = c.g_timeout_add(1400, @ptrCast(&onPillTimeout), self);
    }

    fn onPillTimeout(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = from(data);
        self.pill_timeout = 0;
        if (self.modeText()) |t| {
            c.gtk_label_set_text(self.pill_label, t.ptr);
            return 0;
        }
        if (!self.win.keys.isPending()) c.gtk_revealer_set_reveal_child(self.pill, 0);
        return 0;
    }
    fn gotoPageNumber(self: *Pane, n: u32) void {
        const count = self.viewer.pageCount();
        if (n < 1 or n > count) return self.toast("No page {d}; the document has {d} pages", .{ n, count });
        self.viewer.gotoPage(n - 1);
    }

    // ----- bookmarks -----

    /// The place in view, as a bookmark records it.
    fn place(self: *Pane) Place {
        const st = self.viewer.state();
        if (self.jumped) |j| {
            if (j.view.page == st.page and @abs(j.view.frac - st.frac) < bookmarks.tolerance / 4.0) return j.place;
            self.jumped = null;
        }
        return .{ .page = st.page, .frac = st.frac };
    }

    fn gotoBookmark(self: *Pane, index: usize) void {
        const b = self.book.?.bookmarks.items.items[index];
        self.viewer.gotoFrac(b.page, b.frac);
        const st = self.viewer.state();
        self.jumped = .{ .place = .{ .page = b.page, .frac = b.frac }, .view = .{ .page = st.page, .frac = st.frac } };
    }

    /// Bookmark the place in view; a place that has a bookmark loses it.
    fn toggleBookmark(self: *Pane) void {
        const book = self.book.?;
        const at = self.place();
        if (book.bookmarks.at(at.page, at.frac)) |i| return self.removeBookmark(i);
        _ = book.bookmarks.add(at.page, at.frac, "") catch return;
        bookmarksEdited(book);
        self.toast("Bookmarked page {d}", .{at.page + 1});
    }

    /// Bookmark the place in view under a title, or rename its bookmark.
    fn nameBookmark(self: *Pane, title: []const u8) void {
        const book = self.book.?;
        const at = self.place();
        const had = book.bookmarks.at(at.page, at.frac);
        if (had != null and title.len == 0) return self.toast("This place is already bookmarked", .{});
        _ = book.bookmarks.add(at.page, at.frac, title) catch return;
        bookmarksEdited(book);
        if (had != null) return self.toast("Bookmark renamed", .{});
        self.toast("Bookmarked page {d}", .{at.page + 1});
    }

    fn removeBookmark(self: *Pane, index: usize) void {
        const book = self.book.?;
        book.bookmarks.remove(index);
        bookmarksEdited(book);
        self.toast("Bookmark removed", .{});
    }

    fn removeBookmarkHere(self: *Pane) void {
        const at = self.place();
        const i = self.book.?.bookmarks.at(at.page, at.frac) orelse return self.toast("No bookmark here", .{});
        self.removeBookmark(i);
    }

    fn stepBookmark(self: *Pane, forward: bool, n: u32) void {
        const list = &self.book.?.bookmarks;
        const at = self.place();
        const i = (if (forward) list.next(at.page, at.frac, n) else list.prev(at.page, at.frac, n)) orelse
            return self.toast("No bookmarks; press M to add one", .{});
        self.gotoBookmark(i);
    }

    fn setMark(self: *Pane, letter: u8) void {
        const book = self.book.?;
        const at = self.place();
        _ = book.bookmarks.setMark(letter, at.page, at.frac) catch return;
        bookmarksEdited(book);
        var buf: [16]u8 = undefined;
        self.showPill(gtk.printZ(&buf, "Mark {c}", .{letter}));
    }

    fn gotoMark(self: *Pane, letter: u8) void {
        const i = self.book.?.bookmarks.findMark(letter) orelse return self.toast("Mark {c} is not set", .{letter});
        self.gotoBookmark(i);
    }

    fn stepMatch(self: *Pane, forward: bool, n: u32) void {
        const v = self.viewer;
        if (!v.hasSearch()) return self.toast("Press / to search", .{});
        if (v.matchCount() == 0) return self.toast("{s}", .{if (v.searching()) "Still searching\u{2026}" else "No matches"});
        v.nextMatch(forward, n);
    }
    fn syncStyle(self: *Pane) void {
        const st = uiStyle();
        self.viewer.setStyle(st.dark, st.accent);
        if (self.overview) |t| t.setStyle(st.dark, st.accent);
    }
    fn deleteAnnot(self: *Pane, id: ?u64) void {
        const target = id orelse return self.toast("Select an annotation first", .{});
        self.store().remove(target) catch return;
        self.annotsEdited();
        self.toast("Annotation deleted  \u{00b7}  u undoes", .{});
    }

    fn recolorAnnot(self: *Pane, id: u64, idx: usize) void {
        const a = self.store().get(id) orelse return;
        var updated = a.*;
        updated.color = annotations.colorOf(a.*, idx);
        self.viewer.setColor(idx);
        if (updated.color == a.color) return;
        self.store().update(id, updated) catch return;
        self.annotsEdited();
    }

    fn undoRedo(self: *Pane, undo: bool, n: u32) void {
        var last: ?u64 = null;
        var done: u32 = 0;
        while (done < n) : (done += 1) {
            const r = (if (undo) self.store().undo() else self.store().redo()) catch break;
            last = r orelse break;
        }
        if (done == 0) return self.toast("{s}", .{if (undo) "Nothing to undo" else "Nothing to redo"});
        self.annotsEdited();
        if (last) |id| if (self.store().get(id) != null) {
            self.viewer.revealAnnot(id);
            self.viewer.selectAnnot(id);
        };
    }

    fn copySelection(self: *Pane) void {
        const s = self.viewer.selectionText() orelse return;
        defer gpa.free(s);
        const z = gpa.dupeSentinel(u8, s, 0) catch return;
        defer gpa.free(z);
        c.gdk_clipboard_set_text(c.gtk_widget_get_clipboard(self.viewer.area), z.ptr);
        self.viewer.cancelMode();
        self.toast("Copied", .{});
    }

    /// Keys of the annotation modes; returns true when the key was used.
    fn modeKey(self: *Pane, key: keymap.Key) bool {
        const v = self.viewer;
        const digit = !key.ctrl and key.special == .none and key.char >= '1' and key.char <= '6';
        switch (v.mode) {
            .hint => {
                if (key.special == .escape or key.ctrl) {
                    v.cancelMode();
                } else if (key.special == .none) {
                    _ = v.hintKey(key.char);
                }
                return true;
            },
            .visual => {
                const va = keymap.visualKey(key) orelse return true;
                switch (va) {
                    .move => |m| v.visualMove(m),
                    .swap => v.visualSwap(),
                    .color => |i| v.setColor(i),
                    .annotate => |k| _ = v.annotateSelection(k),
                    .annotate_note => if (v.annotateSelection(.highlight)) |id| self.openNote(.{ .annot = id }),
                    .copy => self.copySelection(),
                    .cancel => v.cancelMode(),
                }
                return true;
            },
            .draw => {
                const id = keymap.drawKey(key) orelse return false;
                if (id != .done and self.win.keys.isPending()) return false;
                switch (id) {
                    .thinner => v.stepToolWidth(false),
                    .thicker => v.stepToolWidth(true),
                    .done => v.setDrawMode(false),
                    else => if (id.color()) |i| v.setColor(i) else if (std.meta.stringToEnum(viewer_mod.Tool, @tagName(id))) |t| v.setTool(t),
                }
                return true;
            },
            .normal => {
                const id = v.selectedAnnot() orelse return false;
                if (self.win.keys.isPending()) return false;
                if (key.special == .escape) {
                    v.selectAnnot(null);
                    return true;
                }
                if (digit) {
                    self.recolorAnnot(id, key.char - '1');
                    return true;
                }
                const a = self.store().get(id) orelse return false;
                const step: f64 = 2;
                if (!key.ctrl and key.special == .none) switch (key.char) {
                    'H' => return self.nudge(id, -step, 0),
                    'J' => return self.nudge(id, 0, step),
                    'K' => return self.nudge(id, 0, -step),
                    'L' => return self.nudge(id, step, 0),
                    '<' => return a.kind == .freetext and self.ftStyle(id, .smaller),
                    '>' => return a.kind == .freetext and self.ftStyle(id, .larger),
                    'B' => return a.kind == .freetext and self.ftStyle(id, .box),
                    '0' => return a.kind == .freetext and self.ftStyle(id, .black),
                    '[' => return a.kind.drawing() and self.widthAnnot(id, false),
                    ']' => return a.kind.drawing() and self.widthAnnot(id, true),
                    else => {},
                };
                if (key.shift and !key.ctrl) switch (key.special) {
                    .left => return self.nudge(id, -step, 0),
                    .down => return self.nudge(id, 0, step),
                    .up => return self.nudge(id, 0, -step),
                    .right => return self.nudge(id, step, 0),
                    else => {},
                };
                return false;
            },
        }
    }

    /// Make the lines of a drawing thinner or thicker.
    fn widthAnnot(self: *Pane, id: u64, up: bool) bool {
        const a = self.store().get(id) orelse return false;
        if (!a.kind.drawing()) return false;
        const w = annotations.stepWidth(a.strokeWidth(), up);
        if (w == a.strokeWidth()) return true;
        var updated = a.*;
        updated.line_width = w;
        self.store().update(id, updated) catch return true;
        self.annotsEdited();
        onModeChanged(self);
        return true;
    }

    /// Move a note, drawing or text box by (dx, dy) points.
    fn nudge(self: *Pane, id: u64, dx: f64, dy: f64) bool {
        const a = self.store().get(id) orelse return false;
        if (!a.kind.movable()) return false;
        const moved = a.offset(gpa, dx, dy) catch return true;
        defer moved.free(gpa);
        self.store().update(id, moved) catch return true;
        self.annotsEdited();
        self.viewer.revealAnnot(id);
        return true;
    }

    const FtOp = enum { smaller, larger, box, black };

    /// Change the style of a text box that is not being edited.
    fn ftStyle(self: *Pane, id: u64, op: FtOp) bool {
        const a = self.store().get(id) orelse return false;
        if (a.kind != .freetext or a.rects.len == 0) return false;
        var u = a.*;
        switch (op) {
            .smaller => u.font_size = freetext.stepSize(a.font_size, false),
            .larger => u.font_size = freetext.stepSize(a.font_size, true),
            .box => u.box = a.box.next(),
            .black => u.color = annotations.text_black,
        }
        var rect: [1]annotations.Rect = undefined;
        freetext.fit(&u, &rect, a.rects[0].x1, a.rects[0].y1);
        self.store().update(id, u) catch return true;
        setLast(u);
        self.annotsEdited();
        onModeChanged(self);
        return true;
    }

    /// Set the font of a text box that is not being edited.
    fn setBoxFont(self: *Pane, id: u64, name: []const u8) void {
        const a = self.store().get(id) orelse return;
        if (a.kind != .freetext or a.rects.len == 0) return;
        if (std.mem.eql(u8, freetext.family(a.*), name)) return;
        var u = a.*;
        u.font = name;
        var rect: [1]annotations.Rect = undefined;
        freetext.fit(&u, &rect, a.rects[0].x1, a.rects[0].y1);
        self.store().update(id, u) catch return;
        setLast(u);
        self.annotsEdited();
        onModeChanged(self);
    }

    /// Apply a ":font" command to the text box being edited or selected,
    /// and to new text boxes.
    fn fontCommand(self: *Pane, arg: ?[]const u8) void {
        const sel: ?*const annotations.Annot = if (self.viewer.selectedAnnot()) |id| self.store().get(id) else null;
        const box = if (sel) |a| (if (a.kind == .freetext) a else null) else null;
        const name = arg orelse {
            if (box) |a| return self.toast("Text box font: {s}", .{freetext.family(a.*)});
            return self.toast("Font for new text boxes: {s}", .{lastFont()});
        };
        var fam: freetext.FontName = .{};
        if (!matchFamily(name, &fam)) return self.toast("No installed font matches \u{201c}{s}\u{201d}", .{name});
        ft_last.font = fam;
        if (box) |a| return self.setBoxFont(a.id, fam.get());
        self.toast("New text boxes use {s}", .{fam.get()});
    }

    const FontPick = struct { pane: *Pane, id: u64 };

    fn chooseFont(self: *Pane, id: u64) void {
        const a = self.store().get(id) orelse return;
        const pick = gpa.create(FontPick) catch return;
        pick.* = .{ .pane = self, .id = id };
        const dialog = c.gtk_font_dialog_new();
        c.gtk_font_dialog_set_title(dialog, "Text Box Font");
        var initial: ?*c.PangoFontFamily = null;
        if (c.pango_cairo_font_map_get_default()) |map| {
            var buf: [130]u8 = undefined;
            const fam = freetext.family(a.*);
            const n = @min(fam.len, buf.len - 1);
            @memcpy(buf[0..n], fam[0..n]);
            buf[n] = 0;
            initial = c.pango_font_map_get_family(map, @ptrCast(&buf));
        }
        c.gtk_font_dialog_choose_family(dialog, self.win.window, initial, null, &onFontChosen, pick);
    }

    fn onFontChosen(src: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
        const pick: *FontPick = @ptrCast(@alignCast(data));
        defer gpa.destroy(pick);
        const dialog: *c.GtkFontDialog = @ptrCast(@alignCast(src));
        defer c.g_object_unref(dialog);
        const fam = c.gtk_font_dialog_choose_family_finish(dialog, res, null) orelse return;
        defer c.g_object_unref(fam);
        const name = c.pango_font_family_get_name(fam) orelse return;
        for (panes.items) |p| if (p == pick.pane) {
            ft_last.font.set(std.mem.span(name));
            p.setBoxFont(pick.id, std.mem.span(name));
            return;
        };
    }

    // ----- inline text box editor -----

    fn ftText(self: *Pane) [*c]u8 {
        const buf = c.gtk_text_view_get_buffer(self.ft_view);
        var start: c.GtkTextIter = undefined;
        var end: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_bounds(buf, &start, &end);
        return c.gtk_text_buffer_get_text(buf, &start, &end, 0);
    }

    /// Place a new text box near the top of the view.
    fn ftAtView(self: *Pane) void {
        const v = self.viewer;
        const w: f64 = @floatFromInt(c.gtk_widget_get_width(v.area));
        const h: f64 = @floatFromInt(c.gtk_widget_get_height(v.area));
        const pp = v.pageAtPoint(w * 0.3, h * 0.3) orelse return self.toast("No page here", .{});
        self.ftOpen(.{ .new = pp });
    }

    fn ftOpen(self: *Pane, target: FtTarget) void {
        if (self.book == null) return;
        if (self.ft_target != .none) self.ftCommit(false, false);
        const v = self.viewer;
        var body: []const u8 = "";
        switch (target) {
            .none => return,
            .annot => |id| {
                const a = self.store().get(id) orelse return;
                if (a.kind != .freetext or a.rects.len == 0) return;
                self.ft_page = a.page;
                self.ft_x = a.rects[0].x1;
                self.ft_y = a.rects[0].y1;
                self.ft_color = a.color;
                self.ft_size = a.font_size;
                self.ft_box = a.box;
                self.ft_width = a.width;
                self.ft_font.set(freetext.family(a.*));
                body = a.contents;
                v.selectAnnot(id);
                v.revealAnnot(id);
            },
            .new => |pp| {
                self.ft_page = pp.page;
                self.ft_x = pp.x;
                self.ft_y = pp.y;
                self.ft_color = ft_last.color;
                self.ft_size = ft_last.size;
                self.ft_box = ft_last.box;
                self.ft_width = 0;
                self.ft_font.set(lastFont());
                v.selectAnnot(null);
            },
        }
        if (v.mode != .normal) v.cancelMode();
        self.note_target = .none;
        c.gtk_popover_popdown(self.note_pop);
        c.gtk_popover_popdown(self.sel_pop);
        c.gtk_popover_popdown(self.annot_pop);
        self.ft_target = target;
        v.setEditing(switch (target) {
            .annot => |id| id,
            else => null,
        });
        c.gtk_text_buffer_set_text(c.gtk_text_view_get_buffer(self.ft_view), body.ptr, @intCast(body.len));
        self.ftRestyle();
        c.gtk_widget_set_visible(@ptrCast(@alignCast(self.ft_view)), 1);
        c.gtk_widget_queue_allocate(@ptrCast(@alignCast(self.ft_overlay)));
        _ = c.gtk_widget_grab_focus(@ptrCast(@alignCast(self.ft_view)));
        onModeChanged(self);
    }

    /// Store the text box being edited. quiet skips the window updates,
    /// for when the pane is going away.
    fn ftCommit(self: *Pane, quiet: bool, refocus: bool) void {
        const target = self.ft_target;
        if (target == .none) return;
        self.ft_target = .none;
        c.gtk_widget_set_visible(@ptrCast(@alignCast(self.ft_view)), 0);
        self.viewer.setEditing(null);
        const book = self.book orelse return;
        const raw = self.ftText();
        defer c.g_free(raw);
        const body = std.mem.trim(u8, gtk.cstr(raw), " \t\r\n");
        const st = &book.store;
        var a: annotations.Annot = switch (target) {
            .annot => |id| (st.get(id) orelse return).*,
            else => .{ .kind = .freetext, .page = self.ft_page, .color = 0 },
        };
        a.contents = body;
        a.color = self.ft_color;
        a.font_size = self.ft_size;
        a.box = self.ft_box;
        a.width = self.ft_width;
        a.font = self.ft_font.get();
        var rect: [1]annotations.Rect = undefined;
        freetext.fit(&a, &rect, self.ft_x, self.ft_y);
        var changed = false;
        switch (target) {
            .none => {},
            .new => if (body.len > 0) {
                const id = st.add(a) catch return;
                if (!quiet) self.viewer.selectAnnot(id);
                changed = true;
            },
            .annot => |id| {
                const old = st.get(id).?;
                if (body.len == 0) {
                    st.remove(id) catch return;
                    changed = true;
                } else if (!std.mem.eql(u8, old.contents, a.contents) or old.color != a.color or
                    old.font_size != a.font_size or old.box != a.box or old.width != a.width or
                    !std.mem.eql(u8, freetext.family(old.*), a.font) or
                    old.rects.len != 1 or !std.meta.eql(old.rects[0], rect[0]))
                {
                    st.update(id, a) catch return;
                    changed = true;
                }
            },
        }
        if (body.len > 0) setLast(a);
        if (changed) {
            if (quiet) {
                book.scheduleSave();
                for (panes.items) |p| if (p.book == book and p != self) p.viewer.annotsChanged();
            } else self.annotsEdited();
        }
        if (quiet) return;
        onModeChanged(self);
        if (refocus) _ = c.gtk_widget_grab_focus(self.viewer.area);
    }

    /// Make the editor look like the box it edits at the current zoom.
    fn ftRestyle(self: *Pane) void {
        const v = self.viewer;
        const s = v.scale;
        self.ft_scale = s;
        self.ft_night = v.recolor;
        const night = v.recolor;
        const color = if (night) document.recolorPixel(0xff000000 | self.ft_color) & 0xffffff else self.ft_color;
        const tint0 = annotations.tintOf(self.ft_color);
        const tint = if (night) document.recolorPixel(0xff000000 | tint0) & 0xffffff else tint0;
        var bg_buf: [16]u8 = undefined;
        const bg: []const u8 = if (self.ft_box == .fill) gtk.printZ(&bg_buf, "#{x:0>6}", .{tint}) else "transparent";
        var bd_buf: [48]u8 = undefined;
        const border: []const u8 = if (self.ft_box == .border) gtk.printZ(&bd_buf, "inset 0 0 0 {d:.2}px #{x:0>6}", .{ @max(1, s), color }) else "none";
        var buf: [1024]u8 = undefined;
        const css_text = gtk.printZ(&buf,
            \\.ft-{d}, .ft-{d} > text {{ background: {s}; color: #{x:0>6}; caret-color: #{x:0>6}; font-family: "{s}"; font-size: {d:.3}px; padding: 0; }}
            \\.ft-{d} {{ box-shadow: {s}; outline: 1px dashed var(--accent-color, #3584e4); outline-offset: 2px; }}
            \\.ft-{d} > text > selection {{ background: alpha(var(--accent-bg-color, #3584e4), 0.3); color: #{x:0>6}; }}
        , .{ self.ft_id, self.ft_id, bg, color, color, self.ft_font.get(), self.ft_size * s, self.ft_id, border, self.ft_id, color });
        c.gtk_css_provider_load_from_string(self.ft_css, css_text.ptr);
        const m: c_int = @intFromFloat(@round(freetext.pad * s));
        c.gtk_text_view_set_left_margin(self.ft_view, m);
        c.gtk_text_view_set_right_margin(self.ft_view, m);
        c.gtk_text_view_set_top_margin(self.ft_view, m);
        c.gtk_text_view_set_bottom_margin(self.ft_view, m);
        c.gtk_text_view_set_wrap_mode(self.ft_view, if (self.ft_width > 0) c.GTK_WRAP_WORD_CHAR else c.GTK_WRAP_NONE);
        c.gtk_widget_queue_allocate(@ptrCast(@alignCast(self.ft_overlay)));
    }

    fn onChildPosition(_: ?*anyopaque, widget: ?*c.GtkWidget, alloc: ?*c.GdkRectangle, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = from(data);
        if (widget != @as(?*c.GtkWidget, @ptrCast(@alignCast(self.ft_view))) or self.ft_target == .none) return 0;
        const v = self.viewer;
        const s = v.scale;
        const raw = self.ftText();
        defer c.g_free(raw);
        const sz = freetext.measure(gtk.cstr(raw), self.ft_size, self.ft_width, self.ft_font.get());
        const pt = v.toWidget(self.ft_page, self.ft_x, self.ft_y);
        var min: c_int = 0;
        var nat: c_int = 0;
        c.gtk_widget_measure(widget, c.GTK_ORIENTATION_HORIZONTAL, -1, &min, &nat, null, null);
        const want_w: c_int = @intFromFloat(@min(100_000, @ceil(sz[0] * s)));
        const w = @max(want_w, if (self.ft_width > 0) min else nat);
        c.gtk_widget_measure(widget, c.GTK_ORIENTATION_VERTICAL, w, &min, &nat, null, null);
        const want_h: c_int = @intFromFloat(@min(100_000, @ceil(sz[1] * s)));
        const lim: f64 = 100_000;
        alloc.?.* = .{
            .x = @intFromFloat(std.math.clamp(@round(pt[0]), -lim, lim)),
            .y = @intFromFloat(std.math.clamp(@round(pt[1]), -lim, lim)),
            .width = w,
            .height = @max(want_h, min),
        };
        return 1;
    }

    fn onFtChanged(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        c.gtk_widget_queue_allocate(@ptrCast(@alignCast(self.ft_overlay)));
    }

    fn onFtKey(_: ?*anyopaque, keyval: c_uint, _: c_uint, mods: c.GdkModifierType, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = from(data);
        const ctrl = mods & c.GDK_CONTROL_MASK != 0;
        if (keyval == c.GDK_KEY_Escape or (ctrl and (keyval == c.GDK_KEY_Return or keyval == c.GDK_KEY_KP_Enter))) {
            self.ftCommit(false, true);
            return 1;
        }
        if (!ctrl) return 0;
        switch (keyval) {
            c.GDK_KEY_1...c.GDK_KEY_6 => self.ft_color = annotations.palette[keyval - c.GDK_KEY_1].dark,
            c.GDK_KEY_0 => self.ft_color = annotations.text_black,
            c.GDK_KEY_equal, c.GDK_KEY_plus, c.GDK_KEY_KP_Add => self.ft_size = freetext.stepSize(self.ft_size, true),
            c.GDK_KEY_minus, c.GDK_KEY_KP_Subtract => self.ft_size = freetext.stepSize(self.ft_size, false),
            c.GDK_KEY_b => self.ft_box = self.ft_box.next(),
            c.GDK_KEY_f => {
                const next = nextFont(self.ft_font.get());
                var copy: freetext.FontName = .{};
                copy.set(next);
                self.ft_font = copy;
            },
            else => return 0,
        }
        self.ftRestyle();
        onModeChanged(self);
        return 1;
    }

    fn onFtLeave(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        if (self.ft_target != .none) self.ftCommit(false, false);
    }

    fn onTextRequested(ctx: ?*anyopaque, pp: viewer_mod.PagePoint) void {
        from(ctx).ftOpen(.{ .new = pp });
    }

    fn onTextEdit(ctx: ?*anyopaque, id: u64) void {
        from(ctx).ftOpen(.{ .annot = id });
    }

    fn modeText(self: *Pane) ?[:0]const u8 {
        const v = self.viewer;
        const color = annotations.palette[v.color_idx].name;
        if (self.ft_target != .none) return gtk.printZ(&self.mode_buf, "TEXT  \u{00b7}  {s}  {s}  {d}pt  {s}  \u{00b7}  Ctrl+1\u{2013}6 color  Ctrl+0 black  Ctrl+= Ctrl+- size  Ctrl+B frame  Ctrl+F font  \u{00b7}  Esc done", .{ self.ft_font.get(), colorName(self.ft_color), self.ft_size, self.ft_box.label() });
        return switch (v.mode) {
            .hint => switch (v.hint_purpose) {
                .follow => "Type the label of a link to follow it  \u{00b7}  Esc cancels",
                .preview => "Type the label of a link to preview it  \u{00b7}  Esc cancels",
                else => "Type the label of a word  \u{00b7}  Esc cancels",
            },
            .visual => gtk.printZ(&self.mode_buf, "VISUAL  \u{00b7}  {s}  \u{00b7}  a highlight  u underline  x strike  n note  y copy  \u{00b7}  1\u{2013}6 color", .{color}),
            .draw => if (v.tool == .eraser)
                gtk.printZ(&self.mode_buf, "DRAW  \u{00b7}  Eraser  \u{00b7}  drag over drawings to erase  u undo  \u{00b7}  Esc done", .{})
            else
                gtk.printZ(&self.mode_buf, "DRAW  \u{00b7}  {s}  {s}  {d} pt  \u{00b7}  p m l a r o e tools  [ ] width  1\u{2013}6 color  Shift straight  u undo  \u{00b7}  Esc done", .{ v.tool.label(), color, v.toolWidth() }),
            .normal => blk: {
                const id = v.selectedAnnot() orelse break :blk null;
                const a = self.store().get(id) orelse break :blk null;
                if (a.kind == .freetext) break :blk gtk.printZ(&self.mode_buf, "Text  \u{00b7}  {s}  {s}  {d}pt  {s}  \u{00b7}  e edit  1\u{2013}6 0 color  < > size  B frame  HJKL move  d delete  \u{00b7}  Esc", .{ freetext.family(a.*), colorName(a.color), a.font_size, a.box.label() });
                if (a.kind.drawing()) break :blk gtk.printZ(&self.mode_buf, "{s}  \u{00b7}  {s}  {d} pt  \u{00b7}  1\u{2013}6 color  [ ] width  HJKL move  drag handles to resize  d delete  \u{00b7}  Esc", .{ a.kind.label(), colorName(a.color), a.strokeWidth() });
                if (a.kind.movable()) break :blk gtk.printZ(&self.mode_buf, "{s}  \u{00b7}  1\u{2013}6 color  e note  HJKL move  d delete  \u{00b7}  Esc", .{a.kind.label()});
                break :blk gtk.printZ(&self.mode_buf, "{s}  \u{00b7}  1\u{2013}6 color  e note  d delete  \u{00b7}  Esc", .{a.kind.label()});
            },
        };
    }

    /// Keep the popovers next to what they belong to.
    fn syncPopovers(self: *Pane) void {
        const v = self.viewer;
        if (self.ft_target != .none) {
            if (v.scale != self.ft_scale or v.recolor != self.ft_night) self.ftRestyle();
            c.gtk_widget_queue_allocate(@ptrCast(@alignCast(self.ft_overlay)));
        }
        if (v.mode != .visual) {
            c.gtk_popover_popdown(self.sel_pop);
        } else if (isVisible(self.sel_pop)) {
            if (v.selectionPoint()) |pt| pointTo(self.sel_pop, .{ pt[0], pt[1], 1, 1 });
        }
        if (v.selectedAnnot()) |id| {
            if (isVisible(self.annot_pop)) {
                self.syncAnnotNote(id);
                if (v.annotWidgetRect(id)) |r| pointTo(self.annot_pop, r);
            }
        } else c.gtk_popover_popdown(self.annot_pop);
        switch (self.note_target) {
            .none => {},
            .annot => |id| if (v.annotWidgetRect(id)) |r| pointTo(self.note_pop, r),
            .new => |pp| {
                const pt = v.toWidget(pp.page, pp.x, pp.y);
                const size = annotations.note_size * v.scale;
                pointTo(self.note_pop, .{ pt[0], pt[1], size, size });
            },
        }
    }

    fn openNote(self: *Pane, target: NoteTarget) void {
        switch (target) {
            .annot => |id| if (self.store().get(id)) |a| if (a.kind == .freetext) return self.ftOpen(target),
            else => {},
        }
        var body: []const u8 = "";
        var title: [*:0]const u8 = "New Note";
        switch (target) {
            .none => return,
            .annot => |id| {
                const a = self.store().get(id) orelse return;
                body = a.contents;
                title = if (a.kind == .note) "Note" else "Note on Annotation";
                self.viewer.selectAnnot(id);
            },
            .new => {},
        }
        c.gtk_label_set_text(self.note_title, title);
        c.gtk_text_buffer_set_text(c.gtk_text_view_get_buffer(self.note_view), body.ptr, @intCast(body.len));
        c.gtk_popover_popdown(self.sel_pop);
        c.gtk_popover_popdown(self.annot_pop);
        self.note_target = target;
        self.syncPopovers();
        c.gtk_popover_popup(self.note_pop);
        _ = c.gtk_widget_grab_focus(@ptrCast(@alignCast(self.note_view)));
    }

    fn saveNote(self: *Pane) void {
        const target = self.note_target;
        const buf = c.gtk_text_view_get_buffer(self.note_view);
        var start: c.GtkTextIter = undefined;
        var end: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_bounds(buf, &start, &end);
        const raw = c.gtk_text_buffer_get_text(buf, &start, &end, 0);
        defer c.g_free(raw);
        const body = std.mem.trim(u8, gtk.cstr(raw), " \t\r\n");
        self.note_target = .none;
        c.gtk_popover_popdown(self.note_pop);
        switch (target) {
            .none => return,
            .new => |pp| {
                if (body.len == 0) return;
                const s = annotations.note_size;
                const rect = [1]annotations.Rect{.{ .x1 = pp.x, .y1 = pp.y, .x2 = pp.x + s, .y2 = pp.y + s }};
                const id = self.store().add(.{
                    .kind = .note,
                    .page = pp.page,
                    .color = annotations.colorFor(.note, self.viewer.color_idx),
                    .rects = &rect,
                    .contents = body,
                }) catch return;
                self.viewer.selectAnnot(id);
            },
            .annot => |id| {
                const a = self.store().get(id) orelse return;
                if (std.mem.eql(u8, a.contents, body)) return;
                var updated = a.*;
                updated.contents = body;
                self.store().update(id, updated) catch return;
            },
        }
        self.annotsEdited();
    }

    // ----- viewer and widget callbacks -----

    fn onViewerChanged(ctx: ?*anyopaque) void {
        const self = from(ctx);
        self.pagePill();
        if (self.isActive()) {
            self.win.updateTitle();
            if (self.book != null and self.win.shown_book == self.book) self.win.thumbs.setCurrent(self.viewer.currentPage());
        }
        // Save the position shortly after the view settles, so a crash or kill loses little.
        if (self.save_timeout == 0) self.save_timeout = c.g_timeout_add_seconds(2, &onSaveTimeout, self);
    }

    fn onSaveTimeout(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = from(data);
        self.save_timeout = 0;
        self.saveSession();
        return 0;
    }

    fn onSearchDone(ctx: ?*anyopaque, count: usize) void {
        const self = from(ctx);
        if (count == 0) self.toast("No matches for \u{201c}{s}\u{201d}", .{self.viewer.needle orelse ""});
    }

    fn onAnnotsChanged(ctx: ?*anyopaque) void {
        from(ctx).annotsEdited();
    }

    fn onModeChanged(ctx: ?*anyopaque) void {
        const self = from(ctx);
        if (self.isActive()) self.win.syncDrawBtn();
        self.syncDrawBar();
        self.syncPopovers();
        if (self.modeText()) |t| {
            c.gtk_label_set_text(self.pill_label, t.ptr);
            c.gtk_revealer_set_reveal_child(self.pill, 1);
            self.mode_pill = true;
        } else if (self.mode_pill) {
            self.mode_pill = false;
            c.gtk_revealer_set_reveal_child(self.pill, 0);
        }
    }

    /// Show the draw toolbar in draw mode, with the current tool, color and width.
    fn syncDrawBar(self: *Pane) void {
        const v = self.viewer;
        const drawing = v.mode == .draw;
        c.gtk_revealer_set_reveal_child(self.draw_bar, @intFromBool(drawing));
        c.gtk_widget_set_can_target(@ptrCast(@alignCast(self.draw_bar)), @intFromBool(drawing));
        if (!drawing) return;
        self.draw_syncing = true;
        defer self.draw_syncing = false;
        c.gtk_toggle_button_set_active(self.tool_btns[@intFromEnum(v.tool)], 1);
        for (self.draw_swatches, 0..) |w, i| {
            if (i == v.color_idx and v.tool != .eraser) c.gtk_widget_add_css_class(w, "active") else c.gtk_widget_remove_css_class(w, "active");
        }
        var buf: [16]u8 = undefined;
        c.gtk_label_set_text(self.width_label, gtk.printZ(&buf, "{d} pt", .{v.toolWidth()}));
    }

    fn onToolToggled(btn: ?*c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        if (self.draw_syncing or c.gtk_toggle_button_get_active(btn) == 0) return;
        const raw = @intFromPtr(c.g_object_get_data(@ptrCast(btn), "folio-tool") orelse return);
        self.viewer.setTool(@enumFromInt(raw - 1));
        _ = c.gtk_widget_grab_focus(self.viewer.area);
    }

    fn onDrawAction(btn: ?*c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        const v = self.viewer;
        switch (actionId(btn)) {
            1 => v.stepToolWidth(false),
            2 => v.stepToolWidth(true),
            3 => v.setDrawMode(false),
            else => {},
        }
        _ = c.gtk_widget_grab_focus(v.area);
    }

    fn onViewerMoved(ctx: ?*anyopaque) void {
        from(ctx).syncPopovers();
    }

    fn onSelectionDone(ctx: ?*anyopaque, wx: f64, wy: f64) void {
        const self = from(ctx);
        pointTo(self.sel_pop, .{ wx, wy, 1, 1 });
        c.gtk_popover_popup(self.sel_pop);
        _ = c.gtk_widget_grab_focus(self.viewer.area);
    }

    /// Show the note of an annotation at the top of annot_pop. Text
    /// boxes show their text on the page instead.
    fn syncAnnotNote(self: *Pane, id: u64) void {
        const a = self.store().get(id);
        const body: []const u8 = if (a) |x| (if (x.kind == .freetext) "" else std.mem.trim(u8, x.contents, " \t\r\n")) else "";
        c.gtk_widget_set_visible(@ptrCast(@alignCast(self.annot_note)), @intFromBool(body.len > 0));
        if (body.len == 0) return;
        const z = gpa.dupeSentinel(u8, body, 0) catch return;
        defer gpa.free(z);
        c.gtk_label_set_text(self.annot_note, z.ptr);
    }

    fn onAnnotClicked(ctx: ?*anyopaque, id: u64, wx: f64, wy: f64) void {
        const self = from(ctx);
        const kind: ?annotations.Kind = if (self.store().get(id)) |a| a.kind else null;
        const is_text = kind == .freetext;
        const is_drawing = if (kind) |k| k.drawing() else false;
        for (self.ft_btns) |b| c.gtk_widget_set_visible(b, @intFromBool(is_text));
        for (self.width_btns) |b| c.gtk_widget_set_visible(b, @intFromBool(is_drawing));
        self.syncAnnotNote(id);
        pointTo(self.annot_pop, self.viewer.annotWidgetRect(id) orelse .{ wx, wy, 1, 1 });
        c.gtk_popover_popup(self.annot_pop);
        _ = c.gtk_widget_grab_focus(self.viewer.area);
    }

    fn onNoteRequested(ctx: ?*anyopaque, pp: viewer_mod.PagePoint) void {
        from(ctx).openNote(.{ .new = pp });
    }

    fn onSelAction(btn: ?*c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        const v = self.viewer;
        switch (actionId(btn)) {
            1 => _ = v.annotateSelection(.highlight),
            2 => _ = v.annotateSelection(.underline),
            3 => _ = v.annotateSelection(.strikeout),
            4 => if (v.annotateSelection(.highlight)) |id| return self.openNote(.{ .annot = id }),
            5 => self.copySelection(),
            else => {},
        }
        _ = c.gtk_widget_grab_focus(v.area);
    }

    fn onAnnotAction(btn: ?*c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        const id = self.viewer.selectedAnnot() orelse return;
        switch (actionId(btn)) {
            1 => return self.openNote(.{ .annot = id }),
            2 => self.deleteAnnot(id),
            3 => _ = self.ftStyle(id, .smaller),
            4 => _ = self.ftStyle(id, .larger),
            5 => _ = self.ftStyle(id, .box),
            6 => return self.chooseFont(id),
            7 => _ = self.widthAnnot(id, false),
            8 => _ = self.widthAnnot(id, true),
            else => {},
        }
        _ = c.gtk_widget_grab_focus(self.viewer.area);
    }

    fn onSwatch(btn: ?*c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        const v = self.viewer;
        const idx = actionId(btn) -| 1;
        if (v.mode == .visual) {
            v.setColor(idx);
            _ = v.annotateSelection(.highlight);
        } else if (v.selectedAnnot()) |id| self.recolorAnnot(id, idx) else v.setColor(idx);
        _ = c.gtk_widget_grab_focus(v.area);
    }

    fn onNoteSave(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        from(data).saveNote();
    }

    fn onNoteCancel(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        c.gtk_popover_popdown(from(data).note_pop);
    }

    fn onNoteClosed(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        self.note_target = .none;
        _ = c.gtk_widget_grab_focus(self.viewer.area);
    }

    fn onNoteKey(_: ?*anyopaque, keyval: c_uint, _: c_uint, mods: c.GdkModifierType, data: ?*anyopaque) callconv(.c) c.gboolean {
        if ((keyval == c.GDK_KEY_Return or keyval == c.GDK_KEY_KP_Enter) and mods & c.GDK_CONTROL_MASK != 0) {
            from(data).saveNote();
            return 1;
        }
        return 0;
    }

    fn onFocusEnter(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        self.win.setActive(self);
    }

    fn onPressed(_: ?*anyopaque, _: c_int, _: f64, _: f64, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        self.win.setActive(self);
    }

    fn onDrop(_: ?*anyopaque, value: ?*const c.GValue, _: f64, _: f64, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = from(data);
        const obj = c.g_value_get_object(value) orelse return 0;
        self.win.setActive(self);
        self.openFile(@ptrCast(@alignCast(obj)), null);
        return 1;
    }
};

/// A window: header bar, sidebar, tabs and the command bar.
const Reader = struct {
    window: *c.GtkWindow,
    toasts: *c.AdwToastOverlay,
    split: *c.AdwOverlaySplitView,
    toolbar: *c.AdwToolbarView,
    header: *c.GtkWidget,
    title: *c.AdwWindowTitle,
    tab_bar: *c.AdwTabBar,
    /// The tab bar is the title widget of the header bar.
    tabs_in_header: bool = false,
    /// Title widget while the tabs are in the header bar: window controls,
    /// header buttons and the tab bar in one row, so the tabs fill the
    /// space between the buttons instead of being centered.
    header_box: *c.GtkBox,
    /// Header buttons packed at the start, left to right.
    start_btns: [3]*c.GtkWidget,
    /// Header buttons packed at the end, in packing order (right to left).
    end_btns: [4]*c.GtkWidget,
    recolor_btn: *c.GtkToggleButton,
    draw_btn: *c.GtkToggleButton,
    tab_view: *c.AdwTabView,

    outline_stack: *c.GtkStack,
    outline_list: *c.GtkListBox,
    side_stack: *c.AdwViewStack,
    annot_stack: *c.GtkStack,
    annot_list: *c.GtkListBox,
    mark_stack: *c.GtkStack,
    mark_list: *c.GtkListBox,
    /// Page thumbnails in the sidebar.
    thumbs: *Thumbs,
    /// Annotation id of each list row.
    annot_ids: std.ArrayList(u64) = .empty,
    /// Book whose outline and annotations the sidebar shows.
    shown_book: ?*Book = null,

    bar: *c.GtkRevealer,
    bar_prompt: *c.GtkLabel,
    bar_entry: *c.GtkWidget,
    bar_hint: *c.GtkLabel,
    bar_mode: BarMode = .command,
    bar_open: bool = false,

    keys: keymap.Keymap = .{},
    /// The pill shows a pending key sequence.
    pending_pill: bool = false,
    chrome: bool = true,
    active: ?*Pane = null,
    closing: bool = false,
    close_idle: c_uint = 0,

    fn create(app: ?*c.GtkApplication) !*Reader {
        const self = try gpa.create(Reader);
        errdefer gpa.destroy(self);

        const win: *c.GtkWindow = @ptrCast(c.adw_application_window_new(app));
        c.gtk_window_set_default_size(win, 1080, 860);
        c.gtk_window_set_title(win, "Folio");

        // Sidebar: document outline.
        const outline_list: *c.GtkListBox = @ptrCast(c.gtk_list_box_new());
        gtk.addClass(outline_list, "navigation-sidebar");
        gtk.addClass(outline_list, "outline");
        const outline_scroll = c.gtk_scrolled_window_new();
        c.gtk_scrolled_window_set_policy(@ptrCast(@alignCast(outline_scroll)), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
        c.gtk_scrolled_window_set_child(@ptrCast(@alignCast(outline_scroll)), @ptrCast(@alignCast(outline_list)));
        const no_outline = c.adw_status_page_new();
        c.adw_status_page_set_icon_name(@ptrCast(@alignCast(no_outline)), "view-list-bullet-symbolic");
        c.adw_status_page_set_title(@ptrCast(@alignCast(no_outline)), "No Outline");
        c.adw_status_page_set_description(@ptrCast(@alignCast(no_outline)), "This document has no table of contents");
        gtk.addClass(no_outline, "compact");
        const outline_stack: *c.GtkStack = @ptrCast(c.gtk_stack_new());
        _ = c.gtk_stack_add_named(outline_stack, outline_scroll, "list");
        _ = c.gtk_stack_add_named(outline_stack, no_outline, "empty");
        c.gtk_stack_set_visible_child_name(outline_stack, "empty");
        // Sidebar: annotations.
        const annot_list: *c.GtkListBox = @ptrCast(c.gtk_list_box_new());
        gtk.addClass(annot_list, "navigation-sidebar");
        gtk.addClass(annot_list, "annot-list");
        const annot_scroll = c.gtk_scrolled_window_new();
        c.gtk_scrolled_window_set_policy(@ptrCast(@alignCast(annot_scroll)), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
        c.gtk_scrolled_window_set_child(@ptrCast(@alignCast(annot_scroll)), @ptrCast(@alignCast(annot_list)));
        const no_annots = c.adw_status_page_new();
        c.adw_status_page_set_icon_name(@ptrCast(@alignCast(no_annots)), "document-edit-symbolic");
        c.adw_status_page_set_title(@ptrCast(@alignCast(no_annots)), "No Annotations");
        c.adw_status_page_set_description(@ptrCast(@alignCast(no_annots)), "Press v to select text, c to add a note or D to draw");
        gtk.addClass(no_annots, "compact");
        const annot_stack: *c.GtkStack = @ptrCast(c.gtk_stack_new());
        _ = c.gtk_stack_add_named(annot_stack, annot_scroll, "list");
        _ = c.gtk_stack_add_named(annot_stack, no_annots, "empty");
        c.gtk_stack_set_visible_child_name(annot_stack, "empty");
        // Sidebar: bookmarks.
        const mark_list: *c.GtkListBox = @ptrCast(c.gtk_list_box_new());
        gtk.addClass(mark_list, "navigation-sidebar");
        gtk.addClass(mark_list, "outline");
        const mark_scroll = c.gtk_scrolled_window_new();
        c.gtk_scrolled_window_set_policy(@ptrCast(@alignCast(mark_scroll)), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
        c.gtk_scrolled_window_set_child(@ptrCast(@alignCast(mark_scroll)), @ptrCast(@alignCast(mark_list)));
        const no_marks = c.adw_status_page_new();
        c.adw_status_page_set_icon_name(@ptrCast(@alignCast(no_marks)), "user-bookmarks-symbolic");
        c.adw_status_page_set_title(@ptrCast(@alignCast(no_marks)), "No Bookmarks");
        c.adw_status_page_set_description(@ptrCast(@alignCast(no_marks)), "Press M to bookmark this place or m and a letter to mark it");
        gtk.addClass(no_marks, "compact");
        const mark_stack: *c.GtkStack = @ptrCast(c.gtk_stack_new());
        _ = c.gtk_stack_add_named(mark_stack, mark_scroll, "list");
        _ = c.gtk_stack_add_named(mark_stack, no_marks, "empty");
        c.gtk_stack_set_visible_child_name(mark_stack, "empty");

        const side_stack: *c.AdwViewStack = @ptrCast(c.adw_view_stack_new());
        gtk.addClass(side_stack, "side-content");
        gtk.addClass(side_stack, "side-pane");
        _ = c.adw_view_stack_add_titled_with_icon(side_stack, @ptrCast(@alignCast(outline_stack)), "contents", "Contents", "view-list-bullet-symbolic");
        const thumbs = try Thumbs.create(gpa, 104);
        errdefer thumbs.destroy();
        _ = c.adw_view_stack_add_titled_with_icon(side_stack, thumbs.area, "pages", "Pages", "view-grid-symbolic");
        _ = c.adw_view_stack_add_titled_with_icon(side_stack, @ptrCast(@alignCast(mark_stack)), "bookmarks", "Bookmarks", "user-bookmarks-symbolic");
        _ = c.adw_view_stack_add_titled_with_icon(side_stack, @ptrCast(@alignCast(annot_stack)), "annotations", "Notes", "document-edit-symbolic");
        const switcher = c.adw_view_switcher_new();
        c.adw_view_switcher_set_stack(@ptrCast(@alignCast(switcher)), side_stack);
        c.adw_view_switcher_set_policy(@ptrCast(@alignCast(switcher)), c.ADW_VIEW_SWITCHER_POLICY_NARROW);
        gtk.addClass(switcher, "side-switcher");
        const side_view = c.adw_toolbar_view_new();
        const side_header = c.adw_header_bar_new();
        c.adw_header_bar_set_title_widget(@ptrCast(@alignCast(side_header)), switcher);
        c.adw_toolbar_view_add_top_bar(@ptrCast(@alignCast(side_view)), side_header);
        c.adw_toolbar_view_set_content(@ptrCast(@alignCast(side_view)), @ptrCast(@alignCast(side_stack)));
        // Let the shadow of the sidebar content reach past the sidebar.
        var clip: ?*c.GtkWidget = c.gtk_widget_get_parent(@ptrCast(@alignCast(side_stack)));
        while (clip) |w| : (clip = c.gtk_widget_get_parent(w)) {
            c.gtk_widget_set_overflow(w, c.GTK_OVERFLOW_VISIBLE);
            if (w == side_view) break;
        }

        const split: *c.AdwOverlaySplitView = @ptrCast(c.adw_overlay_split_view_new());
        c.adw_overlay_split_view_set_sidebar(split, side_view);
        c.adw_overlay_split_view_set_show_sidebar(split, 0);
        c.adw_overlay_split_view_set_max_sidebar_width(split, 340);
        // Header bar.
        const title: *c.AdwWindowTitle = @ptrCast(c.adw_window_title_new("Folio", ""));
        // Kept while the tab bar takes its place.
        _ = c.g_object_ref(title);
        const header = c.adw_header_bar_new();
        c.adw_header_bar_set_title_widget(@ptrCast(@alignCast(header)), @ptrCast(@alignCast(title)));

        const side_btn = c.gtk_toggle_button_new();
        c.gtk_button_set_icon_name(@ptrCast(@alignCast(side_btn)), "sidebar-show-symbolic");
        c.gtk_widget_set_tooltip_text(side_btn, "Contents (t)");
        _ = c.g_object_bind_property(@ptrCast(@alignCast(split)), "show-sidebar", @ptrCast(@alignCast(side_btn)), "active", c.G_BINDING_BIDIRECTIONAL | c.G_BINDING_SYNC_CREATE);
        c.adw_header_bar_pack_start(@ptrCast(@alignCast(header)), side_btn);

        const open_btn = c.gtk_button_new_from_icon_name("document-open-symbolic");
        c.gtk_widget_set_tooltip_text(open_btn, "Open (o)");
        c.gtk_actionable_set_action_name(@ptrCast(@alignCast(open_btn)), "win.open");
        c.adw_header_bar_pack_start(@ptrCast(@alignCast(header)), open_btn);

        const tab_btn = c.gtk_button_new_from_icon_name("tab-new-symbolic");
        c.gtk_widget_set_tooltip_text(tab_btn, "New Tab (Ctrl+T)");
        c.gtk_actionable_set_action_name(@ptrCast(@alignCast(tab_btn)), "win.new-tab");
        c.adw_header_bar_pack_start(@ptrCast(@alignCast(header)), tab_btn);

        const menu = c.g_menu_new();
        const file_section = c.g_menu_new();
        c.g_menu_append(file_section, "Open…", "win.open");
        c.g_menu_append(file_section, "Reload", "win.reload");
        c.g_menu_append_section(menu, null, @ptrCast(@alignCast(file_section)));
        const pane_section = c.g_menu_new();
        c.g_menu_append(pane_section, "New Tab", "win.new-tab");
        c.g_menu_append(pane_section, "Split Side by Side", "win.vsplit");
        c.g_menu_append(pane_section, "Split Top and Bottom", "win.split");
        c.g_menu_append(pane_section, "Close Pane", "win.close-pane");
        c.g_menu_append_section(menu, null, @ptrCast(@alignCast(pane_section)));
        c.g_object_unref(pane_section);
        const help_section = c.g_menu_new();
        c.g_menu_append(help_section, "Keyboard Shortcuts", "win.help");
        c.g_menu_append(help_section, "About Folio", "win.about");
        c.g_menu_append_section(menu, null, @ptrCast(@alignCast(help_section)));
        const menu_btn = c.gtk_menu_button_new();
        c.gtk_menu_button_set_icon_name(@ptrCast(@alignCast(menu_btn)), "open-menu-symbolic");
        c.gtk_menu_button_set_menu_model(@ptrCast(@alignCast(menu_btn)), @ptrCast(@alignCast(menu)));
        c.gtk_menu_button_set_primary(@ptrCast(@alignCast(menu_btn)), 1);
        c.gtk_widget_set_tooltip_text(menu_btn, "Main Menu");
        c.g_object_unref(file_section);
        c.g_object_unref(help_section);
        c.g_object_unref(menu);
        c.adw_header_bar_pack_end(@ptrCast(@alignCast(header)), menu_btn);

        const recolor_btn = c.gtk_toggle_button_new();
        c.gtk_button_set_icon_name(@ptrCast(@alignCast(recolor_btn)), "weather-clear-night-symbolic");
        c.gtk_widget_set_tooltip_text(recolor_btn, "Night Mode (i)");
        c.adw_header_bar_pack_end(@ptrCast(@alignCast(header)), recolor_btn);

        const search_btn = c.gtk_button_new_from_icon_name("system-search-symbolic");
        c.gtk_widget_set_tooltip_text(search_btn, "Search (/)");
        c.adw_header_bar_pack_end(@ptrCast(@alignCast(header)), search_btn);

        const draw_btn = c.gtk_toggle_button_new();
        c.gtk_button_set_icon_name(@ptrCast(@alignCast(draw_btn)), "document-edit-symbolic");
        c.gtk_widget_set_tooltip_text(draw_btn, "Draw (D)");
        c.adw_header_bar_pack_end(@ptrCast(@alignCast(header)), draw_btn);
        // Tabs.
        const tab_view: *c.AdwTabView = @ptrCast(c.adw_tab_view_new());
        _ = c.g_object_ref(tab_view);
        const tab_bar: *c.AdwTabBar = @ptrCast(c.adw_tab_bar_new());
        c.adw_tab_bar_set_view(tab_bar, tab_view);
        c.adw_tab_bar_set_autohide(tab_bar, 1);
        const header_box: *c.GtkBox = @ptrCast(@alignCast(c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6)));
        _ = c.g_object_ref_sink(header_box);
        c.gtk_widget_set_hexpand(@ptrCast(header_box), 1);
        for ([2]c.GtkPackType{ c.GTK_PACK_START, c.GTK_PACK_END }) |side| {
            const ctl = c.gtk_window_controls_new(side);
            _ = c.g_object_bind_property(ctl, "empty", ctl, "visible", c.G_BINDING_SYNC_CREATE | c.G_BINDING_INVERT_BOOLEAN);
            c.gtk_box_append(header_box, ctl);
        }
        const overlay = c.gtk_overlay_new();
        c.gtk_overlay_set_child(@ptrCast(@alignCast(overlay)), @ptrCast(@alignCast(tab_view)));

        const bar_prompt: *c.GtkLabel = @ptrCast(c.gtk_label_new(":"));
        gtk.addClass(bar_prompt, "prompt");
        const bar_entry = c.gtk_text_new();
        c.gtk_widget_set_hexpand(bar_entry, 1);
        const bar_row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
        c.gtk_box_append(@ptrCast(@alignCast(bar_row)), @ptrCast(@alignCast(bar_prompt)));
        c.gtk_box_append(@ptrCast(@alignCast(bar_row)), bar_entry);
        const bar_hint: *c.GtkLabel = @ptrCast(c.gtk_label_new(""));
        gtk.addClass(bar_hint, "hint");
        gtk.addClass(bar_hint, "dim-label");
        c.gtk_label_set_xalign(bar_hint, 0);
        c.gtk_label_set_ellipsize(bar_hint, c.PANGO_ELLIPSIZE_END);
        const bar_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4);
        gtk.addClass(bar_box, "command-bar");
        c.gtk_box_append(@ptrCast(@alignCast(bar_box)), bar_row);
        c.gtk_box_append(@ptrCast(@alignCast(bar_box)), @ptrCast(@alignCast(bar_hint)));
        const bar: *c.GtkRevealer = @ptrCast(c.gtk_revealer_new());
        c.gtk_revealer_set_transition_type(bar, c.GTK_REVEALER_TRANSITION_TYPE_SLIDE_UP);
        c.gtk_revealer_set_transition_duration(bar, 160);
        c.gtk_revealer_set_child(bar, bar_box);
        c.gtk_widget_set_halign(@ptrCast(@alignCast(bar)), c.GTK_ALIGN_CENTER);
        c.gtk_widget_set_valign(@ptrCast(@alignCast(bar)), c.GTK_ALIGN_END);
        c.gtk_widget_set_margin_bottom(@ptrCast(@alignCast(bar)), 28);
        c.gtk_widget_set_size_request(@ptrCast(@alignCast(bar)), 560, -1);
        c.gtk_overlay_add_overlay(@ptrCast(@alignCast(overlay)), @ptrCast(@alignCast(bar)));
        const toolbar: *c.AdwToolbarView = @ptrCast(c.adw_toolbar_view_new());
        c.adw_toolbar_view_set_top_bar_style(toolbar, c.ADW_TOOLBAR_RAISED);
        c.adw_toolbar_view_add_top_bar(toolbar, header);
        c.adw_toolbar_view_add_top_bar(toolbar, @ptrCast(@alignCast(tab_bar)));
        // Toasts cover the page area like the command bar, so they line up with it.
        const toasts: *c.AdwToastOverlay = @ptrCast(c.adw_toast_overlay_new());
        c.adw_toast_overlay_set_child(toasts, overlay);
        c.adw_toolbar_view_set_content(toolbar, @ptrCast(@alignCast(toasts)));
        c.adw_overlay_split_view_set_content(split, @ptrCast(@alignCast(toolbar)));
        c.adw_application_window_set_content(@ptrCast(@alignCast(win)), @ptrCast(@alignCast(split)));

        self.* = .{
            .window = win,
            .toasts = toasts,
            .split = split,
            .toolbar = toolbar,
            .header = header,
            .title = title,
            .tab_bar = tab_bar,
            .header_box = header_box,
            .start_btns = .{ side_btn, open_btn, tab_btn },
            .end_btns = .{ menu_btn, recolor_btn, search_btn, draw_btn },
            .recolor_btn = @ptrCast(@alignCast(recolor_btn)),
            .draw_btn = @ptrCast(@alignCast(draw_btn)),
            .tab_view = tab_view,
            .outline_stack = outline_stack,
            .outline_list = outline_list,
            .side_stack = side_stack,
            .annot_stack = annot_stack,
            .annot_list = annot_list,
            .mark_stack = mark_stack,
            .mark_list = mark_list,
            .thumbs = thumbs,
            .bar = bar,
            .bar_prompt = bar_prompt,
            .bar_entry = bar_entry,
            .bar_hint = bar_hint,
        };
        c.gtk_toggle_button_set_active(self.recolor_btn, @intFromBool(nightStart()));
        thumbs.listener = .{ .ctx = self, .activate = &onThumbActivate };
        thumbs.setRecolor(nightStart());
        const st = uiStyle();
        thumbs.setStyle(st.dark, st.accent);

        gtk.connect(outline_list, "row-activated", &onOutlineActivated, self);
        gtk.connect(annot_list, "row-activated", &onAnnotActivated, self);
        gtk.connect(mark_list, "row-activated", &onBookmarkActivated, self);
        gtk.connect(recolor_btn, "toggled", &onRecolorToggled, self);
        gtk.connect(search_btn, "clicked", &onSearchClicked, self);
        gtk.connect(draw_btn, "toggled", &onDrawToggled, self);
        gtk.connect(bar_entry, "changed", &onBarChanged, self);
        gtk.connect(bar_entry, "activate", &onBarActivate, self);
        gtk.connect(tab_view, "close-page", &onClosePage, self);
        gtk.connect(tab_view, "page-attached", &onPageAttached, self);
        gtk.connect(tab_view, "page-detached", &onPageDetached, self);
        gtk.connect(tab_view, "create-window", &onCreateWindow, self);
        gtk.connect(tab_view, "notify::selected-page", &onSelectedPage, self);
        gtk.connect(tab_view, "notify::n-pages", &onNPages, self);
        gtk.connect(win, "close-request", &onCloseRequest, self);
        gtk.connect(win, "destroy", &onDestroy, self);

        const keys = c.gtk_event_controller_key_new();
        c.gtk_event_controller_set_propagation_phase(keys, c.GTK_PHASE_CAPTURE);
        gtk.connect(keys, "key-pressed", &onKeyPressed, self);
        c.gtk_widget_add_controller(@ptrCast(@alignCast(win)), keys);

        self.addAction("open", &actOpen);
        self.addAction("reload", &actReload);
        self.addAction("help", &actHelp);
        self.addAction("about", &actAbout);
        self.addAction("new-tab", &actNewTab);
        self.addAction("vsplit", &actVsplit);
        self.addAction("split", &actSplit);
        self.addAction("close-pane", &actClosePane);

        try readers.append(gpa, self);
        if (config_notice_len > 0) {
            self.toast("{s}", .{config_notice[0..config_notice_len]});
            config_notice_len = 0;
        }
        return self;
    }

    fn addAction(self: *Reader, name: [*:0]const u8, handler: anytype) void {
        const action = c.g_simple_action_new(name, null);
        gtk.connect(action, "activate", handler, self);
        c.g_action_map_add_action(@ptrCast(@alignCast(self.window)), @ptrCast(@alignCast(action)));
        c.g_object_unref(action);
    }

    fn from(data: ?*anyopaque) *Reader {
        return @ptrCast(@alignCast(data));
    }

    fn activeBook(self: *Reader) ?*Book {
        return if (self.active) |p| p.book else null;
    }

    fn focusActive(self: *Reader) void {
        if (self.active) |p| p.grabFocus();
    }

    /// Point the Pages sidebar at the book it should show.
    fn syncThumbs(self: *Reader) void {
        const b = self.shown_book;
        self.thumbs.setDocument(if (b) |x| &x.doc else null, if (b) |x| &x.store else null, if (b) |x| &x.bookmarks else null);
        if (self.active) |p| if (p.book != null and p.book == b) self.thumbs.setCurrent(p.viewer.currentPage());
    }

    fn onThumbActivate(ctx: ?*anyopaque, page: usize) void {
        const self = from(ctx);
        const p = self.active orelse return;
        if (p.book == null) return;
        p.closeOverview(false);
        p.viewer.gotoPage(page);
        if (c.adw_overlay_split_view_get_collapsed(self.split) != 0) self.hideOutline();
    }

    fn thumbsFocused(self: *Reader, t: *Thumbs) bool {
        const focus = c.gtk_window_get_focus(self.window) orelse return false;
        return focus == t.area;
    }

    /// Keys of a thumbnail grid; returns false for actions it leaves to
    /// the pane.
    fn thumbsAction(self: *Reader, p: *Pane, t: *Thumbs, a: keymap.Action) bool {
        const overview = p.overview_shown and p.overview == t;
        const screen: i64 = @intCast(t.screenRows());
        const half: i64 = @max(1, @divTrunc(screen, 2));
        switch (a) {
            .scroll_down => |n| t.moveRows(n),
            .scroll_up => |n| t.moveRows(-@as(i64, n)),
            .scroll_right => |n| t.moveCursor(n),
            .scroll_left => |n| t.moveCursor(-@as(i64, n)),
            .next_page => |n| t.moveCursor(n),
            .prev_page => |n| t.moveCursor(-@as(i64, n)),
            .half_down => |n| t.moveRows(half * n),
            .half_up => |n| t.moveRows(-half * n),
            .screen_down => |n| t.moveRows(screen * n),
            .screen_up => |n| t.moveRows(-screen * n),
            .first_page => t.cursorTo(0),
            .last_page => t.cursorTo(t.count() -| 1),
            .goto_page => |n| {
                t.cursorTo(n -| 1);
                t.activateCursor();
            },
            .zoom_in => |n| t.zoom(std.math.pow(f64, 1.15, f(n))),
            .zoom_out => |n| t.zoom(std.math.pow(f64, 1.15, -f(n))),
            .escape => if (overview) p.closeOverview(true) else self.hideOutline(),
            .toggle_overview => if (overview) p.closeOverview(true) else return false,
            .toggle_pages => if (overview) return false else self.hideOutline(),
            // Actions on the page itself: go back to it first.
            .visual, .add_note, .add_text, .draw, .search, .search_next, .search_prev, .fit_width, .fit_page, .zoom_reset, .delete_annot, .edit_annot => {
                if (overview) p.closeOverview(true) else self.focusActive();
                return false;
            },
            else => return false,
        }
        return true;
    }

    fn outline(self: *Reader) []document.OutlineItem {
        return if (self.shown_book) |b| b.outline else &.{};
    }

    // ----- panes -----

    fn setActive(self: *Reader, p: *Pane) void {
        focus_clock += 1;
        p.focus_time = focus_clock;
        if (self.active == p) return;
        const old = self.active;
        self.active = p;
        if (old) |o| o.updateChrome();
        p.updateChrome();
        if (p.tab) |t| if (c.adw_tab_view_get_selected_page(self.tab_view) != t) c.adw_tab_view_set_selected_page(self.tab_view, t);
        self.paneChanged();
    }

    /// Bring the window chrome in line with the active pane.
    fn paneChanged(self: *Reader) void {
        const p = self.active orelse return;
        if (self.shown_book != p.book) {
            self.shown_book = p.book;
            self.loadOutline();
            self.rebuildAnnotList();
            self.rebuildBookmarkList();
            self.syncThumbs();
        } else if (p.book != null) self.thumbs.setCurrent(p.viewer.currentPage());
        self.updateTitle();
        self.syncDrawBtn();
        if (p.tab) |t| self.updateTabTitle(t);
    }

    /// The most recently used pane of a tab.
    fn recentPane(_: *Reader, tab: *c.AdwTabPage) ?*Pane {
        var best: ?*Pane = null;
        for (panes.items) |p| {
            if (p.tab != tab) continue;
            if (best == null or p.focus_time > best.?.focus_time) best = p;
        }
        return best;
    }

    fn updateTabTitle(self: *Reader, tab: *c.AdwTabPage) void {
        const p = self.recentPane(tab) orelse return;
        c.adw_tab_page_set_title(tab, if (p.book) |b| b.title else "New Tab");
    }

    fn refreshTab(self: *Reader, tab: *c.AdwTabPage) void {
        for (panes.items) |p| if (p.tab == tab) p.updateChrome();
        self.updateTabTitle(tab);
    }

    fn newTab(self: *Reader) ?*Pane {
        const p = Pane.create(self) catch return null;
        const holder = c.adw_bin_new();
        c.adw_bin_set_child(@ptrCast(@alignCast(holder)), p.root);
        const page = c.adw_tab_view_append(self.tab_view, holder);
        p.tab = page;
        c.adw_tab_view_set_selected_page(self.tab_view, page);
        self.setActive(p);
        self.refreshTab(page.?);
        p.grabFocus();
        return p;
    }

    /// Open a file from the command line or another instance.
    fn openInTab(self: *Reader, file: *c.GFile) void {
        if (self.active) |p| if (p.book == null and !p.isSplit()) return p.openFile(file, null);
        const p = self.newTab() orelse return;
        p.openFile(file, null);
        if (p.book == null) c.adw_tab_view_close_page(self.tab_view, p.tab.?);
    }

    fn tabNew(self: *Reader, path: ?[]const u8) void {
        const p = self.newTab() orelse return;
        if (path) |s| {
            p.openPath(s);
            if (p.book == null) c.adw_tab_view_close_page(self.tab_view, p.tab.?);
        } else self.openDialog();
    }

    fn cycleTab(self: *Reader, n: i64) void {
        const count: i64 = c.adw_tab_view_get_n_pages(self.tab_view);
        if (count < 2) return;
        const sel = c.adw_tab_view_get_selected_page(self.tab_view) orelse return;
        const pos: i64 = c.adw_tab_view_get_page_position(self.tab_view, sel);
        const next = @mod(pos + n, count);
        c.adw_tab_view_set_selected_page(self.tab_view, c.adw_tab_view_get_nth_page(self.tab_view, @intCast(next)));
    }

    fn gotoTab(self: *Reader, n: u32) void {
        const count: u32 = @intCast(c.adw_tab_view_get_n_pages(self.tab_view));
        if (n < 1 or n > count) return self.toast("No tab {d}; the window has {d}", .{ n, count });
        c.adw_tab_view_set_selected_page(self.tab_view, c.adw_tab_view_get_nth_page(self.tab_view, @intCast(n - 1)));
    }

    /// Split pane in two; the new pane shows the same book and view.
    fn splitPane(self: *Reader, pane: *Pane, orient: c.GtkOrientation) ?*Pane {
        const tab = pane.tab orelse return null;
        const old = pane.root;
        const parent = c.gtk_widget_get_parent(old) orelse return null;
        const np = Pane.create(self) catch return null;
        np.tab = tab;
        const size = if (orient == c.GTK_ORIENTATION_HORIZONTAL) c.gtk_widget_get_width(old) else c.gtk_widget_get_height(old);
        const paned_w: *c.GtkWidget = @ptrCast(@alignCast(c.gtk_paned_new(orient)));
        const paned: *c.GtkPaned = @ptrCast(@alignCast(paned_w));
        setSlot(parent, old, paned_w);
        c.gtk_paned_set_start_child(paned, old);
        c.gtk_paned_set_end_child(paned, np.root);
        c.gtk_paned_set_shrink_start_child(paned, 0);
        c.gtk_paned_set_shrink_end_child(paned, 0);
        c.gtk_paned_set_position(paned, @divTrunc(size, 2));
        if (pane.book) |b| {
            b.refs += 1;
            np.attach(b, pane.viewer.state());
        }
        self.setActive(np);
        self.refreshTab(tab);
        np.grabFocus();
        return np;
    }

    fn splitPath(self: *Reader, pane: *Pane, orient: c.GtkOrientation, path: ?[]const u8) void {
        const np = self.splitPane(pane, orient) orelse return;
        if (path) |s| np.openPath(s);
    }

    /// Close a pane; the last pane of a tab closes the tab.
    fn closePane(self: *Reader, pane: *Pane) void {
        const tab = pane.tab orelse return;
        const root = pane.root;
        const parent = c.gtk_widget_get_parent(root) orelse return;
        if (!isPaned(parent)) return c.adw_tab_view_close_page(self.tab_view, tab);
        const paned: *c.GtkPaned = @ptrCast(@alignCast(parent));
        const start = c.gtk_paned_get_start_child(paned);
        const sibling: *c.GtkWidget = @ptrCast(@alignCast(if (start == root) c.gtk_paned_get_end_child(paned) else start));
        pane.deinit();
        _ = c.g_object_ref(sibling);
        if (start == sibling) c.gtk_paned_set_start_child(paned, null) else c.gtk_paned_set_end_child(paned, null);
        setSlot(c.gtk_widget_get_parent(parent).?, parent, sibling);
        c.g_object_unref(sibling);
        if (self.recentPane(tab)) |p| {
            self.setActive(p);
            p.grabFocus();
        }
        self.refreshTab(tab);
    }

    /// Close every other pane of the tab.
    fn onlyPane(self: *Reader, pane: *Pane) void {
        const tab = pane.tab orelse return;
        if (!pane.isSplit()) return;
        var i: usize = 0;
        while (i < panes.items.len) {
            const p = panes.items[i];
            if (p != pane and p.tab == tab) {
                p.deinit();
                continue;
            }
            i += 1;
        }
        const holder: *c.GtkWidget = @ptrCast(@alignCast(c.adw_tab_page_get_child(tab)));
        setSlot(c.gtk_widget_get_parent(pane.root).?, pane.root, null);
        c.adw_bin_set_child(@ptrCast(@alignCast(holder)), pane.root);
        self.setActive(pane);
        self.refreshTab(tab);
        pane.grabFocus();
    }

    fn paneOp(self: *Reader, p: *Pane, op: keymap.PaneOp) void {
        switch (op) {
            .vsplit => _ = self.splitPane(p, c.GTK_ORIENTATION_HORIZONTAL),
            .split => _ = self.splitPane(p, c.GTK_ORIENTATION_VERTICAL),
            .left, .down, .up, .right => self.focusDirection(p, op),
            .next => self.cyclePane(p, 1),
            .prev => self.cyclePane(p, -1),
            .close => self.closePane(p),
            .only => self.onlyPane(p),
            .equalize => {
                const tab = p.tab orelse return;
                const holder: *c.GtkWidget = @ptrCast(@alignCast(c.adw_tab_page_get_child(tab)));
                const top = c.adw_bin_get_child(@ptrCast(@alignCast(holder))) orelse return;
                equalize(top, @floatFromInt(c.gtk_widget_get_width(holder)), @floatFromInt(c.gtk_widget_get_height(holder)));
            },
        }
    }

    /// Move to the nearest pane in a direction, as Ctrl-w h/j/k/l in Vim.
    fn focusDirection(self: *Reader, pane: *Pane, op: keymap.PaneOp) void {
        const tab = pane.tab orelse return;
        const holder: *c.GtkWidget = @ptrCast(@alignCast(c.adw_tab_page_get_child(tab)));
        const cur = bounds(pane.root, holder) orelse return;
        var best: ?*Pane = null;
        var best_dist: f32 = std.math.inf(f32);
        for (panes.items) |p| {
            if (p == pane or p.tab != tab) continue;
            const r = bounds(p.root, holder) orelse continue;
            const dist: f32 = switch (op) {
                .left => cur[0] - r[2],
                .right => r[0] - cur[2],
                .up => cur[1] - r[3],
                .down => r[1] - cur[3],
                else => return,
            };
            const overlap = if (op == .left or op == .right) @min(cur[3], r[3]) - @max(cur[1], r[1]) else @min(cur[2], r[2]) - @max(cur[0], r[0]);
            if (dist < -4 or overlap <= 0) continue;
            const tie = @abs(dist - best_dist) <= 1;
            if ((!tie and dist < best_dist) or (tie and p.focus_time > best.?.focus_time)) {
                best = p;
                best_dist = dist;
            }
        }
        const target = best orelse return;
        self.setActive(target);
        target.grabFocus();
    }

    fn cyclePane(self: *Reader, pane: *Pane, dir: i64) void {
        const tab = pane.tab orelse return;
        const holder: *c.GtkWidget = @ptrCast(@alignCast(c.adw_tab_page_get_child(tab)));
        var leaves: [64]*c.GtkWidget = undefined;
        var n: usize = 0;
        collectLeaves(c.adw_bin_get_child(@ptrCast(@alignCast(holder))), &leaves, &n);
        if (n < 2) return;
        const i = std.mem.indexOfScalar(*c.GtkWidget, leaves[0..n], pane.root) orelse return;
        const next = leaves[@intCast(@mod(@as(i64, @intCast(i)) + dir, @as(i64, @intCast(n))))];
        for (panes.items) |p| if (p.root == next) {
            self.setActive(p);
            p.grabFocus();
            return;
        };
    }

    // ----- documents -----

    fn reload(self: *Reader) void {
        const book = self.activeBook() orelse return self.toast("No document to reload", .{});
        var states: std.ArrayList(struct { pane: *Pane, st: layout.ViewState }) = .empty;
        defer states.deinit(gpa);
        for (panes.items) |p| if (p.book == book) {
            p.saveSession();
            states.append(gpa, .{ .pane = p, .st = p.viewer.state() }) catch {};
            p.detachViewer();
        };
        var err: ?*c.GError = null;
        defer if (err) |e| c.g_error_free(e);
        const ok = if (book.reopen(&err)) true else |_| false;
        for (states.items) |s| s.pane.reattach(s.st);
        for (readers.items) |r| if (r.shown_book == book) {
            r.loadOutline();
            r.rebuildAnnotList();
            r.updateTitle();
            r.syncThumbs();
        };
        for (panes.items) |p| if (p.book == book) p.updateChrome();
        if (!ok) return self.toast("Could not reload: {s}", .{if (err) |e| gtk.cstr(e.message) else "unknown error"});
        if (book.notice) |n| {
            self.toast("{s}", .{n});
            book.notice = null;
        } else self.toast("Reloaded", .{});
    }

    fn openDialog(self: *Reader) void {
        const dialog = c.gtk_file_dialog_new();
        defer c.g_object_unref(dialog);
        c.gtk_file_dialog_set_title(dialog, "Open Document");
        const filter = c.gtk_file_filter_new();
        c.gtk_file_filter_set_name(filter, "PDF and DjVu Documents");
        c.gtk_file_filter_add_mime_type(filter, "application/pdf");
        c.gtk_file_filter_add_suffix(filter, "pdf");
        c.gtk_file_filter_add_mime_type(filter, "image/vnd.djvu");
        c.gtk_file_filter_add_suffix(filter, "djvu");
        c.gtk_file_filter_add_suffix(filter, "djv");
        const filters = c.g_list_store_new(c.gtk_file_filter_get_type());
        c.g_list_store_append(filters, filter);
        c.gtk_file_dialog_set_filters(dialog, @ptrCast(@alignCast(filters)));
        c.gtk_file_dialog_set_default_filter(dialog, filter);
        c.g_object_unref(filters);
        c.g_object_unref(filter);
        if (self.activeBook()) |b| {
            if (c.g_file_get_parent(b.doc.file)) |parent| {
                c.gtk_file_dialog_set_initial_folder(dialog, parent);
                c.g_object_unref(parent);
            }
        }
        c.gtk_file_dialog_open(dialog, self.window, null, @ptrCast(&onDialogDone), self);
    }

    fn onDialogDone(source: ?*anyopaque, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
        var err: ?*c.GError = null;
        const file = c.gtk_file_dialog_open_finish(@ptrCast(@alignCast(source)), res, @ptrCast(&err));
        if (err) |e| c.g_error_free(e);
        const chosen = file orelse return;
        defer c.g_object_unref(chosen);
        // The window may have closed while the dialog was open.
        for (readers.items) |r| if (@as(*anyopaque, r) == data.?) {
            if (r.active) |p| p.openFile(chosen, null);
            return;
        };
    }

    // ----- sidebar -----

    fn loadOutline(self: *Reader) void {
        c.gtk_list_box_remove_all(self.outline_list);
        c.gtk_stack_set_visible_child_name(self.outline_stack, if (self.outline().len > 0) "list" else "empty");
        for (self.outline()) |item| {
            const name = c.gtk_label_new(item.title.ptr);
            c.gtk_label_set_xalign(@ptrCast(@alignCast(name)), 0);
            c.gtk_label_set_ellipsize(@ptrCast(@alignCast(name)), c.PANGO_ELLIPSIZE_END);
            c.gtk_widget_set_hexpand(name, 1);
            c.gtk_widget_set_tooltip_text(name, item.title.ptr);
            if (item.depth == 0) gtk.addClass(name, "heading");
            var buf: [16]u8 = undefined;
            const num = c.gtk_label_new(if (item.page) |p| gtk.printZ(&buf, "{d}", .{p + 1}) else "");
            gtk.addClass(num, "dim-label");
            gtk.addClass(num, "numeric");
            const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12);
            gtk.addClass(row, "outline-row");
            c.gtk_widget_set_margin_start(row, @intCast(@as(u32, @min(item.depth, 6)) * 14));
            c.gtk_box_append(@ptrCast(@alignCast(row)), name);
            c.gtk_box_append(@ptrCast(@alignCast(row)), num);
            c.gtk_list_box_append(self.outline_list, row);
        }
    }

    fn onOutlineActivated(_: ?*anyopaque, row: ?*c.GtkListBoxRow, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        const p = self.active orelse return;
        const items = self.outline();
        const idx: usize = @intCast(c.gtk_list_box_row_get_index(row));
        if (idx >= items.len) return;
        const item = items[idx];
        const page = item.page orelse return;
        if (item.y) |y| p.viewer.gotoPoint(page, y) else p.viewer.gotoPage(page);
        if (c.adw_overlay_split_view_get_collapsed(self.split) != 0) self.hideOutline();
    }

    fn toggleSidebar(self: *Reader, name: [*:0]const u8) void {
        const shown = c.adw_overlay_split_view_get_show_sidebar(self.split) != 0;
        const current = c.adw_view_stack_get_visible_child_name(self.side_stack);
        if (shown and current != null and std.mem.orderZ(u8, @ptrCast(current), name) == .eq) return self.hideOutline();
        c.adw_view_stack_set_visible_child_name(self.side_stack, name);
        c.adw_overlay_split_view_set_show_sidebar(self.split, 1);
        if (name[0] == 'a') return self.focusAnnotRow();
        if (name[0] == 'b') return self.focusBookmarkRow();
        if (name[0] == 'p') {
            if (self.active) |p| if (p.book != null) self.thumbs.cursorTo(p.viewer.currentPage());
            _ = c.gtk_widget_grab_focus(self.thumbs.area);
            return;
        }
        if (self.outline().len == 0) return;
        // Focus the entry of the section being read.
        const page = (self.active orelse return).viewer.currentPage();
        var best: usize = 0;
        for (self.outline(), 0..) |item, i| {
            if (item.page) |p| if (p <= page) {
                best = i;
            };
        }
        if (c.gtk_list_box_get_row_at_index(self.outline_list, @intCast(best))) |row| {
            c.gtk_list_box_select_row(self.outline_list, row);
            _ = c.gtk_widget_grab_focus(@ptrCast(@alignCast(row)));
        }
    }

    fn hideOutline(self: *Reader) void {
        c.adw_overlay_split_view_set_show_sidebar(self.split, 0);
        self.focusActive();
    }

    fn listFocused(self: *Reader, list: *c.GtkListBox) bool {
        const focus = c.gtk_window_get_focus(self.window) orelse return false;
        return focus == @as(*c.GtkWidget, @ptrCast(@alignCast(list))) or c.gtk_widget_is_ancestor(focus, @ptrCast(@alignCast(list))) != 0;
    }
    fn rebuildAnnotList(self: *Reader) void {
        c.gtk_list_box_remove_all(self.annot_list);
        self.annot_ids.clearRetainingCapacity();
        const book = self.shown_book;
        const items: []const annotations.Annot = if (book) |b| b.store.items.items else &.{};
        for (items) |a| {
            self.annot_ids.append(gpa, a.id) catch break;
            var buf: [96]u8 = undefined;
            const dot = c.gtk_label_new(null);
            c.gtk_label_set_markup(@ptrCast(@alignCast(dot)), gtk.printZ(&buf, "<span foreground=\"#{x:0>6}\">\u{25cf}</span>", .{a.color}));
            c.gtk_widget_set_valign(dot, c.GTK_ALIGN_START);
            gtk.addClass(dot, "annot-dot");
            const head = c.gtk_label_new(gtk.printZ(&buf, "{s}  \u{00b7}  Page {d}", .{ a.kind.label(), a.page + 1 }));
            gtk.addClass(head, "caption");
            gtk.addClass(head, "dim-label");
            c.gtk_label_set_xalign(@ptrCast(@alignCast(head)), 0);
            const col = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2);
            c.gtk_widget_set_hexpand(col, 1);
            c.gtk_box_append(@ptrCast(@alignCast(col)), head);
            const own_text = a.kind == .note or a.kind == .freetext;
            const main_text = if (own_text) a.contents else a.text;
            if (main_text.len > 0) {
                const l = textLabel(main_text);
                gtk.addClass(l, "annot-text");
                c.gtk_box_append(@ptrCast(@alignCast(col)), l);
            }
            if (!own_text and a.contents.len > 0) {
                const l = textLabel(a.contents);
                gtk.addClass(l, "annot-note");
                c.gtk_box_append(@ptrCast(@alignCast(col)), l);
            }
            const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 10);
            gtk.addClass(row, "annot-row");
            c.gtk_box_append(@ptrCast(@alignCast(row)), dot);
            c.gtk_box_append(@ptrCast(@alignCast(row)), col);
            c.gtk_list_box_append(self.annot_list, row);
        }
        c.gtk_stack_set_visible_child_name(self.annot_stack, if (self.annot_ids.items.len > 0) "list" else "empty");
    }

    /// Focus the list row of the selected annotation, or the last one
    /// before the current page.

    fn focusAnnotRow(self: *Reader) void {
        if (self.annot_ids.items.len == 0) return;
        const p = self.active orelse return;
        const book = p.book orelse return;
        const page = p.viewer.currentPage();
        const sel = p.viewer.selectedAnnot();
        var best: usize = 0;
        for (self.annot_ids.items, 0..) |id, i| {
            if (sel != null and sel.? == id) {
                best = i;
                break;
            }
            const a = book.store.get(id) orelse continue;
            if (a.page <= page) best = i;
        }
        self.focusRow(best);
    }

    fn focusRow(self: *Reader, idx: usize) void {
        const row = c.gtk_list_box_get_row_at_index(self.annot_list, @intCast(idx)) orelse return;
        c.gtk_list_box_select_row(self.annot_list, row);
        _ = c.gtk_widget_grab_focus(@ptrCast(@alignCast(row)));
    }

    fn selectedRow(self: *Reader) ?usize {
        const row = c.gtk_list_box_get_selected_row(self.annot_list) orelse return null;
        const idx: usize = @intCast(c.gtk_list_box_row_get_index(row));
        return if (idx < self.annot_ids.items.len) idx else null;
    }

    fn deleteRow(self: *Reader) void {
        const p = self.active orelse return;
        if (p.book == null) return;
        const idx = self.selectedRow() orelse return;
        p.deleteAnnot(self.annot_ids.items[idx]);
        const n = self.annot_ids.items.len;
        if (n == 0) return self.hideOutline();
        self.focusRow(@min(idx, n - 1));
    }

    fn editRow(self: *Reader) void {
        const p = self.active orelse return;
        if (p.book == null) return;
        const idx = self.selectedRow() orelse return;
        p.openNote(.{ .annot = self.annot_ids.items[idx] });
    }

    fn onAnnotActivated(_: ?*anyopaque, row: ?*c.GtkListBoxRow, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        const p = self.active orelse return;
        const idx: usize = @intCast(c.gtk_list_box_row_get_index(row));
        if (idx >= self.annot_ids.items.len) return;
        const id = self.annot_ids.items[idx];
        p.viewer.revealAnnot(id);
        p.viewer.selectAnnot(id);
        if (c.adw_overlay_split_view_get_collapsed(self.split) != 0) self.hideOutline();
    }

    fn rebuildBookmarkList(self: *Reader) void {
        c.gtk_list_box_remove_all(self.mark_list);
        const items: []const bookmarks.Bookmark = if (self.shown_book) |b| b.bookmarks.items.items else &.{};
        for (items) |b| {
            var buf: [32]u8 = undefined;
            const title = c.g_strndup(b.title.ptr, b.title.len);
            defer c.g_free(title);
            const text: [*c]const u8 = if (b.title.len > 0) title else gtk.printZ(&buf, "Page {d}", .{b.page + 1}).ptr;
            const name = c.gtk_label_new(text);
            c.gtk_label_set_xalign(@ptrCast(@alignCast(name)), 0);
            c.gtk_label_set_ellipsize(@ptrCast(@alignCast(name)), c.PANGO_ELLIPSIZE_END);
            c.gtk_widget_set_hexpand(name, 1);
            c.gtk_widget_set_tooltip_text(name, text);
            const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12);
            gtk.addClass(row, "outline-row");
            c.gtk_box_append(@ptrCast(@alignCast(row)), name);
            if (b.mark != 0) {
                const mark = c.gtk_label_new(gtk.printZ(&buf, "'{c}", .{b.mark}));
                gtk.addClass(mark, "dim-label");
                gtk.addClass(mark, "monospace");
                c.gtk_widget_set_tooltip_text(mark, "Mark");
                c.gtk_box_append(@ptrCast(@alignCast(row)), mark);
            }
            const num = c.gtk_label_new(gtk.printZ(&buf, "{d}", .{b.page + 1}));
            gtk.addClass(num, "dim-label");
            gtk.addClass(num, "numeric");
            c.gtk_box_append(@ptrCast(@alignCast(row)), num);
            c.gtk_list_box_append(self.mark_list, row);
        }
        c.gtk_stack_set_visible_child_name(self.mark_stack, if (items.len > 0) "list" else "empty");
    }

    /// Focus the list row of the last bookmark up to the place in view.
    fn focusBookmarkRow(self: *Reader) void {
        const p = self.active orelse return;
        const book = p.book orelse return;
        const at = p.place();
        var best: usize = 0;
        for (book.bookmarks.items.items, 0..) |b, i| {
            if (b.page < at.page or (b.page == at.page and b.frac < at.frac + bookmarks.tolerance)) best = i;
        }
        self.focusBookmark(best);
    }

    fn focusBookmark(self: *Reader, idx: usize) void {
        const row = c.gtk_list_box_get_row_at_index(self.mark_list, @intCast(idx)) orelse return;
        c.gtk_list_box_select_row(self.mark_list, row);
        _ = c.gtk_widget_grab_focus(@ptrCast(@alignCast(row)));
    }

    fn deleteBookmarkRow(self: *Reader) void {
        const p = self.active orelse return;
        const book = p.book orelse return;
        const row = c.gtk_list_box_get_selected_row(self.mark_list) orelse return;
        const idx: usize = @intCast(c.gtk_list_box_row_get_index(row));
        if (idx >= book.bookmarks.items.items.len) return;
        p.removeBookmark(idx);
        const n = book.bookmarks.items.items.len;
        if (n == 0) return self.hideOutline();
        self.focusBookmark(@min(idx, n - 1));
    }

    fn onBookmarkActivated(_: ?*anyopaque, row: ?*c.GtkListBoxRow, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        const p = self.active orelse return;
        const book = p.book orelse return;
        const idx: usize = @intCast(c.gtk_list_box_row_get_index(row));
        if (idx >= book.bookmarks.items.items.len) return;
        p.gotoBookmark(idx);
        if (c.adw_overlay_split_view_get_collapsed(self.split) != 0) self.hideOutline();
    }

    // ----- status -----

    fn updateTitle(self: *Reader) void {
        const p = self.active orelse return;
        const book = p.book orelse {
            c.adw_window_title_set_title(self.title, "Folio");
            c.adw_window_title_set_subtitle(self.title, "");
            c.gtk_window_set_title(self.window, "Folio");
            return;
        };
        c.adw_window_title_set_title(self.title, book.title);
        c.gtk_window_set_title(self.window, book.title);
        const v = p.viewer;
        const n = v.pageCount();
        if (n == 0) return c.adw_window_title_set_subtitle(self.title, "");
        const page = v.currentPage();
        var buf: [256]u8 = undefined;
        var len = (std.fmt.bufPrint(&buf, "Page {d} of {d}  \u{00b7}  {d:.0}%", .{ page + 1, n, v.zoomPercent() }) catch @as([]u8, buf[0..0])).len;
        if (v.hasSearch()) {
            const extra = if (v.searching() and v.matchCount() == 0)
                std.fmt.bufPrint(buf[len..], "  \u{00b7}  Searching\u{2026}", .{})
            else if (v.matchCount() == 0)
                std.fmt.bufPrint(buf[len..], "  \u{00b7}  No matches", .{})
            else
                std.fmt.bufPrint(buf[len..], "  \u{00b7}  Match {d} of {d}{s}", .{ (v.currentMatch() orelse 0) + 1, v.matchCount(), if (v.searching()) "+" else "" });
            len += (extra catch @as([]u8, buf[0..0])).len;
        }
        if (book.store.dirty) len += (std.fmt.bufPrint(buf[len..], "  \u{00b7}  Edited", .{}) catch @as([]u8, buf[0..0])).len;
        buf[@min(len, buf.len - 1)] = 0;
        c.adw_window_title_set_subtitle(self.title, &buf);
        // The document name is on the tab itself, so the tooltip shows only the status.
        if (p.tab) |t| c.adw_tab_page_set_tooltip(t, &buf);
    }

    /// Move the tab bar into the header bar, in place of the title, when
    /// tabs_header is auto and there are two or more tabs; else below it.
    fn syncTabBar(self: *Reader) void {
        const want = tabs_header == .auto and c.adw_tab_view_get_n_pages(self.tab_view) >= 2;
        if (want == self.tabs_in_header) return;
        self.tabs_in_header = want;
        const bar: *c.GtkWidget = @ptrCast(@alignCast(self.tab_bar));
        const header: *c.AdwHeaderBar = @ptrCast(@alignCast(self.header));
        const box = self.header_box;
        const n_end = self.end_btns.len;
        for (self.start_btns ++ self.end_btns ++ [1]*c.GtkWidget{bar}) |w| _ = c.g_object_ref(w);
        defer for (self.start_btns ++ self.end_btns ++ [1]*c.GtkWidget{bar}) |w| c.g_object_unref(w);
        if (want) {
            c.adw_toolbar_view_remove(self.toolbar, bar);
            // After the start window controls: start buttons, tabs, end buttons.
            var prev = c.gtk_widget_get_first_child(@ptrCast(box));
            for (self.start_btns) |w| {
                c.adw_header_bar_remove(header, w);
                c.gtk_box_insert_child_after(box, w, prev);
                prev = w;
            }
            c.gtk_box_insert_child_after(box, bar, prev);
            prev = bar;
            for (0..n_end) |i| {
                const w = self.end_btns[n_end - 1 - i];
                c.adw_header_bar_remove(header, w);
                c.gtk_box_insert_child_after(box, w, prev);
                prev = w;
            }
            c.adw_tab_bar_set_autohide(self.tab_bar, 0);
            gtk.addClass(bar, "header-tabs");
            c.gtk_widget_set_hexpand(bar, 1);
            c.adw_header_bar_set_show_start_title_buttons(header, 0);
            c.adw_header_bar_set_show_end_title_buttons(header, 0);
            c.adw_header_bar_set_title_widget(header, @ptrCast(box));
        } else {
            c.adw_header_bar_set_title_widget(header, @ptrCast(@alignCast(self.title)));
            c.adw_header_bar_set_show_start_title_buttons(header, 1);
            c.adw_header_bar_set_show_end_title_buttons(header, 1);
            for (self.start_btns) |w| {
                c.gtk_box_remove(box, w);
                c.adw_header_bar_pack_start(header, w);
            }
            for (self.end_btns) |w| {
                c.gtk_box_remove(box, w);
                c.adw_header_bar_pack_end(header, w);
            }
            c.gtk_box_remove(box, bar);
            c.gtk_widget_remove_css_class(bar, "header-tabs");
            c.gtk_widget_set_hexpand(bar, 0);
            c.adw_tab_bar_set_autohide(self.tab_bar, 1);
            c.adw_toolbar_view_add_top_bar(self.toolbar, bar);
        }
    }

    fn onNPages(_: ?*anyopaque, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        from(data).syncTabBar();
    }

    fn syncDrawBtn(self: *Reader) void {
        const drawing = if (self.active) |p| p.viewer.mode == .draw else false;
        if ((c.gtk_toggle_button_get_active(self.draw_btn) != 0) != drawing) c.gtk_toggle_button_set_active(self.draw_btn, @intFromBool(drawing));
    }

    fn toast(self: *Reader, comptime fmt: []const u8, args: anytype) void {
        var buf: [512]u8 = undefined;
        const t = c.adw_toast_new(gtk.printZ(&buf, fmt, args));
        c.adw_toast_set_use_markup(t, 0);
        c.adw_toast_set_timeout(t, 3);
        c.adw_toast_overlay_add_toast(self.toasts, t);
    }
    fn toggleRecolor(self: *Reader) void {
        c.gtk_toggle_button_set_active(self.recolor_btn, @intFromBool(c.gtk_toggle_button_get_active(self.recolor_btn) == 0));
    }

    fn toggleFullscreen(self: *Reader) void {
        if (c.gtk_window_is_fullscreen(self.window) != 0) c.gtk_window_unfullscreen(self.window) else c.gtk_window_fullscreen(self.window);
    }

    fn showHelp(self: *Reader) void {
        const dialog = c.adw_shortcuts_dialog_new();
        for (help_sections) |sec| {
            const section = c.adw_shortcuts_section_new(sec.title);
            for (sec.items) |it| {
                var buf: [512]u8 = undefined;
                const accel = helpAccel(it.keys, &buf);
                if (accel.len == 0) continue;
                c.adw_shortcuts_section_add(section, c.adw_shortcuts_item_new(it.title, accel.ptr));
            }
            c.adw_shortcuts_dialog_add(@ptrCast(@alignCast(dialog)), section);
        }
        c.adw_dialog_present(@ptrCast(@alignCast(dialog)), @ptrCast(@alignCast(self.window)));
    }

    /// Open the config file in the default editor, writing the commented
    /// defaults first when it does not exist.
    fn editConfig(self: *Reader) void {
        const file = c.g_file_new_for_path(config_path);
        defer c.g_object_unref(file);
        if (c.g_file_test(config_path, c.G_FILE_TEST_EXISTS) == 0) {
            const dir = c.g_path_get_dirname(config_path);
            defer c.g_free(dir);
            _ = c.g_mkdir_with_parents(dir, 0o755);
            const tpl = config.template(gpa) catch return;
            defer gpa.free(tpl);
            var err: ?*c.GError = null;
            if (c.g_file_set_contents(config_path, tpl.ptr, @intCast(tpl.len), @ptrCast(&err)) == 0) {
                defer if (err) |e| c.g_error_free(e);
                return self.toast("Could not write {s}: {s}", .{ gtk.cstr(config_path), if (err) |e| gtk.cstr(e.message) else "unknown error" });
            }
            watchConfig();
        }
        const launcher = c.gtk_file_launcher_new(file);
        defer c.g_object_unref(launcher);
        c.gtk_file_launcher_launch(launcher, self.window, null, null, null);
        self.toast("Editing {s}  ·  changes apply when you save", .{gtk.cstr(config_path)});
    }
    fn openBar(self: *Reader, mode: BarMode) void {
        if (mode == .search and self.activeBook() == null) return self.toast("Open a document to search", .{});
        self.bar_mode = mode;
        self.bar_open = true;
        c.gtk_label_set_text(self.bar_prompt, if (mode == .command) ":" else "/");
        c.gtk_editable_set_text(@ptrCast(@alignCast(self.bar_entry)), "");
        if (mode == .search) c.gtk_label_set_text(self.bar_hint, "Enter keeps the results  \u{00b7}  n / N step through them  \u{00b7}  Esc cancels");
        c.gtk_revealer_set_reveal_child(self.bar, 1);
        _ = c.gtk_widget_grab_focus(self.bar_entry);
    }

    fn closeBar(self: *Reader) void {
        self.bar_open = false;
        c.gtk_revealer_set_reveal_child(self.bar, 0);
        self.focusActive();
    }

    fn barText(self: *Reader) []const u8 {
        return gtk.cstr(c.gtk_editable_get_text(@ptrCast(@alignCast(self.bar_entry))));
    }

    fn onBarChanged(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        if (!self.bar_open) return;
        switch (self.bar_mode) {
            .command => {
                var buf: [512]u8 = undefined;
                c.gtk_label_set_text(self.bar_hint, commands.hint(self.barText(), &buf));
            },
            .search => if (self.active) |p| p.viewer.search(self.barText()),
        }
    }

    fn onBarActivate(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        var buf: [1024]u8 = undefined;
        const text = gtk.printZ(&buf, "{s}", .{self.barText()});
        const mode = self.bar_mode;
        self.closeBar();
        switch (mode) {
            .command => self.runCommand(text),
            .search => if (self.active) |p| if (!p.viewer.searching() and p.viewer.matchCount() == 0 and text.len > 0)
                self.toast("No matches for \u{201c}{s}\u{201d}", .{text}),
        }
    }

    fn completeBar(self: *Reader) void {
        if (self.bar_mode != .command) return;
        if (self.completeFont()) return;
        const name = commands.complete(self.barText()) orelse return;
        var buf: [64]u8 = undefined;
        c.gtk_editable_set_text(@ptrCast(@alignCast(self.bar_entry)), gtk.printZ(&buf, "{s} ", .{name}));
        c.gtk_editable_set_position(@ptrCast(@alignCast(self.bar_entry)), -1);
    }
    /// Complete the family of ":font <prefix>" to the longest common prefix
    /// of the installed families that match.
    fn completeFont(self: *Reader) bool {
        const text = std.mem.trimStart(u8, self.barText(), " ");
        const sp = std.mem.indexOfScalar(u8, text, ' ') orelse return false;
        const spec = commands.resolve(text[0..sp]) orelse return false;
        if (!std.mem.eql(u8, spec.name, "font")) return false;
        const arg = std.mem.trimStart(u8, text[sp..], " ");
        const fams = freetext.listFamilies(gpa) catch return true;
        defer freetext.freeFamilies(gpa, fams);
        var common: ?[]const u8 = null;
        var count: usize = 0;
        for (fams) |fm| {
            if (fm.len < arg.len or !std.ascii.eqlIgnoreCase(fm[0..arg.len], arg)) continue;
            count += 1;
            if (common) |cm| {
                var n: usize = 0;
                while (n < cm.len and n < fm.len and std.ascii.toLower(cm[n]) == std.ascii.toLower(fm[n])) n += 1;
                common = cm[0..n];
            } else common = fm;
        }
        // Report in the bar's hint line, which sits right under the input.
        const best = common orelse {
            var buf: [256]u8 = undefined;
            c.gtk_label_set_text(self.bar_hint, gtk.printZ(&buf, "No installed font starts with \u{201c}{s}\u{201d}", .{arg}));
            return true;
        };
        if (best.len <= arg.len and count > 1) {
            var buf: [512]u8 = undefined;
            var len = (std.fmt.bufPrint(&buf, "{d} fonts:  ", .{count}) catch @as([]u8, buf[0..0])).len;
            var shown: usize = 0;
            for (fams) |fm| {
                if (fm.len < arg.len or !std.ascii.eqlIgnoreCase(fm[0..arg.len], arg)) continue;
                const sep = if (shown == 0) "" else "  \u{00b7}  ";
                const part = std.fmt.bufPrint(buf[len .. buf.len - 1], "{s}{s}", .{ sep, fm }) catch break;
                len += part.len;
                shown += 1;
            }
            buf[len] = 0;
            c.gtk_label_set_text(self.bar_hint, buf[0..len :0]);
            return true;
        }
        var buf: [256]u8 = undefined;
        c.gtk_editable_set_text(@ptrCast(@alignCast(self.bar_entry)), gtk.printZ(&buf, "font {s}", .{best}));
        c.gtk_editable_set_position(@ptrCast(@alignCast(self.bar_entry)), -1);
        return true;
    }

    fn runCommand(self: *Reader, text: []const u8) void {
        const pane = self.active orelse return;
        const v = pane.viewer;
        switch (commands.parse(text)) {
            .none => {},
            .goto => |n| pane.gotoPageNumber(n),
            .zoom => |pct| v.setZoomPercent(pct),
            .fit_width => v.setFit(.width),
            .fit_page => v.setFit(.page),
            .find => |needle| v.search(needle),
            .open => |path| if (path) |p| pane.openPath(p) else self.openDialog(),
            .reload => self.reload(),
            .outline => self.toggleSidebar("contents"),
            .recolor => self.toggleRecolor(),
            .theme => |t| c.adw_style_manager_set_color_scheme(c.adw_style_manager_get_default(), switch (t) {
                .system => c.ADW_COLOR_SCHEME_DEFAULT,
                .light => c.ADW_COLOR_SCHEME_FORCE_LIGHT,
                .dark => c.ADW_COLOR_SCHEME_FORCE_DARK,
            }),
            .fullscreen => self.toggleFullscreen(),
            .help => self.showHelp(),
            .quit, .close => self.closePane(pane),
            .quitall => c.gtk_window_close(self.window),
            .config => |act| switch (act) {
                .edit => self.editConfig(),
                .reload => {
                    loadConfig(false);
                    watchConfig();
                    if (config_loaded.?.diags.len == 0) self.toast("Reloaded {s}", .{configName()});
                },
            },
            .tabnew => |path| self.tabNew(path),
            .tabclose => if (pane.tab) |t| c.adw_tab_view_close_page(self.tab_view, t),
            .split => |path| self.splitPath(pane, c.GTK_ORIENTATION_VERTICAL, path),
            .vsplit => |path| self.splitPath(pane, c.GTK_ORIENTATION_HORIZONTAL, path),
            .only => self.onlyPane(pane),
            .write => |path| pane.writeAnnots(path),
            .annotations => self.toggleSidebar("annotations"),
            .pages => self.toggleSidebar("pages"),
            .overview => pane.toggleOverview(),
            .bookmark => |title| if (pane.book != null) pane.nameBookmark(title),
            .bookmarks => self.toggleSidebar("bookmarks"),
            .delbookmark => if (pane.book != null) pane.removeBookmarkHere(),
            .tabsheader => |m| {
                tabs_header = m orelse if (tabs_header == .auto) .never else .auto;
                for (readers.items) |r| r.syncTabBar();
                self.toast("Tabs in the header: {s}", .{@tagName(tabs_header)});
            },
            .color => |i| if (v.selectedAnnot()) |id| pane.recolorAnnot(id, i) else v.setColor(i),
            .font => |arg| pane.fontCommand(arg),
            .draw => v.setDrawMode(v.mode != .draw),
            .usage => |u| self.toast("Usage: :{s}", .{u}),
            .unknown => |w| self.toast("Unknown command: {s}", .{w}),
        }
    }

    // ----- keys -----

    fn onKeyPressed(_: ?*anyopaque, keyval: c_uint, _: c_uint, mods: c.GdkModifierType, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = from(data);
        if (self.bar_open) {
            switch (keyval) {
                c.GDK_KEY_Escape => {
                    if (self.bar_mode == .search) if (self.active) |p| p.viewer.clearSearch();
                    self.closeBar();
                },
                c.GDK_KEY_Tab => self.completeBar(),
                else => return 0,
            }
            return 1;
        }
        const p = self.active orelse return 0;
        if (isVisible(p.note_pop) or p.ft_target != .none) return 0;
        // Let dialogs and menus handle their own keys.
        if (c.gtk_window_get_focus(self.window)) |focus| {
            if (c.gtk_widget_get_root(focus) != @as(?*c.GtkRoot, @ptrCast(@alignCast(self.window)))) return 0;
        }
        if (self.listFocused(self.outline_list)) switch (keyval) {
            c.GDK_KEY_j => return emitMove(self.outline_list, 1),
            c.GDK_KEY_k => return emitMove(self.outline_list, -1),
            c.GDK_KEY_Up, c.GDK_KEY_Down, c.GDK_KEY_Return, c.GDK_KEY_KP_Enter, c.GDK_KEY_Home, c.GDK_KEY_End, c.GDK_KEY_Page_Up, c.GDK_KEY_Page_Down => return 0,
            c.GDK_KEY_Escape, c.GDK_KEY_t, c.GDK_KEY_Tab => {
                self.hideOutline();
                return 1;
            },
            else => {},
        };
        if (self.listFocused(self.annot_list)) switch (keyval) {
            c.GDK_KEY_j => return emitMove(self.annot_list, 1),
            c.GDK_KEY_k => return emitMove(self.annot_list, -1),
            c.GDK_KEY_Up, c.GDK_KEY_Down, c.GDK_KEY_Return, c.GDK_KEY_KP_Enter, c.GDK_KEY_Home, c.GDK_KEY_End, c.GDK_KEY_Page_Up, c.GDK_KEY_Page_Down => return 0,
            c.GDK_KEY_d, c.GDK_KEY_x, c.GDK_KEY_Delete => {
                self.deleteRow();
                return 1;
            },
            c.GDK_KEY_e => {
                self.editRow();
                return 1;
            },
            c.GDK_KEY_Escape, c.GDK_KEY_A, c.GDK_KEY_Tab => {
                self.hideOutline();
                return 1;
            },
            else => {},
        };
        if (self.listFocused(self.mark_list)) switch (keyval) {
            c.GDK_KEY_j => return emitMove(self.mark_list, 1),
            c.GDK_KEY_k => return emitMove(self.mark_list, -1),
            c.GDK_KEY_Up, c.GDK_KEY_Down, c.GDK_KEY_Return, c.GDK_KEY_KP_Enter, c.GDK_KEY_Home, c.GDK_KEY_End, c.GDK_KEY_Page_Up, c.GDK_KEY_Page_Down => return 0,
            c.GDK_KEY_d, c.GDK_KEY_x, c.GDK_KEY_Delete => {
                self.deleteBookmarkRow();
                return 1;
            },
            c.GDK_KEY_Escape, c.GDK_KEY_B, c.GDK_KEY_Tab => {
                self.hideOutline();
                return 1;
            },
            else => {},
        };
        const grid: ?*Thumbs = if (self.thumbsFocused(self.thumbs)) self.thumbs else if (p.overview_shown) p.overview else null;
        if (grid) |t| if (keyval == c.GDK_KEY_Return or keyval == c.GDK_KEY_KP_Enter) {
            t.activateCursor();
            return 1;
        };
        const key = toKey(keyval, mods) orelse return 0;
        if (grid == null and p.book != null and p.modeKey(key)) return 1;
        const action = self.keys.feed(key);
        const was_pending = self.pending_pill;
        self.pending_pill = self.keys.isPending();
        if (was_pending and !self.pending_pill) p.endPendingPill();
        if (self.keys.isPending()) {
            var buf: [32]u8 = undefined;
            const pending = self.keys.describe(&buf);
            var zbuf: [40]u8 = undefined;
            p.showPill(gtk.printZ(&zbuf, "{s}\u{2026}", .{pending}));
            return 1;
        }
        const a = action orelse return 0;
        if (p.book == null and needsDocument(a)) return 1;
        if (grid) |t| if (self.thumbsAction(p, t, a)) return 1;
        self.dispatch(a);
        return 1;
    }

    fn emitMove(list: *c.GtkListBox, dir: c_int) c.gboolean {
        c.g_signal_emit_by_name(@ptrCast(@alignCast(list)), "move-cursor", c.GTK_MOVEMENT_DISPLAY_LINES, dir, @as(c_int, 0), @as(c_int, 0));
        return 1;
    }
    fn dispatch(self: *Reader, a: keymap.Action) void {
        const p = self.active orelse return;
        const v = p.viewer;
        switch (a) {
            // An open link preview takes the vertical scroll keys.
            .scroll_down => |n| if (!v.scrollPreview(f(n) * config.current.scroll_step)) v.scrollLines(0, f(n)),
            .scroll_up => |n| if (!v.scrollPreview(-f(n) * config.current.scroll_step)) v.scrollLines(0, -f(n)),
            .scroll_left => |n| v.scrollLines(-f(n), 0),
            .scroll_right => |n| v.scrollLines(f(n), 0),
            .half_down => |n| if (!v.scrollPreviewScreens(0.5 * f(n))) v.scrollScreens(0.5 * f(n)),
            .half_up => |n| if (!v.scrollPreviewScreens(-0.5 * f(n))) v.scrollScreens(-0.5 * f(n)),
            .screen_down => |n| if (!v.scrollPreviewScreens(f(n))) v.scrollScreens(f(n)),
            .screen_up => |n| if (!v.scrollPreviewScreens(-f(n))) v.scrollScreens(-f(n)),
            .next_page => |n| v.nextPage(n),
            .prev_page => |n| v.prevPage(n),
            .first_page => v.gotoPage(0),
            .last_page => v.gotoEnd(),
            .goto_page => |n| p.gotoPageNumber(n),
            .zoom_in => |n| v.zoomBy(f(n)),
            .zoom_out => |n| v.zoomBy(-f(n)),
            .zoom_reset => v.setZoomPercent(100),
            .fit_width => v.setFit(.width),
            .fit_page => v.setFit(.page),
            .search => self.openBar(.search),
            .search_next => |n| p.stepMatch(true, n),
            .search_prev => |n| p.stepMatch(false, n),
            .command => self.openBar(.command),
            .toggle_outline => self.toggleSidebar("contents"),
            .toggle_recolor => self.toggleRecolor(),
            .toggle_fullscreen => self.toggleFullscreen(),
            .toggle_chrome => {
                self.chrome = !self.chrome;
                c.adw_toolbar_view_set_reveal_top_bars(self.toolbar, @intFromBool(self.chrome));
            },
            .open_file => self.openDialog(),
            .reload => self.reload(),
            .help => self.showHelp(),
            .quit => c.gtk_window_close(self.window),
            .follow_link => if (!v.startHints(.follow)) self.toast("No links on screen", .{}),
            .preview_link => if (!v.startHints(.preview)) self.toast("No links to pages on screen", .{}),
            .visual => if (!v.startHints(.visual)) self.toast("No text on screen", .{}),
            .add_note => if (!v.startHints(.note)) self.toast("No text on screen", .{}),
            .add_text => if (!v.startHints(.freetext)) p.ftAtView(),
            .draw => v.setDrawMode(v.mode != .draw),
            .toggle_annotations => self.toggleSidebar("annotations"),
            .toggle_pages => self.toggleSidebar("pages"),
            .toggle_overview => p.toggleOverview(),
            .add_bookmark => p.toggleBookmark(),
            .toggle_bookmarks => self.toggleSidebar("bookmarks"),
            .next_bookmark => |n| p.stepBookmark(true, n),
            .prev_bookmark => |n| p.stepBookmark(false, n),
            .set_mark => |letter| p.setMark(letter),
            .goto_mark => |letter| p.gotoMark(letter),
            .delete_annot => p.deleteAnnot(v.selectedAnnot()),
            .edit_annot => if (v.selectedAnnot()) |id| p.openNote(.{ .annot = id }) else self.toast("Select an annotation first", .{}),
            .undo => |n| p.undoRedo(true, n),
            .redo => |n| p.undoRedo(false, n),
            .write => p.writeAnnots(null),
            .close_pane => self.closePane(p),
            .pane => |op| self.paneOp(p, op),
            .tab_new => self.tabNew(null),
            .tab_next => |n| self.cycleTab(@intCast(n)),
            .tab_prev => |n| self.cycleTab(-@as(i64, n)),
            .tab_goto => |n| self.gotoTab(n),
            .escape => {
                c.gtk_revealer_set_reveal_child(p.pill, 0);
                if (v.hidePreview()) {} else if (v.hasSearch()) v.clearSearch() else if (c.gtk_window_is_fullscreen(self.window) != 0) c.gtk_window_unfullscreen(self.window);
            },
        }
    }

    // ----- signal handlers -----

    fn onRecolorToggled(btn: ?*c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        const on = c.gtk_toggle_button_get_active(btn) != 0;
        for (panes.items) |p| {
            p.viewer.setRecolor(on);
            if (p.overview) |t| t.setRecolor(on);
        }
        for (readers.items) |r| r.thumbs.setRecolor(on);
        if (session.recolor() != on) {
            session.setRecolor(on);
            session.save();
        }
        for (readers.items) |r| {
            if (r != self and (c.gtk_toggle_button_get_active(r.recolor_btn) != 0) != on) c.gtk_toggle_button_set_active(r.recolor_btn, @intFromBool(on));
        }
    }

    fn onDrawToggled(btn: ?*c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        const on = c.gtk_toggle_button_get_active(btn) != 0;
        const p = self.active orelse return;
        if (on == (p.viewer.mode == .draw)) return;
        if (on and p.book == null) return c.gtk_toggle_button_set_active(btn, 0);
        p.viewer.setDrawMode(on);
        p.grabFocus();
    }

    fn onSearchClicked(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        from(data).openBar(.search);
    }

    fn actOpen(_: ?*anyopaque, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        from(data).openDialog();
    }

    fn actReload(_: ?*anyopaque, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        from(data).reload();
    }

    fn actHelp(_: ?*anyopaque, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        from(data).showHelp();
    }

    fn actAbout(_: ?*anyopaque, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        const about = c.adw_about_dialog_new();
        c.adw_about_dialog_set_application_name(@ptrCast(@alignCast(about)), "Folio");
        c.adw_about_dialog_set_application_icon(@ptrCast(@alignCast(about)), "x-office-document");
        c.adw_about_dialog_set_version(@ptrCast(@alignCast(about)), version);
        c.adw_about_dialog_set_comments(@ptrCast(@alignCast(about)), "A keyboard-driven PDF reader written in Zig");
        c.adw_about_dialog_set_license_type(@ptrCast(@alignCast(about)), c.GTK_LICENSE_MIT_X11);
        c.adw_dialog_present(@ptrCast(@alignCast(about)), @ptrCast(@alignCast(self.window)));
    }

    fn actNewTab(_: ?*anyopaque, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        from(data).tabNew(null);
    }

    fn actVsplit(_: ?*anyopaque, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        if (self.active) |p| _ = self.splitPane(p, c.GTK_ORIENTATION_HORIZONTAL);
    }

    fn actSplit(_: ?*anyopaque, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        if (self.active) |p| _ = self.splitPane(p, c.GTK_ORIENTATION_VERTICAL);
    }

    fn actClosePane(_: ?*anyopaque, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        if (self.active) |p| self.closePane(p);
    }

    fn onClosePage(view: ?*c.AdwTabView, page: ?*c.AdwTabPage, _: ?*anyopaque) callconv(.c) c.gboolean {
        var i: usize = 0;
        while (i < panes.items.len) {
            const p = panes.items[i];
            if (p.tab == page) {
                p.deinit();
                continue;
            }
            i += 1;
        }
        c.adw_tab_view_close_page_finish(view, page, 1);
        return 1;
    }

    fn onPageAttached(_: ?*anyopaque, page: ?*c.AdwTabPage, _: c_int, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        for (panes.items) |p| if (p.tab == page) {
            p.win = self;
        };
        if (c.adw_tab_view_get_selected_page(self.tab_view) == page) if (self.recentPane(page.?)) |p| self.setActive(p);
    }

    fn onPageDetached(view: ?*c.AdwTabView, page: ?*c.AdwTabPage, _: c_int, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        if (self.active) |p| if (p.tab == page) {
            self.active = null;
        };
        if (c.adw_tab_view_get_n_pages(view) == 0 and !self.closing and self.close_idle == 0)
            self.close_idle = c.g_idle_add(&onCloseIdle, self);
    }

    fn onCloseIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = from(data);
        self.close_idle = 0;
        c.gtk_window_close(self.window);
        return 0;
    }

    fn onCreateWindow(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) ?*c.AdwTabView {
        const self = from(data);
        const r = Reader.create(c.gtk_window_get_application(self.window)) catch return null;
        c.gtk_window_present(r.window);
        return r.tab_view;
    }

    fn onSelectedPage(_: ?*anyopaque, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        const page = c.adw_tab_view_get_selected_page(self.tab_view) orelse return;
        const p = self.recentPane(page) orelse return;
        self.setActive(p);
        p.grabFocus();
    }

    fn onCloseRequest(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = from(data);
        self.closing = true;
        for (panes.items) |p| if (p.win == self) p.saveSession();
        return 0;
    }

    fn onDestroy(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        self.closing = true;
        if (self.close_idle != 0) _ = c.g_source_remove(self.close_idle);
        _ = c.g_signal_handlers_disconnect_matched(self.tab_view, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
        var i: usize = 0;
        while (i < panes.items.len) {
            const p = panes.items[i];
            if (p.win == self) {
                p.deinit();
                continue;
            }
            i += 1;
        }
        c.g_object_unref(self.tab_view);
        c.g_object_unref(self.title);
        c.g_object_unref(self.header_box);
        self.thumbs.destroy();
        self.annot_ids.deinit(gpa);
        if (std.mem.indexOfScalar(*Reader, readers.items, self)) |idx| _ = readers.swapRemove(idx);
        gpa.destroy(self);
    }
};

fn expandPath(buf: []u8, path: []const u8) [:0]const u8 {
    return if (std.mem.startsWith(u8, path, "~/"))
        gtk.printZ(buf, "{s}/{s}", .{ gtk.cstr(c.g_get_home_dir()), path[2..] })
    else
        gtk.printZ(buf, "{s}", .{path});
}

fn isPaned(w: ?*c.GtkWidget) bool {
    const widget = w orelse return false;
    return c.g_type_check_instance_is_a(@ptrCast(@alignCast(widget)), c.gtk_paned_get_type()) != 0;
}

/// Put new where old is in parent, a GtkPaned or the AdwBin of a tab.
fn setSlot(parent: *c.GtkWidget, old: *c.GtkWidget, new: ?*c.GtkWidget) void {
    if (isPaned(parent)) {
        const paned: *c.GtkPaned = @ptrCast(@alignCast(parent));
        if (c.gtk_paned_get_start_child(paned) == old) c.gtk_paned_set_start_child(paned, new) else c.gtk_paned_set_end_child(paned, new);
    } else c.adw_bin_set_child(@ptrCast(@alignCast(parent)), new);
}

/// Pane widgets of a split tree, left to right and top to bottom.
fn collectLeaves(w: ?*c.GtkWidget, out: *[64]*c.GtkWidget, n: *usize) void {
    const widget = w orelse return;
    if (isPaned(widget)) {
        const paned: *c.GtkPaned = @ptrCast(@alignCast(widget));
        collectLeaves(c.gtk_paned_get_start_child(paned), out, n);
        collectLeaves(c.gtk_paned_get_end_child(paned), out, n);
    } else if (n.* < out.len) {
        out[n.*] = widget;
        n.* += 1;
    }
}

/// Number of panes side by side along orient.
fn leafCount(w: ?*c.GtkWidget, orient: c.GtkOrientation) f64 {
    const widget = w orelse return 0;
    if (!isPaned(widget) or c.gtk_orientable_get_orientation(@ptrCast(@alignCast(widget))) != orient) return 1;
    const paned: *c.GtkPaned = @ptrCast(@alignCast(widget));
    return leafCount(c.gtk_paned_get_start_child(paned), orient) + leafCount(c.gtk_paned_get_end_child(paned), orient);
}

/// Give every pane of a split tree the same share of the space.
fn equalize(w: *c.GtkWidget, width: f64, height: f64) void {
    if (!isPaned(w)) return;
    const paned: *c.GtkPaned = @ptrCast(@alignCast(w));
    const o = c.gtk_orientable_get_orientation(@ptrCast(@alignCast(w)));
    const start = c.gtk_paned_get_start_child(paned) orelse return;
    const end = c.gtk_paned_get_end_child(paned) orelse return;
    const a = leafCount(start, o);
    const b = leafCount(end, o);
    const horizontal = o == c.GTK_ORIENTATION_HORIZONTAL;
    const pos = (if (horizontal) width else height) * a / (a + b);
    c.gtk_paned_set_position(paned, @intFromFloat(@round(pos)));
    if (horizontal) {
        equalize(start, pos, height);
        equalize(end, width - pos, height);
    } else {
        equalize(start, width, pos);
        equalize(end, width, height - pos);
    }
}

/// Bounds of w relative to ancestor as x1, y1, x2, y2.
fn bounds(w: *c.GtkWidget, ancestor: *c.GtkWidget) ?[4]f32 {
    var r: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(w, ancestor, &r) == 0) return null;
    const x = c.graphene_rect_get_x(&r);
    const y = c.graphene_rect_get_y(&r);
    return .{ x, y, x + c.graphene_rect_get_width(&r), y + c.graphene_rect_get_height(&r) };
}

/// Palette name of a text color, or "black".
fn colorName(color: u32) []const u8 {
    for (annotations.palette) |col| if (col.dark == color or col.strong == color or col.light == color) return col.name;
    return if (color == annotations.text_black) "black" else "custom";
}

const tool_count = std.meta.tags(viewer_mod.Tool).len;

/// The first key bound to a draw tool, for tooltips.
fn drawKeyName(id: keymap.DrawId, buf: []u8) []const u8 {
    for (keymap.draw_bindings) |b| if (b.id == id) return keymap.formatSeq(b.seq, .human, buf);
    return "";
}

/// A 16x16 icon of a draw tool, in the text color of the button.
fn drawToolIcon(area: ?*c.GtkDrawingArea, cr: ?*c.cairo_t, w: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
    const t: viewer_mod.Tool = @enumFromInt(@intFromPtr(data) - 1);
    var fg: c.GdkRGBA = undefined;
    c.gtk_widget_get_color(@ptrCast(@alignCast(area)), &fg);
    const k = @as(f64, @floatFromInt(@min(w, h))) / 16;
    c.cairo_translate(cr, (@as(f64, @floatFromInt(w)) - 16 * k) / 2, (@as(f64, @floatFromInt(h)) - 16 * k) / 2);
    c.cairo_scale(cr, k, k);
    c.cairo_set_source_rgba(cr, fg.red, fg.green, fg.blue, fg.alpha);
    c.cairo_set_line_width(cr, 1.6);
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);
    switch (t) {
        .pen => {
            c.cairo_move_to(cr, 2, 11);
            c.cairo_curve_to(cr, 5, 2, 8, 16, 14, 4);
            c.cairo_stroke(cr);
        },
        .marker => {
            c.cairo_set_line_width(cr, 5);
            c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_SQUARE);
            c.cairo_move_to(cr, 4, 12);
            c.cairo_line_to(cr, 12, 4);
            c.cairo_push_group(cr);
            c.cairo_stroke(cr);
            c.cairo_pop_group_to_source(cr);
            c.cairo_paint_with_alpha(cr, 0.55);
        },
        .line => {
            c.cairo_move_to(cr, 3, 13);
            c.cairo_line_to(cr, 13, 3);
            c.cairo_stroke(cr);
        },
        .arrow => {
            c.cairo_move_to(cr, 3, 13);
            c.cairo_line_to(cr, 13, 3);
            c.cairo_move_to(cr, 7, 3);
            c.cairo_line_to(cr, 13, 3);
            c.cairo_line_to(cr, 13, 9);
            c.cairo_stroke(cr);
        },
        .rect => {
            c.cairo_rectangle(cr, 2.5, 4, 11, 8);
            c.cairo_stroke(cr);
        },
        .ellipse => {
            c.cairo_save(cr);
            c.cairo_translate(cr, 8, 8);
            c.cairo_scale(cr, 6, 4.5);
            c.cairo_arc(cr, 0, 0, 1, 0, 2 * std.math.pi);
            c.cairo_restore(cr);
            c.cairo_stroke(cr);
        },
        .eraser => {
            // A tilted eraser block, its tip filled.
            c.cairo_move_to(cr, 6.5, 13.5);
            c.cairo_line_to(cr, 2.5, 9.5);
            c.cairo_line_to(cr, 9, 3);
            c.cairo_line_to(cr, 13, 7);
            c.cairo_close_path(cr);
            c.cairo_stroke(cr);
            c.cairo_move_to(cr, 6.5, 13.5);
            c.cairo_line_to(cr, 2.5, 9.5);
            c.cairo_line_to(cr, 5.75, 6.25);
            c.cairo_line_to(cr, 9.75, 10.25);
            c.cairo_close_path(cr);
            c.cairo_fill(cr);
            c.cairo_move_to(cr, 6, 14);
            c.cairo_line_to(cr, 14, 14);
            c.cairo_stroke(cr);
        },
    }
}

fn makePopover(parent: *c.GtkWidget, child: anytype, autohide: bool) *c.GtkPopover {
    const p: *c.GtkPopover = @ptrCast(@alignCast(c.gtk_popover_new()));
    c.gtk_popover_set_child(p, @ptrCast(@alignCast(child)));
    c.gtk_popover_set_autohide(p, @intFromBool(autohide));
    c.gtk_popover_set_position(p, c.GTK_POS_BOTTOM);
    c.gtk_widget_set_parent(@ptrCast(@alignCast(p)), parent);
    return p;
}

/// Point a popover at a widget rectangle (x, y, w, h).
fn pointTo(p: *c.GtkPopover, r: [4]f64) void {
    const lim: f64 = 100_000;
    const rect = c.GdkRectangle{
        .x = @intFromFloat(std.math.clamp(@round(r[0]), -lim, lim)),
        .y = @intFromFloat(std.math.clamp(@round(r[1]), -lim, lim)),
        .width = @intFromFloat(std.math.clamp(@round(r[2]), 1, lim)),
        .height = @intFromFloat(std.math.clamp(@round(r[3]), 1, lim)),
    };
    c.gtk_popover_set_pointing_to(p, &rect);
}

fn isVisible(p: *c.GtkPopover) bool {
    return c.gtk_widget_get_visible(@ptrCast(@alignCast(p))) != 0;
}

/// A flat popover button; id is passed to the handler via actionId.
fn actionButton(box: anytype, icon: ?[*:0]const u8, label: ?[*:0]const u8, tip: [*:0]const u8, id: usize, handler: anytype, data: ?*anyopaque) void {
    const b = if (icon) |i| c.gtk_button_new_from_icon_name(i) else c.gtk_button_new_with_label(label.?);
    gtk.addClass(b, "flat");
    c.gtk_widget_set_tooltip_text(b, tip);
    c.gtk_widget_set_focus_on_click(b, 0);
    c.g_object_set_data(@ptrCast(@alignCast(b)), "folio-action", @ptrFromInt(id));
    gtk.connect(b, "clicked", handler, data);
    c.gtk_box_append(@ptrCast(@alignCast(box)), b);
}

fn appendSwatches(box: anytype, data: ?*anyopaque) void {
    for (annotations.palette, 0..) |col, i| {
        const b = c.gtk_button_new();
        var buf: [48]u8 = undefined;
        gtk.addClass(b, "swatch");
        gtk.addClass(b, gtk.printZ(&buf, "swatch-{d}", .{i}));
        c.gtk_widget_set_tooltip_text(b, gtk.printZ(&buf, "{s} ({d})", .{ col.name, i + 1 }));
        c.gtk_widget_set_focus_on_click(b, 0);
        c.gtk_widget_set_valign(b, c.GTK_ALIGN_CENTER);
        c.g_object_set_data(@ptrCast(@alignCast(b)), "folio-action", @ptrFromInt(i + 1));
        gtk.connect(b, "clicked", &Pane.onSwatch, data);
        c.gtk_box_append(@ptrCast(@alignCast(box)), b);
    }
}

fn actionId(btn: ?*c.GtkWidget) usize {
    return @intFromPtr(c.g_object_get_data(@ptrCast(@alignCast(btn)), "folio-action") orelse return 0);
}

/// A wrapping, ellipsized label for annotation text.
fn textLabel(s: []const u8) [*c]c.GtkWidget {
    const z = gpa.dupeSentinel(u8, s, 0) catch return c.gtk_label_new("");
    defer gpa.free(z);
    const l = c.gtk_label_new(z.ptr);
    c.gtk_label_set_xalign(@ptrCast(@alignCast(l)), 0);
    c.gtk_label_set_wrap(@ptrCast(@alignCast(l)), 1);
    c.gtk_label_set_wrap_mode(@ptrCast(@alignCast(l)), c.PANGO_WRAP_WORD_CHAR);
    c.gtk_label_set_lines(@ptrCast(@alignCast(l)), 3);
    c.gtk_label_set_ellipsize(@ptrCast(@alignCast(l)), c.PANGO_ELLIPSIZE_END);
    c.gtk_label_set_max_width_chars(@ptrCast(@alignCast(l)), 36);
    return l;
}

fn f(n: u32) f64 {
    return @floatFromInt(n);
}

fn needsDocument(a: keymap.Action) bool {
    return switch (a) {
        .command, .toggle_outline, .toggle_recolor, .toggle_fullscreen, .toggle_chrome, .open_file, .help, .quit, .escape, .close_pane, .pane, .tab_new, .tab_next, .tab_prev, .tab_goto => false,
        else => true,
    };
}

fn toKey(keyval: c_uint, mods: c.GdkModifierType) ?keymap.Key {
    if (mods & (c.GDK_ALT_MASK | c.GDK_SUPER_MASK) != 0) return null;
    var key: keymap.Key = .{
        .ctrl = mods & c.GDK_CONTROL_MASK != 0,
        .shift = mods & c.GDK_SHIFT_MASK != 0,
    };
    key.special = switch (keyval) {
        c.GDK_KEY_Up, c.GDK_KEY_KP_Up => .up,
        c.GDK_KEY_Down, c.GDK_KEY_KP_Down => .down,
        c.GDK_KEY_Left, c.GDK_KEY_KP_Left => .left,
        c.GDK_KEY_Right, c.GDK_KEY_KP_Right => .right,
        c.GDK_KEY_Page_Up, c.GDK_KEY_KP_Page_Up => .page_up,
        c.GDK_KEY_Page_Down, c.GDK_KEY_KP_Page_Down => .page_down,
        c.GDK_KEY_Home, c.GDK_KEY_KP_Home => .home,
        c.GDK_KEY_End, c.GDK_KEY_KP_End => .end,
        c.GDK_KEY_Escape => .escape,
        c.GDK_KEY_Tab, c.GDK_KEY_ISO_Left_Tab => .tab,
        c.GDK_KEY_Delete, c.GDK_KEY_KP_Delete => .delete,
        c.GDK_KEY_F1...c.GDK_KEY_F12 => @enumFromInt(@intFromEnum(keymap.Special.f1) + (keyval - c.GDK_KEY_F1)),
        else => .none,
    };
    if (key.special == .none) {
        const u = c.gdk_keyval_to_unicode(keyval);
        if (u == 0 or u > 0x10ffff) return null;
        key.char = @intCast(u);
    }
    return key;
}

const HelpKeys = union(enum) {
    normal: []const keymap.Id,
    visual: []const keymap.VisualId,
    draw: []const keymap.DrawId,
    fixed: []const u8,
};

const HelpItem = struct { title: [*:0]const u8, keys: HelpKeys };

const HelpSection = struct { title: [*:0]const u8, items: []const HelpItem };

/// The accelerators of a help item in AdwShortcutLabel syntax, from the
/// current key bindings.
fn helpAccel(keys: HelpKeys, buf: []u8) [:0]const u8 {
    var len: usize = 0;
    const add = struct {
        fn f(b: []u8, l: *usize, s: []const u8) void {
            if (s.len == 0 or l.* + s.len + 2 > b.len) return;
            if (l.* > 0) {
                b[l.*] = ' ';
                l.* += 1;
            }
            @memcpy(b[l.*..][0..s.len], s);
            l.* += s.len;
        }
    }.f;
    var tmp: [64]u8 = undefined;
    switch (keys) {
        .fixed => |s| add(buf, &len, s),
        .normal => |ids| for (ids) |id| for (keymap.normal_bindings) |b| {
            if (b.id == id) add(buf, &len, keymap.formatSeq(b.seq, .gtk, &tmp));
        },
        .visual => |ids| for (ids) |id| for (keymap.visual_bindings) |b| {
            if (b.id == id) add(buf, &len, keymap.formatSeq(b.seq, .gtk, &tmp));
        },
        .draw => |ids| for (ids) |id| for (keymap.draw_bindings) |b| {
            if (b.id == id) add(buf, &len, keymap.formatSeq(b.seq, .gtk, &tmp));
        },
    }
    buf[len] = 0;
    return buf[0..len :0];
}

fn nk(comptime ids: []const keymap.Id) HelpKeys {
    return .{ .normal = ids };
}

fn vk(comptime ids: []const keymap.VisualId) HelpKeys {
    return .{ .visual = ids };
}

fn dk(comptime ids: []const keymap.DrawId) HelpKeys {
    return .{ .draw = ids };
}

fn fx(comptime s: []const u8) HelpKeys {
    return .{ .fixed = s };
}

const help_sections = [_]HelpSection{
    .{ .title = "Navigation", .items = &.{
        .{ .title = "Scroll down / up", .keys = nk(&.{ .scroll_down, .scroll_up }) },
        .{ .title = "Scroll left / right", .keys = nk(&.{ .scroll_left, .scroll_right }) },
        .{ .title = "Half a screen down / up", .keys = nk(&.{ .half_down, .half_up }) },
        .{ .title = "Screen down", .keys = nk(&.{.screen_down}) },
        .{ .title = "Screen up", .keys = nk(&.{.screen_up}) },
        .{ .title = "Next page", .keys = nk(&.{.next_page}) },
        .{ .title = "Previous page", .keys = nk(&.{.prev_page}) },
        .{ .title = "First page", .keys = nk(&.{.first_page}) },
        .{ .title = "Last page", .keys = nk(&.{.last_page}) },
        .{ .title = "Go to page N (type the number first, e.g. 12G)", .keys = nk(&.{.last_page}) },
        .{ .title = "Follow a link by its label (or click it)", .keys = nk(&.{.follow_link}) },
        .{ .title = "Preview where a link leads by its label (or rest the pointer on it)", .keys = nk(&.{.preview_link}) },
    } },
    .{ .title = "Zoom", .items = &.{
        .{ .title = "Zoom in", .keys = nk(&.{.zoom_in}) },
        .{ .title = "Zoom out", .keys = nk(&.{.zoom_out}) },
        .{ .title = "Actual size", .keys = nk(&.{.zoom_reset}) },
        .{ .title = "Fit width", .keys = nk(&.{.fit_width}) },
        .{ .title = "Fit page", .keys = nk(&.{.fit_page}) },
    } },
    .{ .title = "Search and Commands", .items = &.{
        .{ .title = "Search", .keys = nk(&.{.search}) },
        .{ .title = "Next match", .keys = nk(&.{.search_next}) },
        .{ .title = "Previous match", .keys = nk(&.{.search_prev}) },
        .{ .title = "Command bar (goto, zoom, fit, find, open, theme, config…)", .keys = nk(&.{.command}) },
        .{ .title = "Complete command", .keys = fx("Tab") },
    } },
    .{ .title = "View", .items = &.{
        .{ .title = "Contents sidebar", .keys = nk(&.{.outline}) },
        .{ .title = "Page thumbnails sidebar", .keys = nk(&.{.pages}) },
        .{ .title = "Overview of all pages", .keys = nk(&.{.overview}) },
        .{ .title = "Night mode", .keys = nk(&.{.night}) },
        .{ .title = "Fullscreen", .keys = nk(&.{.fullscreen}) },
        .{ .title = "Hide the header bar", .keys = nk(&.{.chrome}) },
    } },
    .{ .title = "Bookmarks", .items = &.{
        .{ .title = "Bookmark this place, or remove its bookmark", .keys = nk(&.{.bookmark}) },
        .{ .title = "Next / previous bookmark", .keys = nk(&.{ .bookmark_next, .bookmark_prev }) },
        .{ .title = "Mark this place with a letter (type the letter next, e.g. ma)", .keys = nk(&.{.mark}) },
        .{ .title = "Go to a mark (type its letter next, e.g. 'a)", .keys = nk(&.{.goto_mark}) },
        .{ .title = "Bookmarks sidebar", .keys = nk(&.{.bookmarks}) },
    } },
    .{ .title = "General", .items = &.{
        .{ .title = "Open a document", .keys = nk(&.{.open}) },
        .{ .title = "Reload", .keys = nk(&.{.reload}) },
        .{ .title = "Keyboard shortcuts", .keys = nk(&.{.help}) },
        .{ .title = "Close the pane", .keys = nk(&.{.close_pane}) },
        .{ .title = "Close the window", .keys = nk(&.{.quit}) },
    } },
    .{ .title = "Annotations", .items = &.{
        .{ .title = "Select text by word labels", .keys = nk(&.{.visual}) },
        .{ .title = "Extend the selection", .keys = vk(&.{ .left, .right, .word_next, .word_prev, .word_end, .down, .up, .line_start, .line_end }) },
        .{ .title = "Highlight, underline or strike out", .keys = vk(&.{ .highlight, .underline, .strikeout }) },
        .{ .title = "Highlight with a note", .keys = vk(&.{.highlight_note}) },
        .{ .title = "Copy the selection", .keys = vk(&.{.copy}) },
        .{ .title = "Add a sticky note", .keys = nk(&.{.add_note}) },
        .{ .title = "Add a text box (or double-click the page)", .keys = nk(&.{.add_text}) },
        .{ .title = "Text box: color, size and frame while typing", .keys = fx("<ctrl>1 <ctrl>0 <ctrl>equal <ctrl>minus <ctrl>b") },
        .{ .title = "Text box: cycle the font while typing", .keys = fx("<ctrl>f") },
        .{ .title = "Selected text box: size and frame", .keys = fx("less greater <shift>b") },
        .{ .title = "Move the selected note, drawing or text box", .keys = fx("<shift>h <shift>j <shift>k <shift>l") },
        .{ .title = "Pick a color", .keys = fx("1 2 3 4 5 6") },
        .{ .title = "Edit the note of the selected annotation", .keys = nk(&.{.edit}) },
        .{ .title = "Delete the selected annotation", .keys = nk(&.{.delete}) },
        .{ .title = "Undo", .keys = nk(&.{.undo}) },
        .{ .title = "Redo", .keys = nk(&.{.redo}) },
        .{ .title = "Notes sidebar (annotations)", .keys = nk(&.{.annotations}) },
        .{ .title = "Save annotations into the PDF", .keys = nk(&.{.write}) },
    } },
    .{ .title = "Drawing", .items = &.{
        .{ .title = "Draw mode on or off", .keys = nk(&.{.draw}) },
        .{ .title = "Pen / marker", .keys = dk(&.{ .pen, .marker }) },
        .{ .title = "Line / arrow", .keys = dk(&.{ .line, .arrow }) },
        .{ .title = "Rectangle / ellipse (hold Shift for straight lines, squares and circles)", .keys = dk(&.{ .rect, .ellipse }) },
        .{ .title = "Eraser (removes whole strokes)", .keys = dk(&.{.eraser}) },
        .{ .title = "Thinner / thicker", .keys = dk(&.{ .thinner, .thicker }) },
        .{ .title = "Color", .keys = dk(&.{ .color_1, .color_2, .color_3, .color_4, .color_5, .color_6 }) },
        .{ .title = "Leave draw mode", .keys = dk(&.{.done}) },
        .{ .title = "Selected drawing: thinner / thicker", .keys = fx("bracketleft bracketright") },
    } },
    .{ .title = "Tabs and Panes", .items = &.{
        .{ .title = "New tab", .keys = nk(&.{.tab_new}) },
        .{ .title = "Next / previous tab", .keys = nk(&.{ .tab_next, .tab_prev }) },
        .{ .title = "Go to tab N", .keys = nk(&.{ .tab_1, .tab_9 }) },
        .{ .title = "Split side by side", .keys = nk(&.{.pane_vsplit}) },
        .{ .title = "Split top and bottom", .keys = nk(&.{.pane_split}) },
        .{ .title = "Move to the pane left, below, above or right", .keys = nk(&.{ .pane_left, .pane_down, .pane_up, .pane_right }) },
        .{ .title = "Next / previous pane", .keys = nk(&.{ .pane_next, .pane_prev }) },
        .{ .title = "Close the other panes", .keys = nk(&.{.pane_only}) },
        .{ .title = "Make the panes equal", .keys = nk(&.{.pane_equalize}) },
    } },
};
