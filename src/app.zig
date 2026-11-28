//! Application and window: header bar, outline sidebar, command bar,
//! keyboard dispatch and session handling.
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
const Session = @import("session.zig").Session;

const Document = document.Document;
const gpa = std.heap.c_allocator;
const css = @embedFile("style.css");
const version = "0.1.0";

var session: Session = undefined;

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
}

fn onActivate(app: ?*c.GtkApplication, _: ?*anyopaque) callconv(.c) void {
    const r = Reader.create(app) catch return;
    c.gtk_window_present(r.window);
}

fn onOpen(app: ?*c.GtkApplication, files: [*c]?*c.GFile, n: c_int, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    for (0..@intCast(n)) |i| {
        const r = Reader.create(app) catch return;
        c.gtk_window_present(r.window);
        r.openFile(files[i].?, null);
    }
}

const BarMode = enum { command, search };

/// What the note editor is editing.
const NoteTarget = union(enum) { none, annot: u64, new: viewer_mod.PagePoint };

const Reader = struct {
    window: *c.GtkWindow,
    toasts: *c.AdwToastOverlay,
    split: *c.AdwOverlaySplitView,
    toolbar: *c.AdwToolbarView,
    title: *c.AdwWindowTitle,
    stack: *c.GtkStack,
    viewer: *Viewer,
    recolor_btn: *c.GtkToggleButton,

    outline_stack: *c.GtkStack,
    outline_list: *c.GtkListBox,
    outline: []document.OutlineItem = &.{},

    pill: *c.GtkRevealer,
    pill_label: *c.GtkLabel,
    pill_timeout: c_uint = 0,
    save_timeout: c_uint = 0,

    bar: *c.GtkRevealer,
    bar_prompt: *c.GtkLabel,
    bar_entry: *c.GtkWidget,
    bar_hint: *c.GtkLabel,
    bar_mode: BarMode = .command,
    bar_open: bool = false,

    keys: keymap.Keymap = .{},
    doc: ?Document = null,
    uri: [*c]u8 = null,
    style_handlers: [2]c_ulong = .{ 0, 0 },
    chrome: bool = true,
    shown_page: usize = std.math.maxInt(usize),

    store: annotations.Store,
    /// Fingerprint of the PDF the annotations belong to.
    fp: annotations.Fingerprint = .{},
    /// Store version last written to the sidecar file.
    saved_version: u64 = 0,
    annots_timeout: c_uint = 0,
    side_stack: *c.AdwViewStack,
    annot_stack: *c.GtkStack,
    annot_list: *c.GtkListBox,
    /// Annotation id of each list row.
    annot_ids: std.ArrayList(u64) = .empty,
    draw_btn: *c.GtkToggleButton,
    sel_pop: *c.GtkPopover,
    annot_pop: *c.GtkPopover,
    note_pop: *c.GtkPopover,
    note_view: *c.GtkTextView,
    note_title: *c.GtkLabel,
    note_target: NoteTarget = .none,
    mode_pill: bool = false,
    mode_buf: [192]u8 = undefined,

    fn create(app: ?*c.GtkApplication) !*Reader {
        const self = try gpa.create(Reader);
        errdefer gpa.destroy(self);
        const viewer = try Viewer.create(gpa);
        // Hold the drawing area so the viewer outlives the widget tree until onDestroy.
        _ = c.g_object_ref_sink(viewer.area);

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

        const side_stack: *c.AdwViewStack = @ptrCast(c.adw_view_stack_new());
        _ = c.adw_view_stack_add_titled_with_icon(side_stack, @ptrCast(@alignCast(outline_stack)), "contents", "Contents", "view-list-bullet-symbolic");
        _ = c.adw_view_stack_add_titled_with_icon(side_stack, @ptrCast(@alignCast(annot_stack)), "annotations", "Annotations", "document-edit-symbolic");
        const switcher = c.adw_view_switcher_new();
        c.adw_view_switcher_set_stack(@ptrCast(@alignCast(switcher)), side_stack);
        c.adw_view_switcher_set_policy(@ptrCast(@alignCast(switcher)), c.ADW_VIEW_SWITCHER_POLICY_WIDE);
        const side_view = c.adw_toolbar_view_new();
        const side_header = c.adw_header_bar_new();
        c.adw_header_bar_set_title_widget(@ptrCast(@alignCast(side_header)), switcher);
        c.adw_toolbar_view_add_top_bar(@ptrCast(@alignCast(side_view)), side_header);
        c.adw_toolbar_view_set_content(@ptrCast(@alignCast(side_view)), @ptrCast(@alignCast(side_stack)));

        const split: *c.AdwOverlaySplitView = @ptrCast(c.adw_overlay_split_view_new());
        c.adw_overlay_split_view_set_sidebar(split, side_view);
        c.adw_overlay_split_view_set_show_sidebar(split, 0);
        c.adw_overlay_split_view_set_max_sidebar_width(split, 340);

        // Header bar.
        const title: *c.AdwWindowTitle = @ptrCast(c.adw_window_title_new("Folio", ""));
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

        const menu = c.g_menu_new();
        const file_section = c.g_menu_new();
        c.g_menu_append(file_section, "Open…", "win.open");
        c.g_menu_append(file_section, "Reload", "win.reload");
        c.g_menu_append_section(menu, null, @ptrCast(@alignCast(file_section)));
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

        // Empty state.
        const empty = c.adw_status_page_new();
        c.adw_status_page_set_icon_name(@ptrCast(@alignCast(empty)), "x-office-document-symbolic");
        c.adw_status_page_set_title(@ptrCast(@alignCast(empty)), "Open a Document");
        c.adw_status_page_set_description(@ptrCast(@alignCast(empty)), "Press o to choose a PDF, or drop one here");
        const empty_btn = c.gtk_button_new_with_label("Open Document…");
        gtk.addClass(empty_btn, "pill");
        gtk.addClass(empty_btn, "suggested-action");
        c.gtk_widget_set_halign(empty_btn, c.GTK_ALIGN_CENTER);
        c.gtk_actionable_set_action_name(@ptrCast(@alignCast(empty_btn)), "win.open");
        c.adw_status_page_set_child(@ptrCast(@alignCast(empty)), empty_btn);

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
        const annot_pop = makePopover(viewer.area, annot_box, false);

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
        c.gtk_overlay_add_overlay(@ptrCast(@alignCast(overlay)), @ptrCast(@alignCast(pill)));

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

        const stack: *c.GtkStack = @ptrCast(c.gtk_stack_new());
        c.gtk_stack_set_transition_type(stack, c.GTK_STACK_TRANSITION_TYPE_CROSSFADE);
        _ = c.gtk_stack_add_named(stack, empty, "empty");
        _ = c.gtk_stack_add_named(stack, overlay, "doc");

        const toolbar: *c.AdwToolbarView = @ptrCast(c.adw_toolbar_view_new());
        c.adw_toolbar_view_set_top_bar_style(toolbar, c.ADW_TOOLBAR_RAISED);
        c.adw_toolbar_view_add_top_bar(toolbar, header);
        c.adw_toolbar_view_set_content(toolbar, @ptrCast(@alignCast(stack)));
        c.adw_overlay_split_view_set_content(split, @ptrCast(@alignCast(toolbar)));

        const toasts: *c.AdwToastOverlay = @ptrCast(c.adw_toast_overlay_new());
        c.adw_toast_overlay_set_child(toasts, @ptrCast(@alignCast(split)));
        c.adw_application_window_set_content(@ptrCast(@alignCast(win)), @ptrCast(@alignCast(toasts)));

        self.* = .{
            .window = win,
            .toasts = toasts,
            .split = split,
            .toolbar = toolbar,
            .title = title,
            .stack = stack,
            .viewer = viewer,
            .recolor_btn = @ptrCast(@alignCast(recolor_btn)),
            .outline_stack = outline_stack,
            .outline_list = outline_list,
            .pill = pill,
            .pill_label = pill_label,
            .bar = bar,
            .bar_prompt = bar_prompt,
            .bar_entry = bar_entry,
            .bar_hint = bar_hint,
            .store = annotations.Store.init(gpa),
            .side_stack = side_stack,
            .annot_stack = annot_stack,
            .annot_list = annot_list,
            .draw_btn = @ptrCast(@alignCast(draw_btn)),
            .sel_pop = sel_pop,
            .annot_pop = annot_pop,
            .note_pop = note_pop,
            .note_view = note_view,
            .note_title = note_title,
        };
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
        };

        gtk.connect(outline_list, "row-activated", &onOutlineActivated, self);
        gtk.connect(recolor_btn, "toggled", &onRecolorToggled, self);
        gtk.connect(search_btn, "clicked", &onSearchClicked, self);
        gtk.connect(annot_list, "row-activated", &onAnnotActivated, self);
        gtk.connect(draw_btn, "toggled", &onDrawToggled, self);
        gtk.connect(bar_entry, "changed", &onBarChanged, self);
        gtk.connect(bar_entry, "activate", &onBarActivate, self);
        gtk.connect(win, "close-request", &onCloseRequest, self);
        gtk.connect(win, "destroy", &onDestroy, self);

        const keys = c.gtk_event_controller_key_new();
        c.gtk_event_controller_set_propagation_phase(keys, c.GTK_PHASE_CAPTURE);
        gtk.connect(keys, "key-pressed", &onKeyPressed, self);
        c.gtk_widget_add_controller(@ptrCast(@alignCast(win)), keys);

        const drop = c.gtk_drop_target_new(c.g_file_get_type(), c.GDK_ACTION_COPY);
        gtk.connect(drop, "drop", &onDrop, self);
        c.gtk_widget_add_controller(@ptrCast(@alignCast(win)), @ptrCast(@alignCast(drop)));

        self.addAction("open", &actOpen);
        self.addAction("reload", &actReload);
        self.addAction("help", &actHelp);
        self.addAction("about", &actAbout);

        const sm = c.adw_style_manager_get_default();
        self.style_handlers[0] = c.g_signal_connect_data(sm, "notify::dark", @ptrCast(&onStyleChanged), self, null, 0);
        self.style_handlers[1] = c.g_signal_connect_data(sm, "notify::accent-color-rgba", @ptrCast(&onStyleChanged), self, null, 0);
        self.syncStyle();
        viewer.setStore(&self.store);

        c.gtk_toggle_button_set_active(self.recolor_btn, @intFromBool(session.recolor()));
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

    // ----- documents -----

    fn openFile(self: *Reader, file: *c.GFile, st: ?layout.ViewState) void {
        var err: ?*c.GError = null;
        const doc = Document.open(gpa, file, &err) catch {
            const name = c.g_file_get_basename(file);
            defer c.g_free(name);
            self.toast("Could not open {s}: {s}", .{ gtk.cstr(name), if (err) |e| gtk.cstr(e.message) else "unknown error" });
            if (err) |e| c.g_error_free(e);
            return;
        };
        self.closeDocument();
        self.doc = doc;
        self.uri = c.g_file_get_uri(file);
        const t = doc.title();
        defer c.g_free(t);
        c.adw_window_title_set_title(self.title, t);
        c.gtk_window_set_title(self.window, t);

        self.loadOutline();
        self.loadAnnots();
        c.gtk_stack_set_visible_child_name(self.stack, "doc");
        self.viewer.setDocument(&self.doc.?, st orelse session.get(@ptrCast(@alignCast(self.uri))));
        _ = c.gtk_widget_grab_focus(self.viewer.area);
        self.updateStatus();
    }

    /// Save the reading position and drop the document.
    fn closeDocument(self: *Reader) void {
        self.saveSession();
        self.saveAnnots();
        self.note_target = .none;
        c.gtk_popover_popdown(self.note_pop);
        c.gtk_popover_popdown(self.sel_pop);
        c.gtk_popover_popdown(self.annot_pop);
        self.viewer.setDocument(null, null);
        if (self.doc) |*d| d.deinit(gpa);
        self.doc = null;
        c.g_free(self.uri);
        self.uri = null;
        Document.freeOutline(gpa, self.outline);
        self.outline = &.{};
        self.shown_page = std.math.maxInt(usize);
        self.store.clear();
        self.saved_version = self.store.version;
        self.rebuildAnnotList();
    }

    fn saveSession(self: *Reader) void {
        if (self.doc == null or self.uri == null) return;
        session.put(@ptrCast(@alignCast(self.uri)), self.viewer.state());
        session.save();
    }

    fn reload(self: *Reader) void {
        const d = self.doc orelse return self.toast("No document to reload", .{});
        const file = d.file;
        _ = c.g_object_ref(file);
        defer c.g_object_unref(file);
        self.openFile(file, self.viewer.state());
        self.toast("Reloaded", .{});
    }

    fn expandPath(buf: []u8, path: []const u8) [:0]const u8 {
        return if (std.mem.startsWith(u8, path, "~/"))
            gtk.printZ(buf, "{s}/{s}", .{ gtk.cstr(c.g_get_home_dir()), path[2..] })
        else
            gtk.printZ(buf, "{s}", .{path});
    }

    fn openPath(self: *Reader, path: []const u8) void {
        var buf: [4096]u8 = undefined;
        const file = c.g_file_new_for_commandline_arg(expandPath(&buf, path));
        defer c.g_object_unref(file);
        self.openFile(file.?, null);
    }

    fn openDialog(self: *Reader) void {
        const dialog = c.gtk_file_dialog_new();
        defer c.g_object_unref(dialog);
        c.gtk_file_dialog_set_title(dialog, "Open Document");
        const filter = c.gtk_file_filter_new();
        c.gtk_file_filter_set_name(filter, "PDF Documents");
        c.gtk_file_filter_add_mime_type(filter, "application/pdf");
        c.gtk_file_filter_add_suffix(filter, "pdf");
        const filters = c.g_list_store_new(c.gtk_file_filter_get_type());
        c.g_list_store_append(filters, filter);
        c.gtk_file_dialog_set_filters(dialog, @ptrCast(@alignCast(filters)));
        c.gtk_file_dialog_set_default_filter(dialog, filter);
        c.g_object_unref(filters);
        c.g_object_unref(filter);
        if (self.doc) |d| {
            if (c.g_file_get_parent(d.file)) |parent| {
                c.gtk_file_dialog_set_initial_folder(dialog, parent);
                c.g_object_unref(parent);
            }
        }
        c.gtk_file_dialog_open(dialog, self.window, null, @ptrCast(&onDialogDone), self);
    }

    fn onDialogDone(source: ?*anyopaque, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        var err: ?*c.GError = null;
        const file = c.gtk_file_dialog_open_finish(@ptrCast(@alignCast(source)), res, @ptrCast(&err));
        if (err) |e| c.g_error_free(e);
        if (file) |chosen| {
            self.openFile(chosen, null);
            c.g_object_unref(chosen);
        }
    }

    // ----- outline -----

    fn loadOutline(self: *Reader) void {
        c.gtk_list_box_remove_all(self.outline_list);
        self.outline = self.doc.?.outline(gpa) catch &.{};
        c.gtk_stack_set_visible_child_name(self.outline_stack, if (self.outline.len > 0) "list" else "empty");
        for (self.outline) |item| {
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
        const idx: usize = @intCast(c.gtk_list_box_row_get_index(row));
        if (idx >= self.outline.len) return;
        const item = self.outline[idx];
        const page = item.page orelse return;
        if (item.y) |y| self.viewer.gotoPoint(page, y) else self.viewer.gotoPage(page);
        if (c.adw_overlay_split_view_get_collapsed(self.split) != 0) self.hideOutline();
    }

    /// Show the sidebar page name ("contents" or "annotations"), or hide
    /// the sidebar when that page is already shown.
    fn toggleSidebar(self: *Reader, name: [*:0]const u8) void {
        const shown = c.adw_overlay_split_view_get_show_sidebar(self.split) != 0;
        const current = c.adw_view_stack_get_visible_child_name(self.side_stack);
        if (shown and current != null and std.mem.orderZ(u8, @ptrCast(current), name) == .eq) return self.hideOutline();
        c.adw_view_stack_set_visible_child_name(self.side_stack, name);
        c.adw_overlay_split_view_set_show_sidebar(self.split, 1);
        if (name[0] == 'a') return self.focusAnnotRow();
        if (self.outline.len == 0) return;
        // Focus the entry of the section being read.
        const page = self.viewer.currentPage();
        var best: usize = 0;
        for (self.outline, 0..) |item, i| {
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
        _ = c.gtk_widget_grab_focus(self.viewer.area);
    }

    fn listFocused(self: *Reader, list: *c.GtkListBox) bool {
        const focus = c.gtk_window_get_focus(self.window) orelse return false;
        return focus == @as(*c.GtkWidget, @ptrCast(@alignCast(list))) or c.gtk_widget_is_ancestor(focus, @ptrCast(@alignCast(list))) != 0;
    }

    // ----- status -----

    fn onViewerChanged(ctx: ?*anyopaque) void {
        const self = from(ctx);
        self.updateStatus();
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

    fn updateStatus(self: *Reader) void {
        const v = self.viewer;
        const n = v.pageCount();
        if (self.doc == null or n == 0) {
            c.adw_window_title_set_subtitle(self.title, "");
            return;
        }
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
        if (self.store.dirty) len += (std.fmt.bufPrint(buf[len..], "  \u{00b7}  Edited", .{}) catch @as([]u8, buf[0..0])).len;
        buf[@min(len, buf.len - 1)] = 0;
        c.adw_window_title_set_subtitle(self.title, &buf);
        if (page != self.shown_page) {
            const first = self.shown_page == std.math.maxInt(usize);
            self.shown_page = page;
            if (!first) {
                var pbuf: [32]u8 = undefined;
                self.showPill(gtk.printZ(&pbuf, "{d} / {d}", .{ page + 1, n }));
            }
        }
    }

    fn showPill(self: *Reader, text: [*:0]const u8) void {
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
        if (!self.keys.isPending()) c.gtk_revealer_set_reveal_child(self.pill, 0);
        return 0;
    }

    fn toast(self: *Reader, comptime fmt: []const u8, args: anytype) void {
        var buf: [512]u8 = undefined;
        const t = c.adw_toast_new(gtk.printZ(&buf, fmt, args));
        c.adw_toast_set_use_markup(t, 0);
        c.adw_toast_set_timeout(t, 3);
        c.adw_toast_overlay_add_toast(self.toasts, t);
    }

    fn syncStyle(self: *Reader) void {
        const sm = c.adw_style_manager_get_default();
        var accent: [3]f64 = .{ 0.21, 0.52, 0.89 };
        if (c.adw_style_manager_get_accent_color_rgba(sm)) |rgba| {
            accent = .{ rgba.*.red, rgba.*.green, rgba.*.blue };
            c.gdk_rgba_free(rgba);
        }
        self.viewer.setStyle(c.adw_style_manager_get_dark(sm) != 0, accent);
    }

    fn onStyleChanged(_: ?*anyopaque, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        from(data).syncStyle();
    }

    // ----- command and search bar -----

    fn openBar(self: *Reader, mode: BarMode) void {
        if (mode == .search and self.doc == null) return self.toast("Open a document to search", .{});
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
        _ = c.gtk_widget_grab_focus(self.viewer.area);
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
            .search => self.viewer.search(self.barText()),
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
            .search => if (!self.viewer.searching() and self.viewer.matchCount() == 0 and text.len > 0)
                self.toast("No matches for \u{201c}{s}\u{201d}", .{text}),
        }
    }

    fn completeBar(self: *Reader) void {
        if (self.bar_mode != .command) return;
        const name = commands.complete(self.barText()) orelse return;
        var buf: [64]u8 = undefined;
        c.gtk_editable_set_text(@ptrCast(@alignCast(self.bar_entry)), gtk.printZ(&buf, "{s} ", .{name}));
        c.gtk_editable_set_position(@ptrCast(@alignCast(self.bar_entry)), -1);
    }

    fn runCommand(self: *Reader, text: []const u8) void {
        const v = self.viewer;
        switch (commands.parse(text)) {
            .none => {},
            .goto => |n| self.gotoPageNumber(n),
            .zoom => |pct| v.setZoomPercent(pct),
            .fit_width => v.setFit(.width),
            .fit_page => v.setFit(.page),
            .find => |needle| v.search(needle),
            .open => |path| if (path) |p| self.openPath(p) else self.openDialog(),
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
            .quit => c.gtk_window_close(self.window),
            .write => |path| self.writeAnnots(path),
            .annotations => self.toggleSidebar("annotations"),
            .color => |i| if (v.selectedAnnot()) |id| self.recolorAnnot(id, i) else v.setColor(i),
            .draw => v.setDrawMode(v.mode != .draw),
            .usage => |u| self.toast("Usage: :{s}", .{u}),
            .unknown => |w| self.toast("Unknown command: {s}", .{w}),
        }
    }

    // ----- keyboard -----

    fn onKeyPressed(_: ?*anyopaque, keyval: c_uint, _: c_uint, mods: c.GdkModifierType, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = from(data);
        if (self.bar_open) {
            switch (keyval) {
                c.GDK_KEY_Escape => {
                    if (self.bar_mode == .search) self.viewer.clearSearch();
                    self.closeBar();
                },
                c.GDK_KEY_Tab => self.completeBar(),
                else => return 0,
            }
            return 1;
        }
        if (c.gtk_widget_get_visible(@ptrCast(@alignCast(self.note_pop))) != 0) return 0;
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
        const key = toKey(keyval, mods) orelse return 0;
        if (self.doc != null and self.modeKey(key)) return 1;
        const action = self.keys.feed(key);
        if (self.keys.isPending()) {
            var buf: [32]u8 = undefined;
            const pending = self.keys.describe(&buf);
            var zbuf: [40]u8 = undefined;
            self.showPill(gtk.printZ(&zbuf, "{s}\u{2026}", .{pending}));
            return 1;
        }
        const a = action orelse return 0;
        if (self.doc == null and needsDocument(a)) return 1;
        self.dispatch(a);
        return 1;
    }

    fn emitMove(list: *c.GtkListBox, dir: c_int) c.gboolean {
        c.g_signal_emit_by_name(@ptrCast(@alignCast(list)), "move-cursor", c.GTK_MOVEMENT_DISPLAY_LINES, dir, @as(c_int, 0), @as(c_int, 0));
        return 1;
    }

    fn dispatch(self: *Reader, a: keymap.Action) void {
        const v = self.viewer;
        switch (a) {
            .scroll_down => |n| v.scrollLines(0, f(n)),
            .scroll_up => |n| v.scrollLines(0, -f(n)),
            .scroll_left => |n| v.scrollLines(-f(n), 0),
            .scroll_right => |n| v.scrollLines(f(n), 0),
            .half_down => |n| v.scrollScreens(0.5 * f(n)),
            .half_up => |n| v.scrollScreens(-0.5 * f(n)),
            .screen_down => |n| v.scrollScreens(f(n)),
            .screen_up => |n| v.scrollScreens(-f(n)),
            .next_page => |n| v.nextPage(n),
            .prev_page => |n| v.prevPage(n),
            .first_page => v.gotoPage(0),
            .last_page => v.gotoEnd(),
            .goto_page => |n| self.gotoPageNumber(n),
            .zoom_in => |n| v.zoomBy(f(n)),
            .zoom_out => |n| v.zoomBy(-f(n)),
            .zoom_reset => v.setZoomPercent(100),
            .fit_width => v.setFit(.width),
            .fit_page => v.setFit(.page),
            .search => self.openBar(.search),
            .search_next => |n| self.stepMatch(true, n),
            .search_prev => |n| self.stepMatch(false, n),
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
            .visual => if (!v.startHints(.visual)) self.toast("No text on screen", .{}),
            .add_note => if (!v.startHints(.note)) self.toast("No text on screen", .{}),
            .draw => v.setDrawMode(v.mode != .draw),
            .toggle_annotations => self.toggleSidebar("annotations"),
            .delete_annot => self.deleteAnnot(v.selectedAnnot()),
            .edit_annot => if (v.selectedAnnot()) |id| self.openNote(.{ .annot = id }) else self.toast("Select an annotation first", .{}),
            .undo => |n| self.undoRedo(true, n),
            .redo => |n| self.undoRedo(false, n),
            .write => self.writeAnnots(null),
            .escape => {
                c.gtk_revealer_set_reveal_child(self.pill, 0);
                if (v.hasSearch()) v.clearSearch() else if (c.gtk_window_is_fullscreen(self.window) != 0) c.gtk_window_unfullscreen(self.window);
            },
        }
    }

    fn gotoPageNumber(self: *Reader, n: u32) void {
        const count = self.viewer.pageCount();
        if (n < 1 or n > count) return self.toast("No page {d}; the document has {d} pages", .{ n, count });
        self.viewer.gotoPage(n - 1);
    }

    fn stepMatch(self: *Reader, forward: bool, n: u32) void {
        const v = self.viewer;
        if (!v.hasSearch()) return self.toast("Press / to search", .{});
        if (v.matchCount() == 0) return self.toast("{s}", .{if (v.searching()) "Still searching\u{2026}" else "No matches"});
        v.nextMatch(forward, n);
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
            for (sec.items) |it| c.adw_shortcuts_section_add(section, c.adw_shortcuts_item_new(it[0], it[1]));
            c.adw_shortcuts_dialog_add(@ptrCast(@alignCast(dialog)), section);
        }
        c.adw_dialog_present(@ptrCast(@alignCast(dialog)), @ptrCast(@alignCast(self.window)));
    }

    // ----- annotations -----

    fn sidecarPath(self: *Reader) [*c]u8 {
        const sum = c.g_compute_checksum_for_string(c.G_CHECKSUM_SHA256, self.uri, -1);
        defer c.g_free(sum);
        var buf: [96]u8 = undefined;
        const name = gtk.printZ(&buf, "{s}.json", .{gtk.cstr(sum)});
        return c.g_build_filename(c.g_get_user_state_dir(), "folio", "annotations", name.ptr, @as(?*anyopaque, null));
    }

    /// Load annotations from the sidecar file, or from the PDF when the
    /// sidecar is missing or belongs to an older version of the file.
    fn loadAnnots(self: *Reader) void {
        const d = &self.doc.?;
        self.fp = d.fingerprint();
        self.store.clear();
        defer {
            self.saved_version = self.store.version;
            self.viewer.annotsChanged();
            self.rebuildAnnotList();
        }
        const path = self.sidecarPath();
        defer c.g_free(path);
        var contents: [*c]u8 = null;
        var len: c.gsize = 0;
        if (c.g_file_get_contents(path, &contents, &len, null) != 0) {
            defer c.g_free(contents);
            if (annotations.fromJson(gpa, contents[0..@intCast(len)])) |loaded| {
                const same = loaded.pdf.size == self.fp.size and loaded.pdf.mtime == self.fp.mtime;
                if (same or loaded.dirty) {
                    if (!same) self.toast("The PDF changed on disk; showing Folio\u{2019}s unsaved annotations", .{});
                    self.store.adopt(loaded.items, loaded.dirty) catch {};
                    gpa.free(loaded.items);
                    return;
                }
                loaded.deinit(gpa);
            } else |_| self.toast("Could not read the saved annotations", .{});
        }
        var list: std.ArrayList(annotations.Annot) = .empty;
        defer list.deinit(gpa);
        d.importAnnots(gpa, &list) catch {};
        self.store.adopt(list.items, false) catch {};
    }

    /// Write the store to the sidecar file if it changed.
    fn saveAnnots(self: *Reader) void {
        if (self.annots_timeout != 0) _ = c.g_source_remove(self.annots_timeout);
        self.annots_timeout = 0;
        if (self.doc == null or self.uri == null) return;
        if (self.store.version == self.saved_version) return;
        const path = self.sidecarPath();
        defer c.g_free(path);
        if (self.store.items.items.len == 0 and !self.store.dirty) {
            const file = c.g_file_new_for_path(path);
            defer c.g_object_unref(file);
            _ = c.g_file_delete(file, null, null);
        } else {
            const json = self.store.toJson(gpa, std.mem.span(@as([*:0]const u8, @ptrCast(self.uri))), self.fp) catch return;
            defer gpa.free(json);
            const dir = c.g_path_get_dirname(path);
            defer c.g_free(dir);
            _ = c.g_mkdir_with_parents(dir, 0o700);
            var err: ?*c.GError = null;
            if (c.g_file_set_contents(path, json.ptr, @intCast(json.len), @ptrCast(&err)) == 0) {
                self.toast("Could not save annotations: {s}", .{if (err) |e| gtk.cstr(e.message) else "unknown error"});
                if (err) |e| c.g_error_free(e);
                return;
            }
        }
        self.saved_version = self.store.version;
    }

    fn onAnnotsTimeout(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = from(data);
        self.annots_timeout = 0;
        self.saveAnnots();
        return 0;
    }

    /// Save the annotations into the PDF, or into a copy at path.
    fn writeAnnots(self: *Reader, path: ?[]const u8) void {
        if (self.doc == null) return self.toast("No document", .{});
        const d = &self.doc.?;
        var target: ?*c.GFile = null;
        defer if (target) |t| c.g_object_unref(t);
        if (path) |p| {
            var buf: [4096]u8 = undefined;
            target = c.g_file_new_for_commandline_arg(expandPath(&buf, p));
        }
        var err: ?*c.GError = null;
        defer if (err) |e| c.g_error_free(e);
        d.save(gpa, self.store.items.items, target, &err) catch |e| {
            return self.toast("Could not save: {s}", .{if (err) |x| gtk.cstr(x.message) else @errorName(e)});
        };
        if (target) |t| if (c.g_file_equal(t, d.file) == 0) return self.toast("Saved a copy with annotations to {s}", .{path.?});
        self.store.dirty = false;
        self.store.version +%= 1;
        self.fp = d.fingerprint();
        self.saveAnnots();
        self.updateStatus();
        self.toast("Saved annotations into the PDF", .{});
    }

    /// Refresh everything that shows annotations after the store changed.
    fn annotsEdited(self: *Reader) void {
        self.viewer.annotsChanged();
        self.rebuildAnnotList();
        self.updateStatus();
        self.syncPopovers();
        if (self.annots_timeout == 0) self.annots_timeout = c.g_timeout_add(1000, @ptrCast(&onAnnotsTimeout), self);
    }

    fn rebuildAnnotList(self: *Reader) void {
        c.gtk_list_box_remove_all(self.annot_list);
        self.annot_ids.clearRetainingCapacity();
        for (self.store.items.items) |a| {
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
            const main_text = if (a.kind == .note) a.contents else a.text;
            if (main_text.len > 0) {
                const l = textLabel(main_text);
                gtk.addClass(l, "annot-text");
                c.gtk_box_append(@ptrCast(@alignCast(col)), l);
            }
            if (a.kind != .note and a.contents.len > 0) {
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
        const page = self.viewer.currentPage();
        const sel = self.viewer.selectedAnnot();
        var best: usize = 0;
        for (self.annot_ids.items, 0..) |id, i| {
            if (sel != null and sel.? == id) {
                best = i;
                break;
            }
            const a = self.store.get(id) orelse continue;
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
        const idx = self.selectedRow() orelse return;
        self.deleteAnnot(self.annot_ids.items[idx]);
        const n = self.annot_ids.items.len;
        if (n == 0) return self.hideOutline();
        self.focusRow(@min(idx, n - 1));
    }

    fn editRow(self: *Reader) void {
        const idx = self.selectedRow() orelse return;
        self.openNote(.{ .annot = self.annot_ids.items[idx] });
    }

    fn onAnnotActivated(_: ?*anyopaque, row: ?*c.GtkListBoxRow, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        const idx: usize = @intCast(c.gtk_list_box_row_get_index(row));
        if (idx >= self.annot_ids.items.len) return;
        const id = self.annot_ids.items[idx];
        self.viewer.revealAnnot(id);
        self.viewer.selectAnnot(id);
        if (c.adw_overlay_split_view_get_collapsed(self.split) != 0) self.hideOutline();
    }

    fn deleteAnnot(self: *Reader, id: ?u64) void {
        const target = id orelse return self.toast("Select an annotation first", .{});
        self.store.remove(target) catch return;
        self.annotsEdited();
        self.toast("Annotation deleted  \u{00b7}  u undoes", .{});
    }

    fn recolorAnnot(self: *Reader, id: u64, idx: usize) void {
        const a = self.store.get(id) orelse return;
        var updated = a.*;
        updated.color = annotations.colorFor(a.kind, idx);
        self.viewer.setColor(idx);
        if (updated.color == a.color) return;
        self.store.update(id, updated) catch return;
        self.annotsEdited();
    }

    fn undoRedo(self: *Reader, undo: bool, n: u32) void {
        var last: ?u64 = null;
        var done: u32 = 0;
        while (done < n) : (done += 1) {
            const r = (if (undo) self.store.undo() else self.store.redo()) catch break;
            last = r orelse break;
        }
        if (done == 0) return self.toast("{s}", .{if (undo) "Nothing to undo" else "Nothing to redo"});
        self.annotsEdited();
        if (last) |id| if (self.store.get(id) != null) {
            self.viewer.revealAnnot(id);
            self.viewer.selectAnnot(id);
        };
    }

    fn copySelection(self: *Reader) void {
        const s = self.viewer.selectionText() orelse return;
        defer gpa.free(s);
        const z = gpa.dupeSentinel(u8, s, 0) catch return;
        defer gpa.free(z);
        c.gdk_clipboard_set_text(c.gtk_widget_get_clipboard(self.viewer.area), z.ptr);
        self.viewer.cancelMode();
        self.toast("Copied", .{});
    }

    /// Keys of the annotation modes; returns true when the key was used.
    fn modeKey(self: *Reader, key: keymap.Key) bool {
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
                if (key.special == .escape or (!key.ctrl and key.char == 'D')) {
                    v.setDrawMode(false);
                    return true;
                }
                if (digit and !self.keys.isPending()) {
                    v.setColor(key.char - '1');
                    return true;
                }
                return false;
            },
            .normal => {
                const id = v.selectedAnnot() orelse return false;
                if (self.keys.isPending()) return false;
                if (key.special == .escape) {
                    v.selectAnnot(null);
                    return true;
                }
                if (digit) {
                    self.recolorAnnot(id, key.char - '1');
                    return true;
                }
                return false;
            },
        }
    }

    fn modeText(self: *Reader) ?[:0]const u8 {
        const v = self.viewer;
        const color = annotations.palette[v.color_idx].name;
        return switch (v.mode) {
            .hint => "Type the label of a word  \u{00b7}  Esc cancels",
            .visual => gtk.printZ(&self.mode_buf, "VISUAL  \u{00b7}  {s}  \u{00b7}  a highlight  u underline  x strike  n note  y copy  \u{00b7}  1\u{2013}6 color", .{color}),
            .draw => gtk.printZ(&self.mode_buf, "DRAW  \u{00b7}  {s}  \u{00b7}  drag to draw  \u{00b7}  1\u{2013}6 color  u undo  \u{00b7}  Esc done", .{color}),
            .normal => blk: {
                const id = v.selectedAnnot() orelse break :blk null;
                const a = self.store.get(id) orelse break :blk null;
                break :blk gtk.printZ(&self.mode_buf, "{s}  \u{00b7}  1\u{2013}6 color  e note  d delete  \u{00b7}  Esc", .{a.kind.label()});
            },
        };
    }

    /// Keep the popovers next to what they belong to.
    fn syncPopovers(self: *Reader) void {
        const v = self.viewer;
        if (v.mode != .visual) {
            c.gtk_popover_popdown(self.sel_pop);
        } else if (isVisible(self.sel_pop)) {
            if (v.selectionPoint()) |pt| pointTo(self.sel_pop, .{ pt[0], pt[1], 1, 1 });
        }
        if (v.selectedAnnot()) |id| {
            if (isVisible(self.annot_pop)) if (v.annotWidgetRect(id)) |r| pointTo(self.annot_pop, r);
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

    fn openNote(self: *Reader, target: NoteTarget) void {
        var body: []const u8 = "";
        var title: [*:0]const u8 = "New Note";
        switch (target) {
            .none => return,
            .annot => |id| {
                const a = self.store.get(id) orelse return;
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

    fn saveNote(self: *Reader) void {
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
                const id = self.store.add(.{
                    .kind = .note,
                    .page = pp.page,
                    .color = annotations.colorFor(.note, self.viewer.color_idx),
                    .rects = &rect,
                    .contents = body,
                }) catch return;
                self.viewer.selectAnnot(id);
            },
            .annot => |id| {
                const a = self.store.get(id) orelse return;
                if (std.mem.eql(u8, a.contents, body)) return;
                var updated = a.*;
                updated.contents = body;
                self.store.update(id, updated) catch return;
            },
        }
        self.annotsEdited();
    }

    fn onAnnotsChanged(ctx: ?*anyopaque) void {
        from(ctx).annotsEdited();
    }

    fn onModeChanged(ctx: ?*anyopaque) void {
        const self = from(ctx);
        const drawing = self.viewer.mode == .draw;
        if ((c.gtk_toggle_button_get_active(self.draw_btn) != 0) != drawing) c.gtk_toggle_button_set_active(self.draw_btn, @intFromBool(drawing));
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

    fn onViewerMoved(ctx: ?*anyopaque) void {
        from(ctx).syncPopovers();
    }

    fn onSelectionDone(ctx: ?*anyopaque, wx: f64, wy: f64) void {
        const self = from(ctx);
        pointTo(self.sel_pop, .{ wx, wy, 1, 1 });
        c.gtk_popover_popup(self.sel_pop);
        _ = c.gtk_widget_grab_focus(self.viewer.area);
    }

    fn onAnnotClicked(ctx: ?*anyopaque, id: u64, wx: f64, wy: f64) void {
        const self = from(ctx);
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

    fn onDrawToggled(btn: ?*c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        const on = c.gtk_toggle_button_get_active(btn) != 0;
        if (on == (self.viewer.mode == .draw)) return;
        if (on and self.doc == null) return c.gtk_toggle_button_set_active(btn, 0);
        self.viewer.setDrawMode(on);
        _ = c.gtk_widget_grab_focus(self.viewer.area);
    }

    // ----- signal handlers -----

    fn onRecolorToggled(btn: ?*c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
        const on = c.gtk_toggle_button_get_active(btn) != 0;
        from(data).viewer.setRecolor(on);
        session.setRecolor(on);
        session.save();
    }

    fn onSearchClicked(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        from(data).openBar(.search);
    }

    fn onDrop(_: ?*anyopaque, value: ?*const c.GValue, _: f64, _: f64, data: ?*anyopaque) callconv(.c) c.gboolean {
        const obj = c.g_value_get_object(value) orelse return 0;
        from(data).openFile(@ptrCast(@alignCast(obj)), null);
        return 1;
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

    fn onCloseRequest(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = from(data);
        self.saveSession();
        self.saveAnnots();
        return 0;
    }

    fn onDestroy(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        const sm = c.adw_style_manager_get_default();
        for (self.style_handlers) |id| if (id != 0) c.g_signal_handler_disconnect(sm, id);
        if (self.save_timeout != 0) _ = c.g_source_remove(self.save_timeout);
        if (self.pill_timeout != 0) _ = c.g_source_remove(self.pill_timeout);
        self.saveAnnots();
        self.viewer.listener = .{};
        self.viewer.setDocument(null, null);
        self.viewer.setStore(null);
        c.gtk_widget_unparent(@ptrCast(@alignCast(self.sel_pop)));
        c.gtk_widget_unparent(@ptrCast(@alignCast(self.annot_pop)));
        c.gtk_widget_unparent(@ptrCast(@alignCast(self.note_pop)));
        c.g_object_unref(self.viewer.area);
        self.store.deinit();
        self.annot_ids.deinit(gpa);
        if (self.doc) |*d| d.deinit(gpa);
        c.g_free(self.uri);
        Document.freeOutline(gpa, self.outline);
        gpa.destroy(self);
    }
};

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
        gtk.addClass(b, gtk.printZ(&buf, "swatch-{s}", .{col.name}));
        c.gtk_widget_set_tooltip_text(b, gtk.printZ(&buf, "{s} ({d})", .{ col.name, i + 1 }));
        c.gtk_widget_set_focus_on_click(b, 0);
        c.gtk_widget_set_valign(b, c.GTK_ALIGN_CENTER);
        c.g_object_set_data(@ptrCast(@alignCast(b)), "folio-action", @ptrFromInt(i + 1));
        gtk.connect(b, "clicked", &Reader.onSwatch, data);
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
        .command, .toggle_outline, .toggle_recolor, .toggle_fullscreen, .toggle_chrome, .open_file, .help, .quit, .escape => false,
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
        c.GDK_KEY_F1 => .f1,
        c.GDK_KEY_F9 => .f9,
        c.GDK_KEY_F11 => .f11,
        else => .none,
    };
    if (key.special == .none) {
        const u = c.gdk_keyval_to_unicode(keyval);
        if (u == 0 or u > 0x10ffff) return null;
        key.char = @intCast(u);
    }
    return key;
}

const HelpSection = struct { title: [*:0]const u8, items: []const [2][*:0]const u8 };

const help_sections = [_]HelpSection{
    .{ .title = "Navigation", .items = &.{
        .{ "Scroll down / up", "j k" },
        .{ "Scroll left / right", "h l" },
        .{ "Half a screen down / up", "<ctrl>d <ctrl>u" },
        .{ "Screen down", "space Page_Down <ctrl>f" },
        .{ "Screen up", "<shift>space Page_Up <ctrl>b" },
        .{ "Next page", "<shift>j bracketright" },
        .{ "Previous page", "<shift>k bracketleft" },
        .{ "First page", "g+g Home" },
        .{ "Last page", "<shift>g End" },
        .{ "Go to page N (type the number first, e.g. 12G)", "<shift>g" },
    } },
    .{ .title = "Zoom", .items = &.{
        .{ "Zoom in", "plus <ctrl>equal" },
        .{ "Zoom out", "minus <ctrl>minus" },
        .{ "Actual size", "<ctrl>0" },
        .{ "Fit width", "s" },
        .{ "Fit page", "a" },
    } },
    .{ .title = "Search and Commands", .items = &.{
        .{ "Search", "slash" },
        .{ "Next match", "n" },
        .{ "Previous match", "<shift>n" },
        .{ "Command bar (goto, zoom, fit, find, open, theme…)", "colon" },
        .{ "Complete command", "Tab" },
    } },
    .{ .title = "View", .items = &.{
        .{ "Contents sidebar", "t F9" },
        .{ "Night mode", "i" },
        .{ "Fullscreen", "<shift>f F11" },
        .{ "Hide the header bar", "b" },
    } },
    .{ .title = "General", .items = &.{
        .{ "Open a document", "o <ctrl>o" },
        .{ "Reload", "<shift>r" },
        .{ "Keyboard shortcuts", "question F1" },
        .{ "Close the window", "q <ctrl>q" },
    } },
    .{ .title = "Annotations", .items = &.{
        .{ "Select text by word labels", "v" },
        .{ "Extend the selection", "h l w b e j k" },
        .{ "Highlight, underline or strike out", "a u x" },
        .{ "Highlight with a note", "n" },
        .{ "Copy the selection", "y" },
        .{ "Add a sticky note", "c" },
        .{ "Draw freehand", "<shift>d" },
        .{ "Pick a color", "1 2 3 4 5 6" },
        .{ "Edit the note of the selected annotation", "e" },
        .{ "Delete the selected annotation", "d Delete" },
        .{ "Undo / redo", "u <ctrl>r" },
        .{ "Annotations sidebar", "<shift>a" },
        .{ "Save annotations into the PDF", "<ctrl>s" },
    } },
};
