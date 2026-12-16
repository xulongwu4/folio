//! The document canvas: a widget with its own smooth scrolling, zooming,
//! page rendering on a worker thread, search highlighting, text selection
//! and annotations. Pages are drawn as GPU textures.
const std = @import("std");
const c = @import("c");
const gtk = @import("gtk.zig");
const layout = @import("layout.zig");
const document = @import("document.zig");
const text = @import("text.zig");
const figure = @import("figure.zig");
const annotations = @import("annotations.zig");
const bookmarks = @import("bookmarks.zig");
const freetext = @import("freetext.zig");
const config = @import("config.zig");
const canvas = @import("canvas.zig");
const render = @import("render.zig");

const Document = document.Document;
const Match = document.Match;
const ViewState = layout.ViewState;

/// Space kept above a page when jumping to it.
const page_pad: f64 = 12;
/// Upper bound on the pixels of one rendered page (64 MiB of ARGB).
const max_pixels: f64 = 16e6;
const min_scale: f64 = 0.1;
const max_scale: f64 = 8;
/// Pixels moved per j/k press or wheel notch.
fn lineStep() f64 {
    return config.current.scroll_step;
}

/// Pixels per point to render a page at, given the wanted value, within
/// max_pixels.
fn renderPx(s: layout.Size, px: f64) f64 {
    const area = s.w * s.h * px * px;
    return if (area > max_pixels) @sqrt(max_pixels / (s.w * s.h)) else px;
}

/// One zoom step multiplies the scale by this factor.
fn zoomStep() f64 {
    return 1 + config.current.zoom_step / 100;
}
/// Logical pixels per point at 100% zoom (96 dpi).
const unit_scale: f64 = 96.0 / 72.0;

/// How long the pointer rests on an internal link before its preview shows.
const preview_delay_ms = 350;
/// How long a hover preview stays after the pointer leaves the link,
/// so the pointer can move onto it.
const preview_hide_ms = 250;
/// Space between pages in the preview.
const preview_gap: f64 = 8;

const Cached = struct {
    texture: ?*c.GdkTexture = null,
    px: f64 = 0,
    /// Render in flight, and what was last asked for.
    job: ?*render.Job = null,
    job_px: f64 = 0,
    /// The last render failed; not retried with the same parameters.
    failed: bool = false,
};

/// What drawAnnot draws: day-mode highlight fills, which are multiplied
/// with the page, or everything else.
pub const Layer = enum { multiply, normal };

pub const Mode = enum { normal, hint, visual, draw };
pub const HintPurpose = enum { visual, note, freetext, follow, preview };
pub const HintResult = enum { pending, chosen, rejected };

/// A point on a page, in page points with a top-left origin.
pub const PagePoint = struct { page: u32, x: f64, y: f64 };

/// Selected text: a character range on one page.
pub const Selection = struct { page: u32, anchor: u32, cursor: u32 };

/// The tools of draw mode.
pub const Tool = enum {
    pen,
    marker,
    line,
    arrow,
    rect,
    ellipse,
    eraser,

    pub fn label(t: Tool) []const u8 {
        return switch (t) {
            .pen => "Pen",
            .marker => "Marker",
            .line => "Line",
            .arrow => "Arrow",
            .rect => "Rectangle",
            .ellipse => "Ellipse",
            .eraser => "Eraser",
        };
    }

    /// The kind of annotation the tool makes.
    pub fn kind(t: Tool) annotations.Kind {
        return switch (t) {
            .pen, .marker, .eraser => .ink,
            .line => .line,
            .arrow => .arrow,
            .rect => .rect,
            .ellipse => .ellipse,
        };
    }
};

/// A hint label's target: a character of the text layer, or for link
/// hints an index into the page's links.
const Hint = struct { page: u32, char: u32 };
const PreviewTex = struct { page: u32, tex: *c.GdkTexture };
pub const LinkRef = struct { page: u32, index: u32 };
const DragMode = enum { none, pan, select, annot, move, resize, ink, shape, erase, reshape };

/// What the event being handled says about the pointer.
const PointerInfo = struct { pressure: f64 = 1, eraser: bool = false, shift: bool = false };

pub const Listener = struct {
    ctx: ?*anyopaque = null,
    /// Page, zoom or search state changed.
    changed: ?*const fn (?*anyopaque) void = null,
    /// A search finished; the argument is the number of matches.
    search_done: ?*const fn (?*anyopaque, usize) void = null,
    /// The viewer added or changed annotations in the store.
    annots_changed: ?*const fn (?*anyopaque) void = null,
    /// Mode, selection, color or selected annotation changed.
    mode_changed: ?*const fn (?*anyopaque) void = null,
    /// A mouse selection ended at widget point (x, y).
    selection_done: ?*const fn (?*anyopaque, f64, f64) void = null,
    /// An annotation was clicked at widget point (x, y).
    annot_clicked: ?*const fn (?*anyopaque, u64, f64, f64) void = null,
    /// The user asked for a new sticky note at a page point.
    note_requested: ?*const fn (?*anyopaque, PagePoint) void = null,
    /// The view scrolled or zoomed.
    moved: ?*const fn (?*anyopaque) void = null,
    /// The user asked for a new text box with its top-left at a page point.
    text_requested: ?*const fn (?*anyopaque, PagePoint) void = null,
    /// The user asked to edit the text of a text box.
    text_edit: ?*const fn (?*anyopaque, u64) void = null,
};

pub const Viewer = struct {
    gpa: std.mem.Allocator,
    area: *c.GtkWidget,
    delegate: canvas.Delegate = .{},
    listener: Listener = .{},

    doc: ?*const Document = null,
    lay: ?layout.Layout = null,
    cache: []Cached = &.{},
    scale: f64 = 1,
    fit: layout.Fit = .width,
    pending: ?ViewState = null,

    view_w: f64 = 0,
    view_h: f64 = 0,
    dev: f64 = 1,
    // Current and target scroll offsets, in content pixels.
    x: f64 = 0,
    y: f64 = 0,
    tx: f64 = 0,
    ty: f64 = 0,
    // Kinetic velocity in pixels per second.
    vx: f64 = 0,
    vy: f64 = 0,
    tick_id: c_uint = 0,
    last_frame: i64 = 0,
    bar_alpha: f64 = 0,
    bar_hide_at: i64 = 0,
    render_id: c_uint = 0,

    recolor: bool = false,
    dark: bool = false,
    accent: [3]f64 = .{ 0.21, 0.52, 0.89 },

    pointer_x: f64 = 0,
    pointer_y: f64 = 0,
    drag_x: f64 = 0,
    drag_y: f64 = 0,
    pinch_base: f64 = 1,
    pinch_x: f64 = 0,
    pinch_y: f64 = 0,

    needle: ?[:0]u8 = null,
    case_sensitive: bool = false,
    matches: std.ArrayList(Match) = .empty,
    current: ?usize = null,
    search_id: c_uint = 0,
    search_start: usize = 0,
    search_scanned: usize = 0,

    last_page: usize = std.math.maxInt(usize),
    last_scale: f64 = 0,

    store: ?*annotations.Store = null,
    /// Bookmarks to mark on the pages.
    marks: ?*const bookmarks.List = null,
    /// Text layers, loaded on first use.
    texts: []?text.PageText = &.{},
    mode: Mode = .normal,
    hint_purpose: HintPurpose = .visual,
    hints: std.ArrayList(Hint) = .empty,
    hint_width: usize = 1,
    hint_typed: [8]u8 = undefined,
    hint_len: usize = 0,
    /// Links of each page, loaded on first use.
    links: []?[]document.Link = &.{},
    /// The link under the pointer, and the timer that previews it.
    hover_link: ?LinkRef = null,
    hover_timer: c_uint = 0,
    /// Popup that shows where an internal link leads.
    preview: ?*c.GtkPopover = null,
    preview_area: ?*c.GtkWidget = null,
    preview_label: ?*c.GtkLabel = null,
    preview_delegate: canvas.Delegate = .{},
    preview_link: ?LinkRef = null,
    /// Pages rendered for the preview, kept while it scrolls.
    preview_texs: [4]?PreviewTex = .{ null, null, null, null },
    /// Height of the popup in logical pixels.
    preview_h: f64 = 1,
    /// The document's zoom when the preview opened, in pixels per point.
    preview_k: f64 = 1,
    /// Left edge of the popup, in pixels from the line through the
    /// middle of the pages.
    preview_x: f64 = 0,
    /// The page at the top of the popup, and how far down it the top is.
    preview_page: u32 = 0,
    preview_y: f64 = 0,
    preview_hide_timer: c_uint = 0,
    /// The pointer is over the preview.
    preview_inside: bool = false,
    /// Opened from the keyboard: moving the pointer does not close it.
    preview_key: bool = false,
    sel: ?Selection = null,
    selected: ?u64 = null,
    color_idx: usize = 0,
    cursor_name: ?[*:0]const u8 = null,

    drag_mode: DragMode = .none,
    drag_sx: f64 = 0,
    drag_sy: f64 = 0,
    drag_page: u32 = 0,
    drag_char: u32 = 0,
    drag_id: u64 = 0,
    multi_click: bool = false,
    stroke: std.ArrayList(annotations.Point) = .empty,
    stroke_page: u32 = 0,
    /// Ink annotation that new strokes of this draw session extend.
    ink_id: ?u64 = null,
    /// Annotation being dragged: offset in points, or new wrap width.
    drag_dx: f64 = 0,
    drag_dy: f64 = 0,
    resize_w: f64 = 0,
    /// Text box hidden because the inline editor shows it.
    editing: ?u64 = null,

    /// Draw mode: the tool and the widths chosen in this session
    /// (0 = the width from the config file).
    tool: Tool = .pen,
    pen_width: f64 = 0,
    marker_width: f64 = 0,
    drag_gesture: ?*c.GtkGestureDrag = null,
    /// Handle of the selected drawing being dragged, and where it is.
    handle: usize = 0,
    drag_pt: annotations.Point = .{ .x = 0, .y = 0 },
    /// Last point the eraser touched, and how much it erased.
    erase_last: annotations.Point = .{ .x = 0, .y = 0 },
    erased: usize = 0,

    /// The viewer frees itself when its drawing area is finalized.
    pub fn create(gpa: std.mem.Allocator) !*Viewer {
        const self = try gpa.create(Viewer);
        self.* = .{ .gpa = gpa, .area = undefined };
        self.delegate = .{ .ctx = self, .snapshot = &onSnapshot, .resize = &onResize };
        const area = canvas.new(&self.delegate);
        self.area = area;
        c.gtk_widget_set_hexpand(area, 1);
        c.gtk_widget_set_vexpand(area, 1);
        c.gtk_widget_set_focusable(area, 1);
        c.gtk_widget_set_overflow(area, c.GTK_OVERFLOW_HIDDEN);
        c.g_object_weak_ref(@ptrCast(@alignCast(area)), @ptrCast(&onFinalized), self);

        const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES | c.GTK_EVENT_CONTROLLER_SCROLL_KINETIC);
        gtk.connect(scroll, "scroll", &onScroll, self);
        gtk.connect(scroll, "decelerate", &onDecelerate, self);
        c.gtk_widget_add_controller(area, scroll);

        const motion = c.gtk_event_controller_motion_new();
        gtk.connect(motion, "motion", &onMotion, self);
        gtk.connect(motion, "leave", &onLeave, self);
        c.gtk_widget_add_controller(area, motion);
        c.gtk_widget_set_has_tooltip(area, 1);
        gtk.connect(area, "query-tooltip", &onQueryTooltip, self);

        const drag = c.gtk_gesture_drag_new();
        self.drag_gesture = @ptrCast(@alignCast(drag));
        gtk.connect(drag, "drag-begin", &onDragBegin, self);
        gtk.connect(drag, "drag-update", &onDragUpdate, self);
        gtk.connect(drag, "drag-end", &onDragEnd, self);
        c.gtk_widget_add_controller(area, @ptrCast(@alignCast(drag)));

        const click = c.gtk_gesture_click_new();
        c.gtk_gesture_single_set_button(@ptrCast(@alignCast(click)), 0);
        gtk.connect(click, "pressed", &onClick, self);
        c.gtk_widget_add_controller(area, @ptrCast(@alignCast(click)));

        const zoom = c.gtk_gesture_zoom_new();
        gtk.connect(zoom, "begin", &onPinchBegin, self);
        gtk.connect(zoom, "scale-changed", &onPinchScale, self);
        c.gtk_widget_add_controller(area, @ptrCast(@alignCast(zoom)));
        return self;
    }

    fn onFinalized(data: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const self: *Viewer = @ptrCast(@alignCast(data));
        self.listener = .{};
        self.setDocument(null, null);
        self.matches.deinit(self.gpa);
        self.hints.deinit(self.gpa);
        self.stroke.deinit(self.gpa);
        if (self.preview) |p| c.gtk_widget_unparent(@ptrCast(@alignCast(p)));
        self.gpa.destroy(self);
    }

    // ----- document -----

    pub fn setDocument(self: *Viewer, doc: ?*const Document, st: ?ViewState) void {
        self.clearSearch();
        if (self.render_id != 0) {
            _ = c.g_source_remove(self.render_id);
            self.render_id = 0;
        }
        for (0..self.cache.len) |k| self.dropPage(k);
        self.gpa.free(self.cache);
        self.cache = &.{};
        if (self.lay) |*l| l.deinit(self.gpa);
        self.lay = null;
        for (self.texts) |*t| if (t.*) |*pt| pt.deinit(self.gpa);
        self.gpa.free(self.texts);
        self.texts = &.{};
        _ = self.hidePreview();
        self.dropHover();
        for (self.links) |l| if (l) |ls| document.freeLinks(self.gpa, ls);
        self.gpa.free(self.links);
        self.links = &.{};
        self.hints.clearRetainingCapacity();
        self.mode = .normal;
        self.sel = null;
        self.selected = null;
        self.ink_id = null;
        self.drag_mode = .none;
        self.doc = doc;
        self.x = 0;
        self.y = 0;
        self.tx = 0;
        self.ty = 0;
        self.vx = 0;
        self.vy = 0;
        self.last_page = std.math.maxInt(usize);
        if (doc) |d| load: {
            self.lay = layout.Layout.init(self.gpa, d.sizes) catch break :load;
            self.cache = self.gpa.alloc(Cached, d.sizes.len) catch {
                self.lay.?.deinit(self.gpa);
                self.lay = null;
                break :load;
            };
            @memset(self.cache, .{});
            self.texts = self.gpa.alloc(?text.PageText, d.sizes.len) catch &.{};
            @memset(self.texts, null);
            self.links = self.gpa.alloc(?[]document.Link, d.sizes.len) catch &.{};
            @memset(self.links, null);
            const s = st orelse ViewState{};
            if (self.view_w > 0) self.applyState(s) else self.pending = s;
        }
        c.gtk_widget_queue_draw(self.area);
        self.scheduleRender();
        self.notify();
    }

    pub fn pageCount(self: *const Viewer) usize {
        return if (self.lay) |l| l.count() else 0;
    }

    pub fn currentPage(self: *const Viewer) usize {
        const lay = self.lay orelse return 0;
        const max_y = self.maxY();
        if (max_y > 0 and self.ty >= max_y - 1) return lay.count() - 1;
        return lay.pageAt(self.ty + page_pad + 1, self.scale);
    }

    pub fn zoomPercent(self: *const Viewer) f64 {
        return self.scale / unit_scale * 100;
    }

    /// Reading position, for the session file and reloads.
    pub fn state(self: *const Viewer) ViewState {
        if (self.pending) |p| return p;
        const lay = self.lay orelse return .{};
        const p = self.currentPage();
        const h = lay.height(p, self.scale);
        const frac = std.math.clamp((self.ty + page_pad - lay.top(p, self.scale)) / h, 0, 1);
        return .{ .page = @intCast(p), .frac = frac, .scale = self.scale, .fit = self.fit };
    }

    fn applyState(self: *Viewer, st: ViewState) void {
        const lay = self.lay orelse return;
        const p: usize = @min(st.page, lay.count() - 1);
        self.fit = st.fit;
        self.scale = std.math.clamp(switch (st.fit) {
            .none => st.scale,
            .width => lay.fitWidthScale(self.view_w),
            .page => lay.fitPageScale(p, self.view_w, self.view_h),
        }, min_scale, max_scale);
        self.ty = lay.top(p, self.scale) + st.frac * lay.height(p, self.scale) - page_pad;
        self.tx = self.maxX() / 2;
        self.clampTargets();
        self.x = self.tx;
        self.y = self.ty;
        self.vx = 0;
        self.vy = 0;
        self.afterMove();
    }

    // ----- geometry -----

    fn maxX(self: *const Viewer) f64 {
        const lay = self.lay orelse return 0;
        return @max(0, lay.contentWidth(self.scale) - self.view_w);
    }

    fn maxY(self: *const Viewer) f64 {
        const lay = self.lay orelse return 0;
        return @max(0, lay.contentHeight(self.scale) - self.view_h);
    }

    /// Content x of the left edge of page i; pages are centered.
    fn pageLeft(self: *const Viewer, i: usize) f64 {
        const lay = self.lay.?;
        const span = @max(self.view_w, lay.contentWidth(self.scale));
        return (span - lay.width(i, self.scale)) / 2;
    }

    fn clampTargets(self: *Viewer) void {
        self.tx = std.math.clamp(self.tx, 0, self.maxX());
        self.ty = std.math.clamp(self.ty, 0, self.maxY());
    }

    fn visibleRange(self: *const Viewer) [2]usize {
        const lay = self.lay.?;
        const first = lay.pageAt(self.y, self.scale);
        var last = first;
        while (last + 1 < lay.count() and lay.top(last + 1, self.scale) < self.y + self.view_h) last += 1;
        return .{ first, last };
    }

    // ----- movement -----

    fn moveTo(self: *Viewer, x: f64, y: f64, animate: bool) void {
        if (self.lay == null) return;
        self.tx = x;
        self.ty = y;
        self.clampTargets();
        if (!animate or !config.current.smooth_scroll) {
            self.x = self.tx;
            self.y = self.ty;
        }
        self.showBar();
        self.afterMove();
    }

    fn afterMove(self: *Viewer) void {
        self.ensureTick();
        c.gtk_widget_queue_draw(self.area);
        self.scheduleRender();
        _ = self.hidePreview();
        self.dropHover();
        if (self.listener.moved) |f| f(self.listener.ctx);
        const p = self.currentPage();
        if (p != self.last_page or self.scale != self.last_scale) {
            self.last_page = p;
            self.last_scale = self.scale;
            self.notify();
        }
    }

    fn notify(self: *Viewer) void {
        if (self.listener.changed) |f| f(self.listener.ctx);
    }

    fn showBar(self: *Viewer) void {
        self.bar_alpha = 1;
        self.bar_hide_at = c.g_get_monotonic_time() + 900 * std.time.us_per_ms;
    }

    fn ensureTick(self: *Viewer) void {
        if (self.tick_id == 0) self.tick_id = c.gtk_widget_add_tick_callback(self.area, @ptrCast(&onTick), self, null);
    }

    pub fn scrollLines(self: *Viewer, dx: f64, dy: f64) void {
        self.moveTo(self.tx + dx * lineStep(), self.ty + dy * lineStep(), true);
    }

    /// Scroll by a fraction of the viewport height, keeping a little overlap.
    pub fn scrollScreens(self: *Viewer, f: f64) void {
        self.moveTo(self.tx, self.ty + f * @max(self.view_h - 48, self.view_h * 0.5), true);
    }

    pub fn gotoPage(self: *Viewer, page: usize) void {
        const lay = self.lay orelse return;
        const p = @min(page, lay.count() - 1);
        self.moveTo(self.tx, lay.top(p, self.scale) - page_pad, true);
    }

    /// Jump to a place on a page: frac as in layout.ViewState.
    pub fn gotoFrac(self: *Viewer, page: usize, frac: f64) void {
        const lay = self.lay orelse return;
        const p = @min(page, lay.count() - 1);
        self.moveTo(self.tx, lay.top(p, self.scale) + frac * lay.height(p, self.scale) - page_pad, true);
    }

    /// Jump to y points below the top of a page (outline targets).
    pub fn gotoPoint(self: *Viewer, page: usize, y: f64) void {
        const lay = self.lay orelse return;
        const p = @min(page, lay.count() - 1);
        self.moveTo(self.tx, lay.top(p, self.scale) + y * self.scale - 2 * page_pad, true);
    }

    pub fn gotoEnd(self: *Viewer) void {
        self.moveTo(self.tx, self.maxY(), true);
    }

    pub fn nextPage(self: *Viewer, n: usize) void {
        self.gotoPage(self.currentPage() +| n);
    }

    pub fn prevPage(self: *Viewer, n: usize) void {
        self.gotoPage(self.currentPage() -| n);
    }

    // ----- zoom -----

    /// Set the scale while keeping the content point under (ax, ay) fixed.
    fn zoomAt(self: *Viewer, new_scale: f64, ax: f64, ay: f64) void {
        const lay = self.lay orelse return;
        const ns = std.math.clamp(new_scale, min_scale, max_scale);
        // Anchor on the settled position so repeated presses compose.
        self.x = self.tx;
        self.y = self.ty;
        const p = lay.pageAt(self.y + ay, self.scale);
        const fy = (self.y + ay - lay.top(p, self.scale)) / lay.height(p, self.scale);
        const fx = (self.x + ax - self.pageLeft(p)) / lay.width(p, self.scale);
        self.scale = ns;
        self.tx = self.pageLeft(p) + fx * lay.width(p, ns) - ax;
        self.ty = lay.top(p, ns) + fy * lay.height(p, ns) - ay;
        self.clampTargets();
        self.x = self.tx;
        self.y = self.ty;
        self.vx = 0;
        self.vy = 0;
        self.showBar();
        self.afterMove();
    }

    pub fn zoomBy(self: *Viewer, steps: f64) void {
        self.fit = .none;
        self.zoomAt(self.scale * std.math.pow(f64, zoomStep(), steps), self.view_w / 2, self.view_h / 2);
    }

    pub fn setZoomPercent(self: *Viewer, pct: f64) void {
        self.fit = .none;
        self.zoomAt(pct / 100 * unit_scale, self.view_w / 2, self.view_h / 2);
    }

    pub fn setFit(self: *Viewer, fit: layout.Fit) void {
        if (self.lay == null) return;
        var st = self.state();
        st.fit = fit;
        if (fit == .page) st.frac = 0;
        self.applyState(st);
    }

    /// Night mode is a color transform on the GPU, so pages need no new
    /// render.
    pub fn setRecolor(self: *Viewer, on: bool) void {
        self.recolor = on;
        c.gtk_widget_queue_draw(self.area);
        if (self.preview_area) |p| c.gtk_widget_queue_draw(p);
    }

    pub fn setStyle(self: *Viewer, dark: bool, accent: [3]f64) void {
        self.dark = dark;
        self.accent = accent;
        c.gtk_widget_queue_draw(self.area);
    }

    /// Apply a new config: redraw and, when the page spacing changed, lay
    /// the pages out again.
    pub fn refresh(self: *Viewer, relayout: bool) void {
        if (relayout and self.lay != null and self.view_w > 0) self.applyState(self.state());
        c.gtk_widget_queue_draw(self.area);
    }

    fn setPaint(self: *const Viewer, cr: *c.cairo_t, p: config.Paint, shade: f64) void {
        if (p.accent) {
            const a = self.accent;
            c.cairo_set_source_rgba(cr, a[0] * shade, a[1] * shade, a[2] * shade, p.alpha);
        } else setRgb(cr, p.rgb, p.alpha);
    }


    // ----- annotations -----

    pub fn setStore(self: *Viewer, store: ?*annotations.Store) void {
        self.store = store;
        c.gtk_widget_queue_draw(self.area);
    }

    pub fn setBookmarks(self: *Viewer, list: ?*const bookmarks.List) void {
        self.marks = list;
        c.gtk_widget_queue_draw(self.area);
    }

    pub fn bookmarksChanged(self: *Viewer) void {
        c.gtk_widget_queue_draw(self.area);
    }

    /// Redraw after the store changed; forget annotations that are gone.
    pub fn annotsChanged(self: *Viewer) void {
        const store = self.store;
        if (self.selected) |id| if (store == null or store.?.get(id) == null) {
            self.selected = null;
        };
        if (self.ink_id) |id| if (store == null or store.?.get(id) == null) {
            self.ink_id = null;
        };
        c.gtk_widget_queue_draw(self.area);
    }

    fn notifyAnnots(self: *Viewer) void {
        if (self.listener.annots_changed) |f| f(self.listener.ctx);
    }

    fn modeChanged(self: *Viewer) void {
        if (self.listener.mode_changed) |f| f(self.listener.ctx);
    }

    fn pageText(self: *Viewer, i: usize) ?*text.PageText {
        if (i >= self.texts.len) return null;
        if (self.texts[i] == null) self.texts[i] = self.doc.?.pageText(self.gpa, i) catch return null;
        return &self.texts[i].?;
    }

    // ----- links -----

    fn pageLinks(self: *Viewer, i: usize) []const document.Link {
        if (i >= self.links.len) return &.{};
        if (self.links[i] == null) self.links[i] = self.doc.?.pageLinks(self.gpa, i) catch return &.{};
        return self.links[i].?;
    }

    fn linkOf(self: *const Viewer, ref: LinkRef) ?document.Link {
        if (ref.page >= self.links.len) return null;
        const ls = self.links[ref.page] orelse return null;
        return if (ref.index < ls.len) ls[ref.index] else null;
    }

    /// The link under widget point (wx, wy).
    fn linkAt(self: *Viewer, wx: f64, wy: f64) ?LinkRef {
        const pp = self.pageAtPoint(wx, wy) orelse return null;
        const ls = self.pageLinks(pp.page);
        var i = ls.len;
        while (i > 0) {
            i -= 1;
            if (ls[i].rect.contains(pp.x, pp.y, 0)) return .{ .page = pp.page, .index = @intCast(i) };
        }
        return null;
    }

    /// Go where a link leads: a place in the document, or an address
    /// opened by the desktop.
    fn followLink(self: *Viewer, ref: LinkRef) void {
        const l = self.linkOf(ref) orelse return;
        _ = self.hidePreview();
        switch (l.target) {
            .goto => |t| if (t.y) |y| self.gotoPoint(t.page, y) else self.gotoPage(t.page),
            .uri => |u| {
                const launcher = c.gtk_uri_launcher_new(u.ptr);
                defer c.g_object_unref(launcher);
                c.gtk_uri_launcher_launch(launcher, @ptrCast(@alignCast(c.gtk_widget_get_root(self.area))), null, null, null);
            },
        }
    }

    /// Track the link under the pointer. Internal links show a preview
    /// once the pointer rests on them.
    fn hoverAt(self: *Viewer, x: f64, y: f64) void {
        // Motion over the preview reaches the page view too; ignore it.
        if (self.preview_inside) return;
        const ref = if (self.mode == .normal and self.drag_mode == .none) self.linkAt(x, y) else null;
        if (std.meta.eql(ref, self.hover_link)) return;
        self.dropHover();
        const r = ref orelse {
            if (!self.preview_key) self.schedulePreviewHide();
            return;
        };
        self.hover_link = r;
        if (std.meta.eql(ref, self.preview_link)) {
            self.cancelPreviewHide();
            return;
        }
        if (!self.preview_key) _ = self.hidePreview();
        const l = self.linkOf(r) orelse return;
        if (l.target == .goto) self.hover_timer = c.g_timeout_add(preview_delay_ms, &onHoverTimeout, self);
    }

    fn dropHover(self: *Viewer) void {
        if (self.hover_timer != 0) _ = c.g_source_remove(self.hover_timer);
        self.hover_timer = 0;
        self.hover_link = null;
    }

    fn onHoverTimeout(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Viewer = @ptrCast(@alignCast(data));
        self.hover_timer = 0;
        if (self.hover_link) |r| self.showPreview(r, false);
        return 0;
    }

    fn onLeave(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self: *Viewer = @ptrCast(@alignCast(data));
        self.dropHover();
        if (!self.preview_key) self.schedulePreviewHide();
    }

    /// Close a hover preview shortly, unless the pointer comes back to the
    /// link or moves onto the preview first.
    fn schedulePreviewHide(self: *Viewer) void {
        if (self.preview_link == null or self.preview_hide_timer != 0) return;
        self.preview_hide_timer = c.g_timeout_add(preview_hide_ms, &onPreviewHideTimeout, self);
    }

    fn cancelPreviewHide(self: *Viewer) void {
        if (self.preview_hide_timer != 0) _ = c.g_source_remove(self.preview_hide_timer);
        self.preview_hide_timer = 0;
    }

    fn onPreviewHideTimeout(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Viewer = @ptrCast(@alignCast(data));
        self.preview_hide_timer = 0;
        const back = self.preview_link != null and std.meta.eql(self.hover_link, self.preview_link);
        if (!self.preview_inside and !self.preview_key and !back) _ = self.hidePreview();
        return 0;
    }

    fn onPreviewEnter(_: ?*anyopaque, _: f64, _: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Viewer = @ptrCast(@alignCast(data));
        self.preview_inside = true;
        self.dropHover();
        self.cancelPreviewHide();
    }

    fn onPreviewLeave(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self: *Viewer = @ptrCast(@alignCast(data));
        self.preview_inside = false;
        if (!self.preview_key) self.schedulePreviewHide();
    }

    /// Show the region an internal link leads to in a popup under the link.
    fn showPreview(self: *Viewer, ref: LinkRef, from_key: bool) void {
        const l = self.linkOf(ref) orelse return;
        const t = switch (l.target) {
            .goto => |t| t,
            .uri => return,
        };
        const d = self.doc orelse return;
        const size = d.sizes[t.page];
        const max_w = self.view_w - 2 * layout.margin;
        var k = self.scale;
        var pw = size.w * k;
        var w = @max(1, @min(pw, max_w));
        var h = @max(1, @min(self.view_h * 0.4, size.h * k));
        var top = if (t.y) |y| std.math.clamp(y - 8, 0, @max(0, size.h - h / k)) else 0;
        // Show the part of the page across from the middle of the view.
        var off = std.math.clamp(self.x + (self.view_w - w) / 2 - self.pageLeft(t.page), 0, pw - w);
        if (self.linkFigure(d, t)) |r| {
            // All of a figure, smaller than the document if it must be.
            k = @max(min_scale, @min(k, @min(max_w / (r.x2 - r.x1), self.view_h * 0.6 / (r.y2 - r.y1))));
            pw = size.w * k;
            w = @max(1, @min((r.x2 - r.x1) * k, max_w));
            h = @max(1, (r.y2 - r.y1) * k);
            top = r.y1;
            off = std.math.clamp(r.centerX() * k - w / 2, 0, pw - w);
        }
        self.cancelPreviewHide();
        self.freePreviewTexs();
        self.preview_h = h;
        self.preview_page = @intCast(t.page);
        self.preview_y = top * k;
        self.preview_k = k;
        self.preview_x = off - pw / 2;
        self.preview_link = ref;
        self.preview_key = from_key;
        const pop = self.preview orelse self.makePreview();
        const area = self.preview_area.?;
        c.gtk_widget_set_size_request(area, @intFromFloat(@round(w)), @intFromFloat(@round(h)));
        c.gtk_widget_queue_draw(area);
        self.setPreviewCaption(d);
        const p0 = self.toWidget(ref.page, l.rect.x1, l.rect.y1);
        const p1 = self.toWidget(ref.page, l.rect.x2, l.rect.y2);
        const lim: f64 = 100_000;
        const rect = c.GdkRectangle{
            .x = @intFromFloat(std.math.clamp(@floor(p0[0]), -lim, lim)),
            .y = @intFromFloat(std.math.clamp(@floor(p0[1]), -lim, lim)),
            .width = @intFromFloat(std.math.clamp(@ceil(p1[0] - p0[0]), 1, lim)),
            .height = @intFromFloat(std.math.clamp(@ceil(p1[1] - p0[1]), 1, lim)),
        };
        c.gtk_popover_set_pointing_to(pop, &rect);
        c.gtk_popover_popup(pop);
    }

    /// The figure a link leads to, in points on the target page.
    fn linkFigure(self: *Viewer, d: *const Document, t: @FieldType(document.Link.Target, "goto")) ?text.Rect {
        const y = t.y orelse return null;
        const pt = self.pageText(t.page) orelse return null;
        const images = d.pageImages(self.gpa, t.page) catch return null;
        defer self.gpa.free(images);
        const size = d.sizes[t.page];
        return figure.find(self.gpa, pt.*, images, size.w, size.h, t.x, y) catch null;
    }

    fn makePreview(self: *Viewer) *c.GtkPopover {
        self.preview_delegate = .{ .ctx = self, .snapshot = &onPreviewSnapshot };
        const area = canvas.new(&self.preview_delegate);
        c.gtk_widget_set_cursor_from_name(area, "pointer");
        const click = c.gtk_gesture_click_new();
        gtk.connect(click, "released", &onPreviewClick, self);
        c.gtk_widget_add_controller(area, @ptrCast(@alignCast(click)));
        const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL);
        gtk.connect(scroll, "scroll", &onPreviewScroll, self);
        c.gtk_widget_add_controller(area, scroll);
        const label = c.gtk_label_new("");
        gtk.addClass(label, "caption");
        gtk.addClass(label, "dim-label");
        c.gtk_label_set_xalign(@ptrCast(@alignCast(label)), 0);
        const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
        c.gtk_box_append(@ptrCast(@alignCast(box)), area);
        c.gtk_box_append(@ptrCast(@alignCast(box)), label);
        const pop: *c.GtkPopover = @ptrCast(@alignCast(c.gtk_popover_new()));
        c.gtk_popover_set_child(pop, box);
        c.gtk_popover_set_autohide(pop, 0);
        c.gtk_popover_set_position(pop, c.GTK_POS_BOTTOM);
        gtk.addClass(pop, "link-preview");
        const motion = c.gtk_event_controller_motion_new();
        gtk.connect(motion, "enter", &onPreviewEnter, self);
        gtk.connect(motion, "leave", &onPreviewLeave, self);
        c.gtk_widget_add_controller(@ptrCast(@alignCast(pop)), motion);
        c.gtk_widget_set_parent(@ptrCast(@alignCast(pop)), self.area);
        self.preview = pop;
        self.preview_area = area;
        self.preview_label = @ptrCast(@alignCast(label));
        return pop;
    }

    /// Height of a page in the preview.
    fn previewPageH(self: *Viewer, d: *const Document, i: usize) f64 {
        return d.sizes[i].h * self.preview_k;
    }

    /// Scroll the open preview by dy pixels, across pages; returns whether
    /// a preview is open.
    pub fn scrollPreview(self: *Viewer, dy: f64) bool {
        if (self.preview_link == null) return false;
        const d = self.doc orelse return false;
        const n = d.sizes.len;
        var p: usize = self.preview_page;
        var y = self.preview_y + dy;
        while (p + 1 < n and y >= self.previewPageH(d, p) + preview_gap) {
            y -= self.previewPageH(d, p) + preview_gap;
            p += 1;
        }
        // Stop with the end of the last page at the bottom of the popup.
        var end = -y;
        var j = p;
        while (j < n) : (j += 1) {
            end += self.previewPageH(d, j);
            if (end >= self.preview_h) break;
            if (j + 1 < n) end += preview_gap;
        }
        if (end < self.preview_h) y -= self.preview_h - end;
        while (y < 0 and p > 0) {
            p -= 1;
            y += self.previewPageH(d, p) + preview_gap;
        }
        self.preview_page = @intCast(p);
        self.preview_y = @max(y, 0);
        self.setPreviewCaption(d);
        c.gtk_widget_queue_draw(self.preview_area.?);
        return true;
    }

    /// Scroll the open preview by a fraction of its height.
    pub fn scrollPreviewScreens(self: *Viewer, f: f64) bool {
        return self.scrollPreview(f * @max(self.preview_h - 24, self.preview_h * 0.5));
    }

    fn onPreviewScroll(ctrl: ?*c.GtkEventControllerScroll, _: f64, dy: f64, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Viewer = @ptrCast(@alignCast(data));
        const wheel = c.gtk_event_controller_scroll_get_unit(ctrl) == c.GDK_SCROLL_UNIT_WHEEL;
        _ = self.scrollPreview(if (wheel) dy * lineStep() else dy);
        return 1;
    }

    /// Caption with the page in the middle of the preview.
    fn setPreviewCaption(self: *Viewer, d: *const Document) void {
        var p: usize = self.preview_page;
        var mid = self.preview_y + self.preview_h / 2;
        while (p + 1 < d.sizes.len and mid >= self.previewPageH(d, p) + preview_gap) {
            mid -= self.previewPageH(d, p) + preview_gap;
            p += 1;
        }
        var buf: [32]u8 = undefined;
        c.gtk_label_set_text(self.preview_label.?, gtk.printZ(&buf, "Page {d}", .{p + 1}).ptr);
    }

    /// The rendered page for the preview, rendering it when needed. Of the
    /// kept pages, the one farthest from those on view makes room.
    fn previewTex(self: *Viewer, d: *const Document, page: usize) ?*c.GdkTexture {
        for (self.preview_texs) |e| if (e) |pt| if (pt.page == page) return pt.tex;
        const top: usize = self.preview_page;
        var slot: usize = 0;
        var worst: usize = 0;
        for (self.preview_texs, 0..) |e, i| {
            const pt = e orelse {
                slot = i;
                break;
            };
            const far = if (pt.page < top) top - pt.page + self.preview_texs.len else pt.page - top;
            if (far >= worst) {
                worst = far;
                slot = i;
            }
        }
        const sf = d.pageSurface(page, renderPx(d.sizes[page], self.preview_k * self.dev)) orelse return null;
        const tex = render.textureOf(sf) orelse return null;
        if (self.preview_texs[slot]) |old| c.g_object_unref(old.tex);
        self.preview_texs[slot] = .{ .page = @intCast(page), .tex = tex };
        return tex;
    }

    fn freePreviewTexs(self: *Viewer) void {
        for (&self.preview_texs) |*e| {
            if (e.*) |pt| c.g_object_unref(pt.tex);
            e.* = null;
        }
    }

    fn onPreviewSnapshot(ctx: ?*anyopaque, sn: *c.GtkSnapshot) void {
        const self: *Viewer = @ptrCast(@alignCast(ctx));
        if (self.preview_link == null) return;
        const d = self.doc orelse return;
        const area = self.preview_area.?;
        const w: f64 = @floatFromInt(c.gtk_widget_get_width(area));
        const h: f64 = @floatFromInt(c.gtk_widget_get_height(area));
        canvas.pushClip(sn, 0, 0, w, h);
        if (self.recolor) canvas.pushNight(sn, document.night_paper, document.night_ink);
        // Keep one kept page free, so rendering one never drops another on view.
        var p: usize = self.preview_page;
        var top = -self.preview_y;
        var shown: usize = 0;
        while (p < d.sizes.len and top < h and shown + 1 < self.preview_texs.len) : (p += 1) {
            const pw = d.sizes[p].w * self.preview_k;
            if (self.previewTex(d, p)) |tex|
                canvas.texture(sn, tex, -pw / 2 - self.preview_x, top, pw / @as(f64, @floatFromInt(c.gdk_texture_get_width(tex))), self.dev);
            top += self.previewPageH(d, p) + preview_gap;
            shown += 1;
        }
        if (self.recolor) canvas.popNight(sn);
        c.gtk_snapshot_pop(sn);
    }

    /// Clicking the preview opens what it shows.
    fn onPreviewClick(_: ?*c.GtkGestureClick, _: c_int, _: f64, _: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Viewer = @ptrCast(@alignCast(data));
        if (self.preview_link == null) return;
        const page: usize = self.preview_page;
        const y = self.preview_y / self.preview_k;
        _ = self.hidePreview();
        const lay = self.lay orelse return;
        self.moveTo(self.tx, lay.top(page, self.scale) + y * self.scale, true);
    }

    /// Close the link preview; returns whether it was open.
    pub fn hidePreview(self: *Viewer) bool {
        const open = self.preview_link != null;
        self.preview_link = null;
        self.preview_key = false;
        self.preview_inside = false;
        self.cancelPreviewHide();
        if (self.preview) |p| c.gtk_popover_popdown(p);
        self.freePreviewTexs();
        return open;
    }
    /// Tooltip with the address of the external link under the pointer.
    fn linkTooltip(self: *Viewer, x: f64, y: f64, tip: ?*c.GtkTooltip) c.gboolean {
        const ref = self.linkAt(x, y) orelse return 0;
        const l = self.linkOf(ref) orelse return 0;
        if (l.target != .uri) return 0;
        c.gtk_tooltip_set_text(tip, l.target.uri.ptr);
        return 1;
    }

    /// Page coordinates of a widget point, relative to a given page.
    fn pointOnPage(self: *const Viewer, page: usize, wx: f64, wy: f64) [2]f64 {
        const lay = self.lay.?;
        return .{
            (self.x + wx - self.pageLeft(page)) / self.scale,
            (self.y + wy - lay.top(page, self.scale)) / self.scale,
        };
    }

    /// The page point under widget point (wx, wy), if it is on a page.
    pub fn pageAtPoint(self: *const Viewer, wx: f64, wy: f64) ?PagePoint {
        const lay = self.lay orelse return null;
        const p = lay.pageAt(self.y + wy, self.scale);
        const pt = self.pointOnPage(p, wx, wy);
        const size = lay.sizes[p];
        if (pt[0] < 0 or pt[1] < 0 or pt[0] > size.w or pt[1] > size.h) return null;
        return .{ .page = @intCast(p), .x = pt[0], .y = pt[1] };
    }

    /// Widget coordinates of a page point.
    pub fn toWidget(self: *const Viewer, page: usize, x: f64, y: f64) [2]f64 {
        const lay = self.lay orelse return .{ 0, 0 };
        return .{ self.pageLeft(page) + x * self.scale - self.x, lay.top(page, self.scale) + y * self.scale - self.y };
    }

    /// Widget rectangle (x, y, w, h) of an annotation, for popovers.
    pub fn annotWidgetRect(self: *const Viewer, id: u64) ?[4]f64 {
        const a = (self.store orelse return null).get(id) orelse return null;
        const b = a.bounds();
        const p0 = self.toWidget(a.page, b.x1, b.y1);
        const p1 = self.toWidget(a.page, b.x2, b.y2);
        return .{ p0[0], p0[1], @max(1, p1[0] - p0[0]), @max(1, p1[1] - p0[1]) };
    }

    /// The topmost annotation under a widget point that carries a note
    /// to show in a tooltip. Text boxes show their text on the page.
    fn noteAt(self: *const Viewer, wx: f64, wy: f64) ?*const annotations.Annot {
        const store = self.store orelse return null;
        const pp = self.pageAtPoint(wx, wy) orelse return null;
        var i = store.items.items.len;
        while (i > 0) {
            i -= 1;
            const a = &store.items.items[i];
            if (a.page != pp.page or a.kind == .freetext or a.contents.len == 0) continue;
            if (a.hit(pp.x, pp.y)) return a;
        }
        return null;
    }

    /// Show the note of the annotation under the pointer, or of the
    /// selected annotation when the tooltip comes from the keyboard.
    fn onQueryTooltip(_: ?*anyopaque, x: c_int, y: c_int, keyboard: c.gboolean, tip: ?*c.GtkTooltip, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Viewer = @ptrCast(@alignCast(data));
        if (self.drag_mode != .none or self.mode == .draw or self.mode == .hint or self.editing != null) return 0;
        // A popover over the page already shows what it needs.
        var child = c.gtk_widget_get_first_child(self.area);
        while (child) |ch| : (child = c.gtk_widget_get_next_sibling(ch)) {
            if (c.g_type_check_instance_is_a(@ptrCast(ch), c.gtk_popover_get_type()) != 0 and c.gtk_widget_get_visible(ch) != 0) return 0;
        }
        const a: *const annotations.Annot = if (keyboard != 0) blk: {
            const id = self.selected orelse return 0;
            const sel = self.store.?.get(id) orelse return 0;
            if (sel.kind == .freetext or sel.contents.len == 0) return 0;
            break :blk sel;
        } else self.noteAt(@floatFromInt(x), @floatFromInt(y)) orelse return self.linkTooltip(@floatFromInt(x), @floatFromInt(y), tip);
        const z = self.gpa.dupeSentinel(u8, a.contents, 0) catch return 0;
        defer self.gpa.free(z);
        c.gtk_tooltip_set_text(tip, z.ptr);
        if (self.annotWidgetRect(a.id)) |r| {
            const rect = c.GdkRectangle{
                .x = @intFromFloat(std.math.clamp(@floor(r[0]), -1e5, 1e5)),
                .y = @intFromFloat(std.math.clamp(@floor(r[1]), -1e5, 1e5)),
                .width = @intFromFloat(std.math.clamp(@ceil(r[2]), 1, 1e5)),
                .height = @intFromFloat(std.math.clamp(@ceil(r[3]), 1, 1e5)),
            };
            c.gtk_tooltip_set_tip_area(tip, &rect);
        }
        return 1;
    }

    fn annotAt(self: *const Viewer, pp: PagePoint) ?u64 {
        const store = self.store orelse return null;
        var i = store.items.items.len;
        while (i > 0) {
            i -= 1;
            const a = store.items.items[i];
            if (a.page == pp.page and a.hit(pp.x, pp.y)) return a.id;
        }
        return null;
    }

    pub fn selectedAnnot(self: *const Viewer) ?u64 {
        return self.selected;
    }

    pub fn selectAnnot(self: *Viewer, id: ?u64) void {
        self.selected = id;
        c.gtk_widget_queue_draw(self.area);
        self.modeChanged();
    }

    /// Hide a text box while the inline editor covers it.
    pub fn setEditing(self: *Viewer, id: ?u64) void {
        self.editing = id;
        c.gtk_widget_queue_draw(self.area);
    }

    /// The right edge of a text box under widget point (wx, wy).
    fn resizeHandle(self: *const Viewer, pp: PagePoint, wx: f64) ?u64 {
        const store = self.store orelse return null;
        var i = store.items.items.len;
        while (i > 0) {
            i -= 1;
            const a = store.items.items[i];
            if (a.page != pp.page or a.kind != .freetext or a.rects.len == 0) continue;
            const r = a.rects[0];
            if (pp.y < r.y1 or pp.y > r.y2) continue;
            const edge = self.toWidget(a.page, r.x2, r.y1)[0];
            if (@abs(wx - edge) <= 5) return a.id;
        }
        return null;
    }

    /// The handle of the selected drawing under widget point (wx, wy).
    fn handleAt(self: *const Viewer, wx: f64, wy: f64) ?usize {
        const id = self.selected orelse return null;
        const a = (self.store orelse return null).get(id) orelse return null;
        var hs: [4]annotations.Point = undefined;
        const n = a.handles(&hs);
        for (hs[0..n], 0..) |h, k| {
            const w = self.toWidget(a.page, h.x, h.y);
            if (@abs(w[0] - wx) <= 7 and @abs(w[1] - wy) <= 7) return k;
        }
        return null;
    }

    /// Pick a draw tool, entering draw mode.
    pub fn setTool(self: *Viewer, t: Tool) void {
        if (self.mode != .draw) self.setDrawMode(true);
        if (self.mode != .draw) return;
        self.tool = t;
        self.cursor_name = null;
        self.updateCursor(self.pointer_x, self.pointer_y);
        c.gtk_widget_queue_draw(self.area);
        self.modeChanged();
    }

    /// The width of new drawings with the current tool, in points.
    pub fn toolWidth(self: *const Viewer) f64 {
        if (self.tool == .marker) return if (self.marker_width > 0) self.marker_width else config.current.marker_width;
        return if (self.pen_width > 0) self.pen_width else config.current.pen_width;
    }

    /// Make the current tool draw thicker or thinner.
    pub fn stepToolWidth(self: *Viewer, up: bool) void {
        const w = annotations.stepWidth(self.toolWidth(), up);
        if (self.tool == .marker) self.marker_width = w else self.pen_width = w;
        self.modeChanged();
    }

    /// The color of new drawings with the current tool.
    pub fn drawColor(self: *const Viewer) u32 {
        return annotations.penColor(if (self.tool == .marker) .marker else .pen, self.color_idx);
    }

    /// The radius of the eraser, in points.
    fn eraserRadius(self: *const Viewer) f64 {
        return @max(2.5, 8 / self.scale);
    }

    fn pointerInfo(self: *const Viewer) PointerInfo {
        var info: PointerInfo = .{};
        const ctl: *c.GtkEventController = @ptrCast(@alignCast(self.drag_gesture orelse return info));
        info.shift = c.gtk_event_controller_get_current_event_state(ctl) & c.GDK_SHIFT_MASK != 0;
        const ev = c.gtk_event_controller_get_current_event(ctl) orelse return info;
        var v: f64 = 0;
        if (config.current.pressure and c.gdk_event_get_axis(ev, c.GDK_AXIS_PRESSURE, &v) != 0)
            info.pressure = std.math.clamp(0.25 + 1.5 * v, 0.25, 1.75);
        if (c.gdk_event_get_device_tool(ev)) |t| info.eraser = c.gdk_device_tool_get_tool_type(t) == c.GDK_DEVICE_TOOL_TYPE_ERASER;
        return info;
    }

    /// Remove the freehand strokes and shapes within the eraser of (x, y).
    fn eraseAt(self: *Viewer, page: u32, x: f64, y: f64) void {
        const store = self.store orelse return;
        const r = self.eraserRadius();
        var ids: std.ArrayList(u64) = .empty;
        defer ids.deinit(self.gpa);
        for (store.items.items) |a| {
            if (a.page == page and a.kind.drawing() and a.strokeNear(x, y, r) != null) ids.append(self.gpa, a.id) catch return;
        }
        for (ids.items) |id| {
            const a = store.get(id) orelse continue;
            if (a.kind == .ink and a.strokes.len > 1) {
                var kept: std.ArrayList([]const annotations.Point) = .empty;
                defer kept.deinit(self.gpa);
                for (a.strokes) |st| {
                    var one = a.*;
                    one.strokes = &.{st};
                    if (one.strokeNear(x, y, r) == null) kept.append(self.gpa, st) catch return;
                }
                if (kept.items.len > 0) {
                    var updated = a.*;
                    updated.strokes = kept.items;
                    store.update(id, updated) catch return;
                    self.erased += 1;
                    continue;
                }
            }
            store.remove(id) catch return;
            self.erased += 1;
        }
        if (ids.items.len > 0) {
            self.annotsChanged();
            self.notifyAnnots();
        }
    }

    /// Erase along the segment from the last eraser point to (x, y).
    fn eraseTo(self: *Viewer, page: u32, x: f64, y: f64) void {
        const l = self.erase_last;
        const d = @sqrt((x - l.x) * (x - l.x) + (y - l.y) * (y - l.y));
        const step = self.eraserRadius() / 2;
        const n: usize = @intFromFloat(@min(200, @ceil(d / step)));
        for (1..n + 1) |k| {
            const t = @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n));
            self.eraseAt(page, l.x + (x - l.x) * t, l.y + (y - l.y) * t);
        }
        self.erase_last = .{ .x = x, .y = y };
    }

    /// The point on page of widget point (wx, wy), kept on the page.
    fn clampedPoint(self: *const Viewer, page: u32, wx: f64, wy: f64) annotations.Point {
        const pt = self.pointOnPage(page, wx, wy);
        const size = self.lay.?.sizes[page];
        return .{ .x = std.math.clamp(pt[0], 0, size.w), .y = std.math.clamp(pt[1], 0, size.h) };
    }

    /// The annotation being drawn, for showing it before it is stored.
    fn liveAnnot(self: *const Viewer, page: usize, buf: *[1][]const annotations.Point) ?annotations.Annot {
        if (self.stroke_page != page or self.stroke.items.len == 0) return null;
        switch (self.drag_mode) {
            .ink, .shape => {},
            else => return null,
        }
        buf[0] = self.stroke.items;
        return .{
            .kind = if (self.drag_mode == .ink) .ink else self.tool.kind(),
            .page = self.stroke_page,
            .color = self.drawColor(),
            .pen = if (self.tool == .marker) .marker else .pen,
            .line_width = self.toolWidth(),
            .strokes = buf,
        };
    }

    pub fn revealAnnot(self: *Viewer, id: u64) void {
        const a = (self.store orelse return).get(id) orelse return;
        self.revealRect(a.page, a.bounds());
    }

    pub fn setColor(self: *Viewer, idx: usize) void {
        self.color_idx = idx % annotations.palette.len;
        c.gtk_widget_queue_draw(self.area);
        self.modeChanged();
    }

    /// A click that did not drag: follow the link under it, or clear.
    fn clickAt(self: *Viewer, wx: f64, wy: f64) void {
        if (self.mode == .normal) if (self.linkAt(wx, wy)) |r| return self.followLink(r);
        self.clickEmpty();
    }
    fn clickEmpty(self: *Viewer) void {
        _ = self.hidePreview();
        if (self.mode == .visual or self.mode == .hint) self.cancelMode();
        if (self.selected != null) self.selectAnnot(null);
    }

    fn setCursor(self: *Viewer, name: ?[*:0]const u8) void {
        if (self.cursor_name == name) return;
        self.cursor_name = name;
        if (name) |n| c.gtk_widget_set_cursor_from_name(self.area, n) else c.gtk_widget_set_cursor(self.area, null);
    }

    fn updateCursor(self: *Viewer, x: f64, y: f64) void {
        if (self.drag_mode != .none) return;
        if (self.mode == .draw) return self.setCursor(if (self.tool == .eraser) "none" else "crosshair");
        if (self.handleAt(x, y) != null) return self.setCursor("crosshair");
        const pp = self.pageAtPoint(x, y) orelse return self.setCursor(null);
        if (self.resizeHandle(pp, x) != null) return self.setCursor("ew-resize");
        if (self.annotAt(pp)) |id| {
            const movable = if (self.store.?.get(id)) |a| a.kind.movable() else false;
            return self.setCursor(if (movable) "move" else "pointer");
        }
        if (self.mode == .normal and self.linkAt(x, y) != null) return self.setCursor("pointer");
        if (self.pageText(pp.page)) |t| if (t.hit(pp.x, pp.y, 1.5) != null) return self.setCursor("text");
        self.setCursor(null);
    }

    /// Back to normal mode, dropping hints, selection and the draw session.
    pub fn cancelMode(self: *Viewer) void {
        self.hints.clearRetainingCapacity();
        self.hint_len = 0;
        self.sel = null;
        self.ink_id = null;
        self.mode = .normal;
        self.cursor_name = null;
        self.updateCursor(self.pointer_x, self.pointer_y);
        c.gtk_widget_queue_draw(self.area);
        self.modeChanged();
    }

    pub fn setDrawMode(self: *Viewer, on: bool) void {
        if (!on) {
            if (self.mode == .draw) self.cancelMode();
            return;
        }
        if (self.lay == null) return;
        self.cancelMode();
        self.mode = .draw;
        self.setCursor("crosshair");
        self.modeChanged();
    }

    /// Label the visible words so one can be picked by typing its label.
    pub fn startHints(self: *Viewer, purpose: HintPurpose) bool {
        const lay = self.lay orelse return false;
        self.cancelMode();
        const s = self.scale;
        const r = self.visibleRange();
        var starts: std.ArrayList(u32) = .empty;
        defer starts.deinit(self.gpa);
        var i = r[0];
        while (i <= r[1]) : (i += 1) {
            const left = self.pageLeft(i);
            const top = lay.top(i, s);
            const region = text.Rect{
                .x1 = (self.x - left) / s,
                .y1 = (self.y - top) / s,
                .x2 = (self.x + self.view_w - left) / s,
                .y2 = (self.y + self.view_h - top) / s,
            };
            if (purpose == .follow or purpose == .preview) {
                for (self.pageLinks(i), 0..) |l, k| {
                    if (purpose == .preview and l.target != .goto) continue;
                    if (!l.rect.intersects(region)) continue;
                    self.hints.append(self.gpa, .{ .page = @intCast(i), .char = @intCast(k) }) catch break;
                }
                continue;
            }
            const t = self.pageText(i) orelse continue;
            starts.clearRetainingCapacity();
            t.wordStarts(self.gpa, region, 40 / s, 17 / s, &starts) catch continue;
            for (starts.items) |ch| self.hints.append(self.gpa, .{ .page = @intCast(i), .char = ch }) catch break;
        }
        if (self.hints.items.len == 0) return false;
        self.hint_width = @min(text.hintWidth(self.hints.items.len), self.hint_typed.len);
        self.hint_len = 0;
        self.hint_purpose = purpose;
        self.mode = .hint;
        c.gtk_widget_queue_draw(self.area);
        self.modeChanged();
        return true;
    }

    /// Feed one typed character to the hint labels.
    pub fn hintKey(self: *Viewer, ch: u21) HintResult {
        if (ch > 127 or std.mem.indexOfScalar(u8, text.hint_alphabet, @intCast(ch)) == null) {
            self.cancelMode();
            return .rejected;
        }
        self.hint_typed[self.hint_len] = @intCast(ch);
        self.hint_len += 1;
        const typed = self.hint_typed[0..self.hint_len];
        var buf: [8]u8 = undefined;
        var any = false;
        for (self.hints.items, 0..) |h, k| {
            const label = text.hintLabel(k, self.hint_width, &buf);
            if (!std.mem.startsWith(u8, label, typed)) continue;
            any = true;
            if (self.hint_len == self.hint_width) return self.pickHint(h);
        }
        if (!any) {
            self.cancelMode();
            return .rejected;
        }
        c.gtk_widget_queue_draw(self.area);
        return .pending;
    }

    fn pickHint(self: *Viewer, h: Hint) HintResult {
        self.hints.clearRetainingCapacity();
        self.hint_len = 0;
        if (self.hint_purpose == .follow or self.hint_purpose == .preview) {
            self.mode = .normal;
            c.gtk_widget_queue_draw(self.area);
            self.modeChanged();
            const ref: LinkRef = .{ .page = h.page, .index = h.char };
            if (self.hint_purpose == .follow) self.followLink(ref) else self.showPreview(ref, true);
            return .chosen;
        }
        const t = self.pageText(h.page) orelse return .rejected;
        switch (self.hint_purpose) {
            .visual => {
                const w = t.wordAt(h.char);
                self.sel = .{ .page = h.page, .anchor = @intCast(w[0]), .cursor = @intCast(w[1]) };
                self.mode = .visual;
            },
            .freetext => {
                self.mode = .normal;
                const r = t.chars[h.char].rect;
                if (self.listener.text_requested) |f| f(self.listener.ctx, .{ .page = h.page, .x = r.x1, .y = r.y1 });
            },
            .note => {
                self.mode = .normal;
                const r = t.chars[h.char].rect;
                if (self.listener.note_requested) |f| f(self.listener.ctx, .{
                    .page = h.page,
                    .x = @max(0, r.x1 - annotations.note_size - 2),
                    .y = @max(0, r.centerY() - annotations.note_size / 2),
                });
            },
            .follow, .preview => unreachable,
        }
        c.gtk_widget_queue_draw(self.area);
        self.modeChanged();
        return .chosen;
    }

    pub fn visualMove(self: *Viewer, m: text.Motion) void {
        var cur = self.sel orelse return;
        const t = self.pageText(cur.page) orelse return;
        if (t.chars.len == 0) return;
        cur.cursor = @intCast(t.move(cur.cursor, m));
        self.sel = cur;
        self.revealRect(cur.page, t.chars[cur.cursor].rect);
        c.gtk_widget_queue_draw(self.area);
    }

    pub fn visualSwap(self: *Viewer) void {
        if (self.sel) |*sel| std.mem.swap(u32, &sel.anchor, &sel.cursor);
        c.gtk_widget_queue_draw(self.area);
    }

    /// Plain text of the selection; caller frees.
    pub fn selectionText(self: *Viewer) ?[]u8 {
        const sel = self.sel orelse return null;
        const t = self.pageText(sel.page) orelse return null;
        return t.snippet(self.gpa, sel.anchor, sel.cursor) catch null;
    }

    /// Widget point just below the end of the selection.
    pub fn selectionPoint(self: *Viewer) ?[2]f64 {
        const sel = self.sel orelse return null;
        const t = self.pageText(sel.page) orelse return null;
        if (sel.cursor >= t.chars.len) return null;
        const r = t.chars[@max(sel.anchor, sel.cursor)].rect;
        return self.toWidget(sel.page, r.x2, r.y2);
    }

    /// Turn the selection into an annotation; returns its id.
    pub fn annotateSelection(self: *Viewer, kind: annotations.Kind) ?u64 {
        const sel = self.sel orelse return null;
        const store = self.store orelse return null;
        const t = self.pageText(sel.page) orelse return null;
        var rects: std.ArrayList(text.Rect) = .empty;
        defer rects.deinit(self.gpa);
        t.quads(self.gpa, sel.anchor, sel.cursor, &rects) catch return null;
        if (rects.items.len == 0) return null;
        const snippet = t.snippet(self.gpa, sel.anchor, sel.cursor) catch return null;
        defer self.gpa.free(snippet);
        const id = store.add(.{
            .kind = kind,
            .page = sel.page,
            .color = annotations.colorFor(kind, self.color_idx),
            .rects = rects.items,
            .text = snippet,
        }) catch return null;
        self.sel = null;
        self.mode = .normal;
        self.selected = id;
        c.gtk_widget_queue_draw(self.area);
        self.notifyAnnots();
        self.modeChanged();
        return id;
    }

    /// Store the finished stroke, smoothed, extending this session's
    /// freehand drawing when it is on the same page with the same pen.
    fn finishStroke(self: *Viewer) void {
        defer self.stroke.clearRetainingCapacity();
        if (self.stroke.items.len == 0) return;
        const store = self.store orelse return;
        const passes: usize = @intFromFloat(@round(config.current.smoothing));
        const pts = annotations.smooth(self.gpa, self.stroke.items, passes) catch return;
        defer self.gpa.free(pts);
        const color = self.drawColor();
        const pen: annotations.Pen = if (self.tool == .marker) .marker else .pen;
        const width = self.toolWidth();
        var strokes: std.ArrayList([]const annotations.Point) = .empty;
        defer strokes.deinit(self.gpa);
        if (self.ink_id) |id| if (store.get(id)) |a| if (a.page == self.stroke_page and a.color == color and a.pen == pen and a.strokeWidth() == width) {
            strokes.appendSlice(self.gpa, a.strokes) catch return;
            strokes.append(self.gpa, pts) catch return;
            var updated = a.*;
            updated.strokes = strokes.items;
            store.update(id, updated) catch return;
            self.notifyAnnots();
            return;
        };
        strokes.append(self.gpa, pts) catch return;
        self.ink_id = store.add(.{ .kind = .ink, .page = self.stroke_page, .color = color, .pen = pen, .line_width = width, .strokes = strokes.items }) catch return;
        self.notifyAnnots();
    }

    /// Store the finished line, arrow, rectangle or ellipse.
    fn finishShape(self: *Viewer) void {
        defer self.stroke.clearRetainingCapacity();
        if (self.stroke.items.len < 2) return;
        const store = self.store orelse return;
        const p0 = self.stroke.items[0];
        const p1 = self.stroke.items[1];
        if (@abs(p1.x - p0.x) + @abs(p1.y - p0.y) < 1) return;
        const pts = [2]annotations.Point{ .{ .x = p0.x, .y = p0.y }, .{ .x = p1.x, .y = p1.y } };
        const strokes = [1][]const annotations.Point{&pts};
        _ = store.add(.{ .kind = self.tool.kind(), .page = self.stroke_page, .color = self.drawColor(), .line_width = self.toolWidth(), .strokes = &strokes }) catch return;
        self.notifyAnnots();
    }

    /// The end of a shape at p from start, with Shift keeping lines at
    /// multiples of 45 degrees and boxes square.
    fn constrain(self: *const Viewer, start: annotations.Point, p: annotations.Point) annotations.Point {
        const dx = p.x - start.x;
        const dy = p.y - start.y;
        switch (self.tool) {
            .line, .arrow => {
                const len = @sqrt(dx * dx + dy * dy);
                const step = std.math.pi / 4.0;
                const ang = @round(std.math.atan2(dy, dx) / step) * step;
                return .{ .x = start.x + len * @cos(ang), .y = start.y + len * @sin(ang) };
            },
            else => {
                const m = @max(@abs(dx), @abs(dy));
                return .{ .x = start.x + std.math.copysign(m, dx), .y = start.y + std.math.copysign(m, dy) };
            },
        }
    }

    fn drawAnnots(self: *Viewer, cr: *c.cairo_t, page: usize, left: f64, top: f64, layer: Layer) void {
        const store = self.store orelse return;
        const s = self.scale;
        for (store.items.items) |item| {
            if (item.page != page or self.editing == item.id) continue;
            var a = item;
            var buf: [1]text.Rect = undefined;
            const dragged = self.drag_id == a.id;
            if (dragged and self.drag_mode == .resize and a.rects.len > 0) {
                a.width = self.resize_w;
                freetext.fit(&a, &buf, a.rects[0].x1, a.rects[0].y1);
            }
            const reshaped = if (dragged and self.drag_mode == .reshape) a.reshape(self.gpa, self.handle, self.drag_pt.x, self.drag_pt.y) catch null else null;
            defer if (reshaped) |r| r.free(self.gpa);
            if (reshaped) |r| a = r;
            c.cairo_save(cr);
            defer c.cairo_restore(cr);
            if (dragged and self.drag_mode == .move) c.cairo_translate(cr, self.drag_dx * s, self.drag_dy * s);
            drawAnnot(cr, a, left, top, s, self.recolor, layer);
            if (self.selected != a.id or layer != .normal) continue;
            c.cairo_save(cr);
            switch (a.kind) {
                // Outline each line of text markup so the box does not cross
                // neighbouring lines.
                .highlight, .underline, .strikeout => for (a.rects) |r| {
                    roundedRect(cr, left + r.x1 * s - 2, top + r.y1 * s - 1.5, (r.x2 - r.x1) * s + 4, (r.y2 - r.y1) * s + 3, 3);
                },
                .line, .arrow => {},
                .note, .ink, .rect, .ellipse => {
                    const b = if (a.kind == .note) a.bounds() else a.extent();
                    const pad: f64 = 4;
                    const extra = if (a.kind == .note) @max(0, 12 - annotations.note_size * s) else 0;
                    roundedRect(cr, left + b.x1 * s - pad, top + b.y1 * s - pad, (b.x2 - b.x1) * s + 2 * pad + extra, (b.y2 - b.y1) * s + 2 * pad + extra, 4);
                    const dash = [_]f64{ 5, 3 };
                    c.cairo_set_dash(cr, &dash, dash.len, 0);
                },
                .freetext => if (a.rects.len > 0) {
                    const r = a.rects[0];
                    const x2 = left + r.x2 * s;
                    roundedRect(cr, left + r.x1 * s - 2, top + r.y1 * s - 2, (r.x2 - r.x1) * s + 4, (r.y2 - r.y1) * s + 4, 3);
                    // Handle for changing the wrap width.
                    const my = top + (r.y1 + r.y2) / 2 * s;
                    c.cairo_new_sub_path(cr);
                    roundedRect(cr, x2 - 1, my - 7, 5, 14, 2.5);
                },
            }
            c.cairo_set_line_width(cr, 1.5);
            c.cairo_set_source_rgba(cr, self.accent[0], self.accent[1], self.accent[2], 0.95);
            c.cairo_stroke(cr);
            c.cairo_restore(cr);
            // Handles that resize a drawing.
            var hs: [4]annotations.Point = undefined;
            const n = a.handles(&hs);
            for (hs[0..n]) |h| {
                c.cairo_new_sub_path(cr);
                c.cairo_arc(cr, left + h.x * s, top + h.y * s, 4.5, 0, 2 * std.math.pi);
            }
            if (n > 0) {
                c.cairo_set_source_rgba(cr, 1, 1, 1, 1);
                c.cairo_fill_preserve(cr);
                c.cairo_set_line_width(cr, 1.5);
                c.cairo_set_source_rgba(cr, self.accent[0], self.accent[1], self.accent[2], 1);
                c.cairo_stroke(cr);
            }
        }
    }

    fn drawSelection(self: *Viewer, cr: *c.cairo_t, page: usize, left: f64, top: f64) void {
        const sel = self.sel orelse return;
        if (sel.page != page or page >= self.texts.len) return;
        const t = self.texts[page] orelse return;
        if (sel.cursor >= t.chars.len) return;
        const s = self.scale;
        const a = self.accent;
        var rects: std.ArrayList(text.Rect) = .empty;
        defer rects.deinit(self.gpa);
        t.quads(self.gpa, sel.anchor, sel.cursor, &rects) catch return;
        for (rects.items) |r| c.cairo_rectangle(cr, left + r.x1 * s, top + r.y1 * s, (r.x2 - r.x1) * s, (r.y2 - r.y1) * s);
        self.setPaint(cr, config.current.selection, 1);
        c.cairo_fill(cr);
        if (self.mode != .visual) return;
        const r = t.chars[sel.cursor].rect;
        roundedRect(cr, left + r.x1 * s - 1, top + r.y1 * s - 1, (r.x2 - r.x1) * s + 2, (r.y2 - r.y1) * s + 2, 2);
        c.cairo_set_source_rgba(cr, a[0], a[1], a[2], 1);
        c.cairo_set_line_width(cr, 1.5);
        c.cairo_stroke(cr);
    }

    /// Where hint h points: a link's area for link hints, else a character.
    fn hintRect(self: *const Viewer, h: Hint) ?text.Rect {
        if (self.hint_purpose == .follow or self.hint_purpose == .preview)
            return if (self.linkOf(.{ .page = h.page, .index = h.char })) |l| l.rect else null;
        if (h.page >= self.texts.len) return null;
        const t = self.texts[h.page] orelse return null;
        return t.chars[h.char].rect;
    }
    fn drawHints(self: *Viewer, cr: *c.cairo_t, page: usize, left: f64, top: f64) void {
        if (self.mode != .hint) return;
        const s = self.scale;
        const typed = self.hint_typed[0..self.hint_len];
        c.cairo_save(cr);
        c.cairo_select_font_face(cr, "monospace", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_BOLD);
        c.cairo_set_font_size(cr, 11);
        for (self.hints.items, 0..) |h, k| {
            if (h.page != page) continue;
            var buf: [9]u8 = undefined;
            const label = text.hintLabel(k, self.hint_width, &buf);
            if (!std.mem.startsWith(u8, label, typed)) continue;
            buf[label.len] = 0;
            const r = self.hintRect(h) orelse continue;
            var ext: c.cairo_text_extents_t = undefined;
            c.cairo_text_extents(cr, &buf, &ext);
            const bx = left + r.x1 * s - 3;
            const by = top + r.y1 * s - 4;
            roundedRect(cr, bx, by, ext.x_advance + 8, 16, 4);
            self.setPaint(cr, config.current.hints, 0.8);
            c.cairo_fill(cr);
            c.cairo_move_to(cr, bx + 4, by + 12);
            var head: [9]u8 = undefined;
            @memcpy(head[0..typed.len], typed);
            head[typed.len] = 0;
            setRgb(cr, config.current.hint_text, 0.5);
            c.cairo_show_text(cr, &head);
            setRgb(cr, config.current.hint_text, 1);
            c.cairo_show_text(cr, buf[typed.len..].ptr);
        }
        c.cairo_restore(cr);
    }

    // ----- rendering -----

    fn wantPx(self: *const Viewer, i: usize) f64 {
        const s = self.lay.?.sizes[i];
        return renderPx(s, self.scale * self.dev);
    }

    fn needsRender(self: *const Viewer, i: usize) bool {
        const e = self.cache[i];
        const px = self.wantPx(i);
        const asked = @abs(e.job_px - px) < 1e-6;
        if (e.job != null) return !asked;
        if (e.failed and asked) return false;
        return e.texture == null or @abs(e.px - px) > 1e-6;
    }

    fn scheduleRender(self: *Viewer) void {
        if (self.render_id == 0 and self.lay != null and self.view_h > 0)
            self.render_id = c.g_idle_add_full(c.G_PRIORITY_DEFAULT_IDLE, @ptrCast(&onRenderIdle), self, null);
    }

    /// Ask the document's render thread for page i; lower priority runs first.
    fn requestPage(self: *Viewer, i: usize, priority: i32) void {
        const e = &self.cache[i];
        if (e.job) |j| render.cancel(j);
        e.job = null;
        const px = self.wantPx(i);
        e.job_px = px;
        e.failed = false;
        const d = self.doc.?;
        if (d.renderer) |r| {
            e.job = r.request(i, px, priority, self, &onRendered);
            if (e.job != null) return;
        }
        // No render thread: render here.
        const surf = d.pageSurface(i, px);
        const tex = if (surf) |sf| render.textureOf(sf) else null;
        defer if (tex) |t| c.g_object_unref(t);
        self.setPage(i, tex, px);
    }

    fn setPage(self: *Viewer, i: usize, tex: ?*c.GdkTexture, px: f64) void {
        const e = &self.cache[i];
        const t = tex orelse {
            e.failed = true;
            return;
        };
        if (e.texture) |old| c.g_object_unref(old);
        e.texture = @ptrCast(@alignCast(c.g_object_ref(t)));
        e.px = px;
        c.gtk_widget_queue_draw(self.area);
    }

    fn onRendered(ctx: ?*anyopaque, job: *render.Job, tex: ?*c.GdkTexture) void {
        const self: *Viewer = @ptrCast(@alignCast(ctx));
        if (job.page >= self.cache.len or self.cache[job.page].job != job) return;
        self.cache[job.page].job = null;
        self.setPage(job.page, tex, job.px);
        self.scheduleRender();
    }

    fn dropPage(self: *Viewer, i: usize) void {
        const e = &self.cache[i];
        if (e.job) |j| render.cancel(j);
        if (e.texture) |t| c.g_object_unref(t);
        e.* = .{};
    }

    /// Queue the visible pages, then their neighbours, and drop pages far
    /// from the viewport.
    fn onRenderIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Viewer = @ptrCast(@alignCast(data));
        self.render_id = 0;
        if (self.lay == null) return 0;
        const n = self.pageCount();
        const r = self.visibleRange();
        var i = r[0];
        while (i <= r[1]) : (i += 1) if (self.needsRender(i)) self.requestPage(i, 0);
        if (r[1] + 1 < n and self.needsRender(r[1] + 1)) self.requestPage(r[1] + 1, 1);
        if (r[0] > 0 and self.needsRender(r[0] - 1)) self.requestPage(r[0] - 1, 1);
        for (0..self.cache.len) |k| if (k + 2 < r[0] or k > r[1] + 2) self.dropPage(k);
        return 0;
    }

    fn onSnapshot(ctx: ?*anyopaque, sn: *c.GtkSnapshot) void {
        const self: *Viewer = @ptrCast(@alignCast(ctx));
        const dev = canvas.deviceScale(self.area);
        if (dev != self.dev) {
            self.dev = dev;
            self.scheduleRender();
        }
        self.snapshot(sn);
    }

    /// Pages are textures that GTK draws on the GPU; cairo draws only the
    /// overlays, in boxes around them.
    fn snapshot(self: *Viewer, sn: *c.GtkSnapshot) void {
        const bg = if (self.dark) config.current.background_dark else config.current.background_light;
        canvas.fill(sn, canvas.rgba(bg, 1), 0, 0, self.view_w, self.view_h);
        const lay = self.lay orelse return;
        const s = self.scale;
        const d = self.dev;
        const view = [4]f64{ 0, 0, self.view_w, self.view_h };
        const r = self.visibleRange();
        var i = r[0];
        while (i <= r[1]) : (i += 1) {
            const left = self.pageLeft(i) - self.x;
            const top = lay.top(i, s) - self.y;
            const x0 = snap(left, d);
            const y0 = snap(top, d);
            const w = snap(left + lay.width(i, s), d) - x0;
            const h = snap(top + lay.height(i, s), d) - y0;
            const page_box = [4]f64{ x0, y0, w, h };
            canvas.shadow(sn, x0, y0, w, h, self.dark);

            var live_buf: [1][]const annotations.Point = undefined;
            const live = self.liveAnnot(i, &live_buf);

            // Highlights multiply with the page so text stays crisp.
            const marks = if (self.recolor) null else self.overlayBounds(i, left, top, page_box, .multiply);
            canvas.pushClip(sn, x0, y0, w, h);
            if (marks != null) c.gtk_snapshot_push_blend(sn, c.GSK_BLEND_MODE_MULTIPLY);
            self.drawPaper(sn, i, page_box);
            if (marks) |m| {
                c.gtk_snapshot_pop(sn);
                if (canvas.intersect(m, view)) |v| if (canvas.cairo(sn, v[0], v[1], v[2], v[3])) |cr| {
                    self.drawAnnots(cr, i, left, top, .multiply);
                    if (live) |a| drawAnnot(cr, a, left, top, s, false, .multiply);
                    c.cairo_destroy(cr);
                };
                c.gtk_snapshot_pop(sn);
            }
            c.gtk_snapshot_pop(sn);
            self.drawBookmarks(sn, i, page_box);

            const b = self.overlayBounds(i, left, top, page_box, .normal) orelse continue;
            const v = canvas.intersect(b, view) orelse continue;
            const cr = canvas.cairo(sn, v[0], v[1], v[2], v[3]) orelse continue;
            defer c.cairo_destroy(cr);
            self.drawAnnots(cr, i, left, top, .normal);
            self.drawMatches(cr, i, left, top);
            self.drawSelection(cr, i, left, top);
            self.drawHints(cr, i, left, top);
            if (live) |a| drawAnnot(cr, a, left, top, s, self.recolor, .normal);
            self.drawEraser(cr, i);
        }
        self.drawScrollbar(sn, lay);
    }

    /// A ribbon on the right edge of the page at each bookmarked place.
    fn drawBookmarks(self: *const Viewer, sn: *c.GtkSnapshot, page: usize, box: [4]f64) void {
        const list = self.marks orelse return;
        const w = @min(22, box[2]);
        const h = @min(12, box[3]);
        const color = canvas.rgbaF(self.accent[0], self.accent[1], self.accent[2], 1);
        for (list.items.items) |b| {
            if (b.page != page) continue;
            const y = box[1] + @min(b.frac * box[3], box[3] - h);
            if (y + h < 0 or y > self.view_h) continue;
            canvas.ribbon(sn, color, box[0] + box[2] - w, y, w, h, false);
        }
    }

    /// The ring of the eraser under the pointer.
    fn drawEraser(self: *const Viewer, cr: *c.cairo_t, page: usize) void {
        if (self.mode != .draw or self.tool != .eraser) return;
        const pp = self.pageAtPoint(self.pointer_x, self.pointer_y) orelse return;
        if (pp.page != page) return;
        const r = self.eraserRadius() * self.scale;
        c.cairo_new_sub_path(cr);
        c.cairo_arc(cr, self.pointer_x, self.pointer_y, r, 0, 2 * std.math.pi);
        c.cairo_set_source_rgba(cr, 1, 1, 1, 0.35);
        c.cairo_fill_preserve(cr);
        c.cairo_set_line_width(cr, 1.5);
        c.cairo_set_source_rgba(cr, 0.1, 0.1, 0.1, 0.8);
        c.cairo_stroke(cr);
    }

    fn drawPaper(self: *const Viewer, sn: *c.GtkSnapshot, i: usize, box: [4]f64) void {
        const e = self.cache[i];
        if (e.texture) |tex| {
            if (self.recolor) canvas.pushNight(sn, document.night_paper, document.night_ink);
            canvas.texture(sn, tex, box[0], box[1], self.scale / e.px, self.dev);
            if (self.recolor) canvas.popNight(sn);
            return;
        }
        const paper: u32 = if (self.recolor) @as(u32, document.night_paper[0]) << 16 | @as(u32, document.night_paper[1]) << 8 | document.night_paper[2] else 0xffffff;
        canvas.fill(sn, canvas.rgba(paper, 1), box[0], box[1], box[2], box[3]);
    }

    /// The box, in widget pixels, around what a layer draws on a page, or
    /// null when it draws nothing there.
    fn overlayBounds(self: *const Viewer, page: usize, left: f64, top: f64, page_box: [4]f64, layer: Layer) ?[4]f64 {
        const s = self.scale;
        const pad: f64 = 16;
        const whole = [4]f64{ page_box[0] - pad, page_box[1] - pad, page_box[2] + 2 * pad, page_box[3] + 2 * pad };
        var b: canvas.Bounds = .{};
        if (self.store) |store| for (store.items.items) |a| {
            if (a.page != page or self.editing == a.id) continue;
            const day_mark = a.multiplies() and !self.recolor;
            switch (layer) {
                .multiply => if (!day_mark) continue,
                .normal => if (day_mark and a.contents.len == 0 and self.selected != a.id) continue,
            }
            if (self.drag_id == a.id and (self.drag_mode == .move or self.drag_mode == .resize or self.drag_mode == .reshape)) return whole;
            const r = a.extent();
            b.add(left + r.x1 * s, top + r.y1 * s, left + r.x2 * s, top + r.y2 * s);
            // Note icons keep a minimum size on screen.
            if (a.kind == .note) b.add(left + r.x1 * s, top + r.y1 * s, left + r.x1 * s + 14, top + r.y1 * s + 15);
            if (hasNoteFlag(a)) {
                const g = noteFlag(a, left, top, s);
                b.add(g.x - g.size, g.y - g.out - 1, g.x + g.out + 1, g.y + g.size);
            }
        };
        const live_here = self.stroke_page == page and (self.drag_mode == .ink or self.drag_mode == .shape);
        if (layer == .multiply and live_here and self.tool == .marker) return whole;
        if (layer == .normal) {
            if (live_here) return whole;
            if (self.mode == .draw and self.tool == .eraser) if (self.pageAtPoint(self.pointer_x, self.pointer_y)) |pp| if (pp.page == page) return whole;
            for (self.matches.items) |m| if (m.page == page) b.add(left + m.x1 * s, top + m.y1 * s, left + m.x2 * s, top + m.y2 * s);
            if (self.sel) |sel| if (sel.page == page) return whole;
            if (self.mode == .hint) for (self.hints.items) |h| if (h.page == page) return whole;
        }
        return b.get(pad);
    }

    fn drawMatches(self: *Viewer, cr: *c.cairo_t, page: usize, left: f64, top: f64) void {
        const s = self.scale;
        const a = self.accent;
        for (self.matches.items, 0..) |m, k| {
            if (m.page != page) continue;
            const x = left + m.x1 * s - 1;
            const y = top + m.y1 * s - 1;
            const w = (m.x2 - m.x1) * s + 2;
            const h = (m.y2 - m.y1) * s + 2;
            roundedRect(cr, x, y, w, h, 2.5);
            if (self.current == k) {
                self.setPaint(cr, config.current.search_current, 1);
                c.cairo_fill_preserve(cr);
                c.cairo_set_source_rgba(cr, a[0], a[1], a[2], 0.95);
                c.cairo_set_line_width(cr, 1.5);
                c.cairo_stroke(cr);
            } else {
                self.setPaint(cr, config.current.search, 1);
                c.cairo_fill(cr);
            }
        }
    }

    fn drawScrollbar(self: *Viewer, sn: *c.GtkSnapshot, lay: layout.Layout) void {
        const ch = lay.contentHeight(self.scale);
        if (self.bar_alpha <= 0 or ch <= self.view_h) return;
        const thumb = @max(36, self.view_h * self.view_h / ch);
        const avail = self.view_h - thumb - 8;
        const y = 4 + avail * std.math.clamp(self.y / (ch - self.view_h), 0, 1);
        const g: f64 = if (self.dark) 1 else 0;
        canvas.fillRounded(sn, canvas.rgbaF(g, g, g, 0.42 * self.bar_alpha), self.view_w - 10, y, 6, thumb, 3);
    }

    // ----- search -----

    /// Start an incremental search. Uppercase in the needle makes it case sensitive.
    pub fn search(self: *Viewer, needle: []const u8) void {
        self.clearSearch();
        if (needle.len == 0 or self.lay == null) return;
        self.needle = self.gpa.dupeSentinel(u8, needle, 0) catch return;
        self.case_sensitive = for (needle) |ch| {
            if (std.ascii.isUpper(ch)) break true;
        } else false;
        self.search_start = self.currentPage();
        self.search_scanned = 0;
        self.search_id = c.g_idle_add_full(c.G_PRIORITY_DEFAULT_IDLE, @ptrCast(&onSearchIdle), self, null);
        self.notify();
    }

    pub fn clearSearch(self: *Viewer) void {
        if (self.search_id != 0) _ = c.g_source_remove(self.search_id);
        self.search_id = 0;
        if (self.needle) |n| self.gpa.free(n);
        const had = self.needle != null;
        self.needle = null;
        self.matches.clearRetainingCapacity();
        self.current = null;
        if (had) {
            c.gtk_widget_queue_draw(self.area);
            self.notify();
        }
    }

    pub fn hasSearch(self: *const Viewer) bool {
        return self.needle != null;
    }

    pub fn searching(self: *const Viewer) bool {
        return self.search_id != 0;
    }

    pub fn matchCount(self: *const Viewer) usize {
        return self.matches.items.len;
    }

    /// Scan pages for about 8 ms per idle call, starting at the current page.
    fn onSearchIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Viewer = @ptrCast(@alignCast(data));
        const t0 = c.g_get_monotonic_time();
        const n = self.pageCount();
        var found: std.ArrayList(Match) = .empty;
        defer found.deinit(self.gpa);
        while (self.search_scanned < n) {
            const p = (self.search_start + self.search_scanned) % n;
            self.search_scanned += 1;
            found.clearRetainingCapacity();
            self.doc.?.find(self.gpa, @intCast(p), self.needle.?, self.case_sensitive, &found) catch {};
            if (found.items.len > 0) {
                var pos = self.matches.items.len;
                while (pos > 0 and self.matches.items[pos - 1].page > p) pos -= 1;
                self.matches.insertSlice(self.gpa, pos, found.items) catch {};
                if (self.current) |*cur| {
                    if (pos <= cur.*) cur.* += found.items.len;
                } else {
                    self.current = pos;
                    self.revealMatch();
                }
            }
            if (c.g_get_monotonic_time() - t0 > 8 * std.time.us_per_ms) break;
        }
        c.gtk_widget_queue_draw(self.area);
        if (self.search_scanned < n) {
            self.notify();
            return 1;
        }
        self.search_id = 0;
        self.notify();
        if (self.listener.search_done) |f| f(self.listener.ctx, self.matches.items.len);
        return 0;
    }

    pub fn currentMatch(self: *const Viewer) ?usize {
        return self.current;
    }

    pub fn nextMatch(self: *Viewer, forward: bool, n: usize) void {
        const len = self.matches.items.len;
        if (len == 0) return;
        if (self.current) |cur| {
            const step = n % len;
            self.current = if (forward) (cur + step) % len else (cur + len - step) % len;
        } else {
            const p = self.currentPage();
            var idx: usize = 0;
            while (idx < len and self.matches.items[idx].page < p) idx += 1;
            self.current = idx % len;
        }
        self.revealMatch();
        c.gtk_widget_queue_draw(self.area);
        self.notify();
    }

    /// Scroll so the current match is comfortably inside the viewport.
    fn revealMatch(self: *Viewer) void {
        const m = self.matches.items[self.current orelse return];
        self.revealRect(m.page, .{ .x1 = m.x1, .y1 = m.y1, .x2 = m.x2, .y2 = m.y2 });
    }

    /// Scroll so a page rectangle is comfortably inside the viewport.
    fn revealRect(self: *Viewer, page: usize, r: text.Rect) void {
        const lay = self.lay orelse return;
        const s = self.scale;
        const mx = self.pageLeft(page) + r.x1 * s;
        const my = lay.top(page, s) + r.y1 * s;
        const mw = (r.x2 - r.x1) * s;
        const mh = (r.y2 - r.y1) * s;
        var tx = self.tx;
        var ty = self.ty;
        if (my < ty + page_pad or my + mh > ty + self.view_h - page_pad) ty = my - self.view_h / 3;
        if (mx < tx or mx + mw > tx + self.view_w) tx = mx - self.view_w / 3;
        self.moveTo(tx, ty, true);
    }

    // ----- GTK callbacks -----

    fn onResize(ctx: ?*anyopaque, w: c_int, h: c_int) void {
        const self: *Viewer = @ptrCast(@alignCast(ctx));
        const fw: f64 = @floatFromInt(w);
        const fh: f64 = @floatFromInt(h);
        if (fw == self.view_w and fh == self.view_h and self.pending == null) return;
        self.view_w = fw;
        self.view_h = fh;
        if (self.lay == null) return;
        if (self.pending) |st| {
            self.pending = null;
            self.applyState(st);
        } else if (self.fit != .none) {
            self.applyState(self.state());
        } else {
            self.clampTargets();
            self.x = self.tx;
            self.y = self.ty;
            self.afterMove();
        }
    }

    fn onTick(_: ?*anyopaque, clock: ?*c.GdkFrameClock, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Viewer = @ptrCast(@alignCast(data));
        const now = c.gdk_frame_clock_get_frame_time(clock);
        const dt: f64 = if (self.last_frame == 0) 1.0 / 60.0 else @min(0.05, @as(f64, @floatFromInt(now - self.last_frame)) / 1e6);
        self.last_frame = now;
        var busy = false;

        if (self.vx != 0 or self.vy != 0) {
            self.tx += self.vx * dt;
            self.ty += self.vy * dt;
            self.clampTargets();
            self.x = self.tx;
            self.y = self.ty;
            const f = @exp(-dt * 3.5);
            self.vx *= f;
            self.vy *= f;
            if (std.math.hypot(self.vx, self.vy) < 20) {
                self.vx = 0;
                self.vy = 0;
            }
            self.showBar();
            busy = true;
        }
        const k = 1 - @exp(-dt * 18);
        if (@abs(self.tx - self.x) < 0.5) self.x = self.tx else {
            self.x += (self.tx - self.x) * k;
            busy = true;
        }
        if (@abs(self.ty - self.y) < 0.5) self.y = self.ty else {
            self.y += (self.ty - self.y) * k;
            busy = true;
        }
        if (c.g_get_monotonic_time() > self.bar_hide_at) self.bar_alpha = @max(0, self.bar_alpha - dt * 4);
        if (self.bar_alpha > 0) busy = true;

        c.gtk_widget_queue_draw(self.area);
        self.scheduleRender();
        const p = self.currentPage();
        if (p != self.last_page) {
            self.last_page = p;
            self.notify();
        }
        if (busy) return 1;
        self.tick_id = 0;
        self.last_frame = 0;
        return 0;
    }

    fn onScroll(ctrl: ?*c.GtkEventControllerScroll, dx_in: f64, dy_in: f64, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Viewer = @ptrCast(@alignCast(data));
        self.vx = 0;
        self.vy = 0;
        const wheel = c.gtk_event_controller_scroll_get_unit(ctrl) == c.GDK_SCROLL_UNIT_WHEEL;
        const mods = c.gtk_event_controller_get_current_event_state(@ptrCast(@alignCast(ctrl)));
        if (mods & c.GDK_CONTROL_MASK != 0) {
            const f = if (wheel) std.math.pow(f64, zoomStep(), -dy_in) else @exp(-dy_in * 0.01);
            self.fit = .none;
            self.zoomAt(self.scale * f, self.pointer_x, self.pointer_y);
            return 1;
        }
        var dx = dx_in;
        var dy = dy_in;
        if (mods & c.GDK_SHIFT_MASK != 0 and dx == 0) {
            dx = dy;
            dy = 0;
        }
        if (wheel) self.moveTo(self.tx + dx * lineStep(), self.ty + dy * lineStep(), true) else self.moveTo(self.tx + dx, self.ty + dy, false);
        return 1;
    }

    fn onDecelerate(_: ?*anyopaque, vx: f64, vy: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Viewer = @ptrCast(@alignCast(data));
        self.vx = vx;
        self.vy = vy;
        self.ensureTick();
    }

    fn onMotion(_: ?*anyopaque, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Viewer = @ptrCast(@alignCast(data));
        self.pointer_x = x;
        self.pointer_y = y;
        self.updateCursor(x, y);
        self.hoverAt(x, y);
        if (self.mode == .draw and self.tool == .eraser) c.gtk_widget_queue_draw(self.area);
    }

    /// A primary-button drag pans, selects text, or draws ink,
    /// depending on what is under the pointer and the mode.
    fn onDragBegin(_: ?*anyopaque, sx: f64, sy: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Viewer = @ptrCast(@alignCast(data));
        self.drag_x = self.tx;
        self.drag_y = self.ty;
        self.drag_sx = sx;
        self.drag_sy = sy;
        self.vx = 0;
        self.vy = 0;
        _ = c.gtk_widget_grab_focus(self.area);
        self.drag_mode = .pan;
        if (self.mode == .hint) self.cancelMode();
        const pp = self.pageAtPoint(sx, sy) orelse return;
        if (self.mode == .draw) {
            const info = self.pointerInfo();
            self.stroke_page = pp.page;
            self.stroke.clearRetainingCapacity();
            if (self.tool == .eraser or info.eraser) {
                self.drag_mode = .erase;
                self.erased = 0;
                self.erase_last = .{ .x = pp.x, .y = pp.y };
                if (self.store) |st| st.beginGroup();
                self.eraseAt(pp.page, pp.x, pp.y);
                return;
            }
            const start = annotations.Point{ .x = pp.x, .y = pp.y, .p = info.pressure };
            self.drag_mode = if (self.tool == .pen or self.tool == .marker) .ink else .shape;
            self.stroke.append(self.gpa, start) catch {};
            if (self.drag_mode == .shape) self.stroke.append(self.gpa, start) catch {};
            return;
        }
        if (self.handleAt(sx, sy)) |k| {
            const a = self.store.?.get(self.selected.?).?;
            var hs: [4]annotations.Point = undefined;
            _ = a.handles(&hs);
            self.drag_mode = .reshape;
            self.drag_id = a.id;
            self.drag_page = a.page;
            self.handle = k;
            self.drag_pt = hs[k];
            return;
        }
        if (self.resizeHandle(pp, sx)) |id| {
            const a = self.store.?.get(id).?;
            self.drag_mode = .resize;
            self.drag_id = id;
            self.resize_w = a.rects[0].x2 - a.rects[0].x1;
            self.drag_dx = self.resize_w;
            return;
        }
        if (self.annotAt(pp)) |id| {
            self.drag_mode = .annot;
            self.drag_id = id;
            self.drag_dx = 0;
            self.drag_dy = 0;
            return;
        }
        if (self.pageText(pp.page)) |t| if (t.hit(pp.x, pp.y, 1.5)) |ch| {
            self.drag_mode = .select;
            self.drag_page = pp.page;
            self.drag_char = @intCast(ch);
        };
    }

    fn onDragUpdate(_: ?*anyopaque, ox: f64, oy: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Viewer = @ptrCast(@alignCast(data));
        const moved = @abs(ox) + @abs(oy) > 3;
        switch (self.drag_mode) {
            .none => {},
            .annot => if (moved) {
                const movable = if (self.store) |st| if (st.get(self.drag_id)) |a| a.kind.movable() else false else false;
                self.drag_mode = if (movable) .move else .pan;
                if (movable) self.setCursor("move");
            },
            .move => {
                self.drag_dx = ox / self.scale;
                self.drag_dy = oy / self.scale;
                c.gtk_widget_queue_draw(self.area);
            },
            .resize => {
                self.resize_w = @max(freetext.min_width, self.drag_dx + ox / self.scale);
                c.gtk_widget_queue_draw(self.area);
            },
            .pan => {
                if (moved) self.setCursor("grabbing");
                self.moveTo(self.drag_x - ox, self.drag_y - oy, false);
            },
            .select => if (moved) {
                const pt = self.pointOnPage(self.drag_page, self.drag_sx + ox, self.drag_sy + oy);
                const t = self.pageText(self.drag_page) orelse return;
                const ch = t.hit(pt[0], pt[1], 0) orelse t.nearest(pt[0], pt[1]) orelse return;
                self.sel = .{ .page = self.drag_page, .anchor = self.drag_char, .cursor = @intCast(ch) };
                if (self.mode != .visual) {
                    self.mode = .visual;
                    self.modeChanged();
                }
                c.gtk_widget_queue_draw(self.area);
            },
            .ink => {
                var pt = self.clampedPoint(self.stroke_page, self.drag_sx + ox, self.drag_sy + oy);
                pt.p = self.pointerInfo().pressure;
                self.stroke.append(self.gpa, pt) catch {};
                c.gtk_widget_queue_draw(self.area);
            },
            .shape => if (self.stroke.items.len >= 2) {
                const pt = self.clampedPoint(self.stroke_page, self.drag_sx + ox, self.drag_sy + oy);
                const start = self.stroke.items[0];
                self.stroke.items[1] = if (self.pointerInfo().shift) self.constrain(start, pt) else pt;
                c.gtk_widget_queue_draw(self.area);
            },
            .erase => {
                const pt = self.clampedPoint(self.stroke_page, self.drag_sx + ox, self.drag_sy + oy);
                self.pointer_x = self.drag_sx + ox;
                self.pointer_y = self.drag_sy + oy;
                self.eraseTo(self.stroke_page, pt.x, pt.y);
                c.gtk_widget_queue_draw(self.area);
            },
            .reshape => {
                self.drag_pt = self.clampedPoint(self.drag_page, self.drag_sx + ox, self.drag_sy + oy);
                c.gtk_widget_queue_draw(self.area);
            },
        }
    }

    fn onDragEnd(_: ?*anyopaque, ox: f64, oy: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Viewer = @ptrCast(@alignCast(data));
        const moved = @abs(ox) + @abs(oy) > 3;
        const wx = self.drag_sx + ox;
        const wy = self.drag_sy + oy;
        const mode = self.drag_mode;
        self.drag_mode = .none;
        self.cursor_name = null;
        self.updateCursor(wx, wy);
        if (self.multi_click) {
            self.multi_click = false;
            if (self.sel != null) if (self.listener.selection_done) |f| f(self.listener.ctx, wx, wy);
            return;
        }
        switch (mode) {
            .none => {},
            .pan => if (!moved) self.clickAt(wx, wy),
            .select => if (moved and self.sel != null) {
                if (self.listener.selection_done) |f| f(self.listener.ctx, wx, wy);
            } else self.clickAt(wx, wy),
            .annot => {
                if (self.mode == .visual) self.cancelMode();
                self.selectAnnot(self.drag_id);
                if (self.listener.annot_clicked) |f| f(self.listener.ctx, self.drag_id, wx, wy);
            },
            .move, .resize => {
                const id = self.drag_id;
                self.commitDrag(mode == .resize);
                self.selectAnnot(id);
            },
            .ink => {
                self.finishStroke();
                c.gtk_widget_queue_draw(self.area);
            },
            .shape => {
                self.finishShape();
                c.gtk_widget_queue_draw(self.area);
            },
            .erase => if (self.store) |st| st.endGroup(),
            .reshape => {
                const id = self.drag_id;
                self.drag_id = 0;
                if (moved) if (self.store) |st| if (st.get(id)) |a| {
                    const re = a.reshape(self.gpa, self.handle, self.drag_pt.x, self.drag_pt.y) catch return;
                    defer re.free(self.gpa);
                    st.update(id, re) catch return;
                    self.notifyAnnots();
                };
                self.selectAnnot(id);
            },
        }
    }

    /// Store a finished move or resize of drag_id.
    fn commitDrag(self: *Viewer, resize: bool) void {
        defer self.drag_id = 0;
        const store = self.store orelse return;
        const a = store.get(self.drag_id) orelse return;
        if (resize) {
            var updated = a.*;
            var buf: [1]text.Rect = undefined;
            updated.width = self.resize_w;
            freetext.fit(&updated, &buf, a.rects[0].x1, a.rects[0].y1);
            store.update(a.id, updated) catch return;
        } else {
            const size = self.lay.?.sizes[a.page];
            const b = a.bounds();
            // Keep the annotation on its page.
            const dx = std.math.clamp(self.drag_dx, -b.x1, size.w - b.x2);
            const dy = std.math.clamp(self.drag_dy, -b.y1, size.h - b.y2);
            if (dx == 0 and dy == 0) return;
            const moved = a.offset(self.gpa, dx, dy) catch return;
            defer moved.free(self.gpa);
            store.update(a.id, moved) catch return;
        }
        self.notifyAnnots();
    }

    /// Double-click selects a word, triple-click a line, or edits or adds a
    /// text box; right-click adds a note.
    fn onClick(gesture: ?*c.GtkGestureClick, n: c_int, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Viewer = @ptrCast(@alignCast(data));
        const button = c.gtk_gesture_single_get_current_button(@ptrCast(@alignCast(gesture)));
        if (self.mode == .draw) return;
        const pp = self.pageAtPoint(x, y) orelse return;
        if (button == 3) {
            if (self.listener.note_requested) |f| f(self.listener.ctx, .{
                .page = pp.page,
                .x = @max(0, pp.x - annotations.note_size / 2),
                .y = @max(0, pp.y - annotations.note_size / 2),
            });
            return;
        }
        if (button != 1 or n < 2) return;
        if (n == 2) if (self.annotAt(pp)) |id| {
            const a = self.store.?.get(id).?;
            if (a.kind == .freetext) {
                self.multi_click = true;
                if (self.listener.text_edit) |f| f(self.listener.ctx, id);
                return;
            }
        };
        const t = self.pageText(pp.page) orelse return;
        const ch = t.hit(pp.x, pp.y, 1.5) orelse {
            if (n != 2 or self.annotAt(pp) != null) return;
            self.multi_click = true;
            if (self.mode == .visual) self.cancelMode();
            if (self.listener.text_requested) |f| f(self.listener.ctx, pp);
            return;
        };
        const r = if (n == 2) t.wordAt(ch) else t.lineAt(ch);
        self.sel = .{ .page = pp.page, .anchor = @intCast(r[0]), .cursor = @intCast(r[1]) };
        self.mode = .visual;
        self.multi_click = true;
        c.gtk_widget_queue_draw(self.area);
        self.modeChanged();
    }

    fn onPinchBegin(gesture: ?*c.GtkGesture, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self: *Viewer = @ptrCast(@alignCast(data));
        self.pinch_base = self.scale;
        if (c.gtk_gesture_get_bounding_box_center(gesture, &self.pinch_x, &self.pinch_y) == 0) {
            self.pinch_x = self.view_w / 2;
            self.pinch_y = self.view_h / 2;
        }
    }

    fn onPinchScale(_: ?*anyopaque, scale: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Viewer = @ptrCast(@alignCast(data));
        self.fit = .none;
        self.zoomAt(self.pinch_base * scale, self.pinch_x, self.pinch_y);
    }
};


pub fn setRgb(cr: *c.cairo_t, color: u32, alpha: f64) void {
    c.cairo_set_source_rgba(cr, rgb(@truncate(color >> 16)), rgb(@truncate(color >> 8)), rgb(@truncate(color)), alpha);
}

/// Draw the part of an annotation that belongs to layer. Day highlights
/// and markers go in the multiply layer, whose drawing the caller
/// multiplies with the page so text stays crisp; night pages are dark,
/// so night highlights are blended normally.
pub fn drawAnnot(cr: *c.cairo_t, a: annotations.Annot, left: f64, top: f64, s: f64, night: bool, layer: Layer) void {
    const day_mark = a.multiplies() and !night;
    if (layer == .multiply) {
        if (!day_mark) return;
        if (a.kind == .ink) return drawInk(cr, a, left, top, s, config.current.highlight_opacity);
        setRgb(cr, a.color, config.current.highlight_opacity);
        for (a.rects) |r| c.cairo_rectangle(cr, left + r.x1 * s, top + r.y1 * s, (r.x2 - r.x1) * s, (r.y2 - r.y1) * s);
        c.cairo_fill(cr);
        return;
    }
    switch (a.kind) {
        .highlight => if (night) {
            setRgb(cr, a.color, config.current.night_highlight_opacity);
            for (a.rects) |r| c.cairo_rectangle(cr, left + r.x1 * s, top + r.y1 * s, (r.x2 - r.x1) * s, (r.y2 - r.y1) * s);
            c.cairo_fill(cr);
        },
        .underline, .strikeout => {
            setRgb(cr, a.color, 1);
            c.cairo_set_line_width(cr, @max(1.0, 1.1 * s));
            for (a.rects) |r| {
                const y = if (a.kind == .underline) r.y2 - (r.y2 - r.y1) * 0.06 else (r.y1 + r.y2) / 2;
                c.cairo_move_to(cr, left + r.x1 * s, top + y * s);
                c.cairo_line_to(cr, left + r.x2 * s, top + y * s);
            }
            c.cairo_stroke(cr);
        },
        .note => if (a.rects.len > 0) {
            const r = a.rects[0];
            drawNoteIcon(cr, left + r.x1 * s, top + r.y1 * s, @max(12, annotations.note_size * s), a.color);
        },
        .ink => if (a.pen == .pen) drawInk(cr, a, left, top, s, 0.95) else if (night) drawInk(cr, a, left, top, s, config.current.night_highlight_opacity),
        .line, .arrow, .rect, .ellipse => drawShape(cr, a, left, top, s),
        .freetext => freetext.draw(cr, a, left, top, s, night),
    }
    if (hasNoteFlag(a)) drawNoteFlag(cr, a, left, top, s);
}

/// The flag on the top-right corner of an annotation that has a note: a
/// corner tab in the dark shade of the annotation's color, sticking out
/// of the corner so it shows against light highlights.
fn hasNoteFlag(a: annotations.Annot) bool {
    return a.contents.len > 0 and a.kind != .note and a.kind != .freetext;
}

const NoteFlag = struct { x: f64, y: f64, size: f64, out: f64 };

/// Where the note flag of an annotation goes on screen: at the top-right
/// corner of its last line (markup) or its extent (drawings), sized in
/// page points so that it zooms with the document.
fn noteFlag(a: annotations.Annot, left: f64, top: f64, s: f64) NoteFlag {
    const markup = !a.kind.drawing() and a.rects.len > 0;
    const r = if (markup) a.rects[a.rects.len - 1] else a.extent();
    // 0.8 of the line height for markup; drawings use a 10 pt flag.
    const pts = if (markup) 0.8 * (r.y2 - r.y1) else 10;
    const size = pts * s;
    return .{ .x = left + r.x2 * s, .y = top + r.y1 * s, .size = size, .out = size * 0.3 };
}

fn drawNoteFlag(cr: *c.cairo_t, a: annotations.Annot, left: f64, top: f64, s: f64) void {
    const g = noteFlag(a, left, top, s);
    const x = g.x;
    const y = g.y;
    const f = g.size;
    const out = g.out;
    var color = a.color;
    for (annotations.palette) |p| if (p.light == a.color or p.strong == a.color) {
        color = p.dark;
        break;
    };
    c.cairo_new_path(cr);
    c.cairo_move_to(cr, x - f + out, y - out);
    c.cairo_line_to(cr, x + out, y - out);
    c.cairo_line_to(cr, x + out, y + f - out);
    c.cairo_close_path(cr);
    // The tab with a light rim for dark pages, painted as one translucent
    // layer so the text under it stays readable.
    c.cairo_push_group(cr);
    setRgb(cr, color, 1);
    c.cairo_fill_preserve(cr);
    c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);
    c.cairo_set_line_width(cr, @min(1, f * 0.06));
    c.cairo_set_source_rgba(cr, 1, 1, 1, 0.7);
    c.cairo_stroke(cr);
    c.cairo_pop_group_to_source(cr);
    c.cairo_paint_with_alpha(cr, note_flag_alpha);
}

/// Opacity of the note flag.
const note_flag_alpha = 0.55;

/// Freehand strokes, painted at alpha as one layer so overlaps do not
/// darken.
fn drawInk(cr: *c.cairo_t, a: annotations.Annot, left: f64, top: f64, s: f64, alpha: f64) void {
    c.cairo_push_group(cr);
    setRgb(cr, a.color, 1);
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);
    const w = a.strokeWidth() * s;
    for (a.strokes) |st| drawStroke(cr, st, left, top, s, w);
    c.cairo_pop_group_to_source(cr);
    c.cairo_paint_with_alpha(cr, alpha);
}

/// One stroke of width w pixels at scale s; pen pressure varies the
/// width along the way.
fn drawStroke(cr: *c.cairo_t, pts: []const annotations.Point, left: f64, top: f64, s: f64, w: f64) void {
    if (pts.len == 0) return;
    var even = true;
    for (pts) |p| {
        if (p.p != 1) even = false;
    }
    if (even or pts.len == 1) {
        c.cairo_set_line_width(cr, @max(0.75, w * pts[0].p));
        c.cairo_move_to(cr, left + pts[0].x * s, top + pts[0].y * s);
        if (pts.len == 1) c.cairo_rel_line_to(cr, 0.01, 0);
        for (pts[1..]) |p| c.cairo_line_to(cr, left + p.x * s, top + p.y * s);
        c.cairo_stroke(cr);
        return;
    }
    for (pts[0 .. pts.len - 1], pts[1..]) |p0, p1| {
        c.cairo_set_line_width(cr, @max(0.75, w * (p0.p + p1.p) / 2));
        c.cairo_move_to(cr, left + p0.x * s, top + p0.y * s);
        c.cairo_line_to(cr, left + p1.x * s, top + p1.y * s);
        c.cairo_stroke(cr);
    }
}

/// A line, arrow, rectangle or ellipse.
fn drawShape(cr: *c.cairo_t, a: annotations.Annot, left: f64, top: f64, s: f64) void {
    if (a.strokes.len == 0 or a.strokes[0].len < 2) return;
    const p0 = a.strokes[0][0];
    const p1 = a.strokes[0][1];
    const x0 = left + p0.x * s;
    const y0 = top + p0.y * s;
    const x1 = left + p1.x * s;
    const y1 = top + p1.y * s;
    c.cairo_push_group(cr);
    setRgb(cr, a.color, 1);
    c.cairo_set_line_width(cr, @max(0.75, a.strokeWidth() * s));
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);
    switch (a.kind) {
        .line, .arrow => {
            c.cairo_move_to(cr, x0, y0);
            c.cairo_line_to(cr, x1, y1);
            if (a.kind == .arrow) {
                const h = annotations.arrowHead(p0, p1, a.strokeWidth());
                c.cairo_move_to(cr, left + h[0].x * s, top + h[0].y * s);
                c.cairo_line_to(cr, x1, y1);
                c.cairo_line_to(cr, left + h[1].x * s, top + h[1].y * s);
            }
        },
        .rect => c.cairo_rectangle(cr, @min(x0, x1), @min(y0, y1), @abs(x1 - x0), @abs(y1 - y0)),
        else => {
            const rx = @abs(x1 - x0) / 2;
            const ry = @abs(y1 - y0) / 2;
            if (rx > 0.01 and ry > 0.01) {
                c.cairo_save(cr);
                c.cairo_translate(cr, (x0 + x1) / 2, (y0 + y1) / 2);
                c.cairo_scale(cr, rx, ry);
                c.cairo_arc(cr, 0, 0, 1, 0, 2 * std.math.pi);
                c.cairo_restore(cr);
            }
        },
    }
    c.cairo_stroke(cr);
    c.cairo_pop_group_to_source(cr);
    c.cairo_paint_with_alpha(cr, 0.95);
}

fn drawNoteIcon(cr: *c.cairo_t, x: f64, y: f64, size: f64, color: u32) void {
    roundedRect(cr, x + 1, y + 2, size, size, size * 0.2);
    c.cairo_set_source_rgba(cr, 0, 0, 0, 0.18);
    c.cairo_fill(cr);
    roundedRect(cr, x, y, size, size, size * 0.2);
    setRgb(cr, color, 1);
    c.cairo_fill_preserve(cr);
    c.cairo_set_source_rgba(cr, 0, 0, 0, 0.3);
    c.cairo_set_line_width(cr, 1);
    c.cairo_stroke(cr);
    c.cairo_set_source_rgba(cr, 1, 1, 1, 0.92);
    c.cairo_set_line_width(cr, @max(1.0, size * 0.08));
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    const rows = [_]f64{ 0.32, 0.5, 0.68 };
    for (rows, 0..) |f, k| {
        c.cairo_move_to(cr, x + size * 0.24, y + size * f);
        c.cairo_line_to(cr, x + size * @as(f64, if (k == 2) 0.58 else 0.76), y + size * f);
    }
    c.cairo_stroke(cr);
}

pub fn snap(v: f64, dev: f64) f64 {
    return @round(v * dev) / dev;
}

fn rgb(v: u8) f64 {
    return @as(f64, @floatFromInt(v)) / 255;
}

pub fn roundedRect(cr: *c.cairo_t, x: f64, y: f64, w: f64, h: f64, r: f64) void {
    const pi: f64 = std.math.pi;
    c.cairo_new_sub_path(cr);
    c.cairo_arc(cr, x + w - r, y + r, r, -pi / 2, 0);
    c.cairo_arc(cr, x + w - r, y + h - r, r, 0, pi / 2);
    c.cairo_arc(cr, x + r, y + h - r, r, pi / 2, pi);
    c.cairo_arc(cr, x + r, y + r, r, pi, 3 * pi / 2);
    c.cairo_close_path(cr);
}

test "viewer api compiles" {
    std.testing.refAllDecls(Viewer);
}
