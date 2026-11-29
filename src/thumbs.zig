//! Page thumbnails: a scrolling grid of small page previews with their
//! annotations. The Pages sidebar and the overview of a pane use it.
const std = @import("std");
const c = @import("c");
const gtk = @import("gtk.zig");
const document = @import("document.zig");
const annotations = @import("annotations.zig");
const config = @import("config.zig");
const viewer = @import("viewer.zig");
const canvas = @import("canvas.zig");
const render = @import("render.zig");

const Document = document.Document;

/// Space around the grid, between columns and between rows, in pixels.
const pad: f64 = 14;
const col_gap: f64 = 16;
const row_gap: f64 = 10;
/// Height of the page number under a thumbnail.
const label_h: f64 = 24;
pub const min_size: f64 = 56;
pub const max_size: f64 = 640;

pub const Listener = struct {
    ctx: ?*anyopaque = null,
    /// A page was chosen with a click or Enter.
    activate: ?*const fn (?*anyopaque, usize) void = null,
};

const Cached = struct {
    texture: ?*c.GdkTexture = null,
    px: f64 = 0,
    recolor: bool = false,
    /// Rendered with old night colors; still drawn until replaced.
    stale: bool = false,
    /// Render in flight, and what was last asked for.
    job: ?*render.Job = null,
    job_px: f64 = 0,
    job_recolor: bool = false,
    failed: bool = false,
};

pub const Thumbs = struct {
    gpa: std.mem.Allocator,
    area: *c.GtkWidget,
    delegate: canvas.Delegate = .{},
    controllers: [4]*c.GtkEventController = undefined,
    listener: Listener = .{},
    doc: ?*const Document = null,
    store: ?*const annotations.Store = null,
    /// Wanted thumbnail width; thumbnails widen to fill the row.
    size: f64,
    recolor: bool = false,
    dark: bool = false,
    accent: [3]f64 = .{ 0.21, 0.52, 0.89 },
    dev: f64 = 1,
    view_w: f64 = 0,
    view_h: f64 = 0,
    y: f64 = 0,
    ty: f64 = 0,
    vy: f64 = 0,
    tick_id: c_uint = 0,
    last_frame: i64 = 0,
    bar_alpha: f64 = 0,
    bar_hide_at: i64 = 0,
    /// Page the viewer shows.
    current: usize = 0,
    /// Page of the keyboard cursor.
    cursor: usize = 0,
    /// Show the cursor even without the keyboard focus, after it was
    /// moved from the keyboard.
    show_cursor: bool = false,
    hover: ?usize = null,
    /// Largest height-to-width ratio of the pages.
    aspect: f64 = 1.414,
    cache: std.AutoHashMapUnmanaged(usize, Cached) = .empty,
    render_id: c_uint = 0,
    /// Scroll the current page into view once the widget has a size.
    reveal_pending: bool = true,

    pub fn create(gpa: std.mem.Allocator, size: f64) !*Thumbs {
        const self = try gpa.create(Thumbs);
        self.* = .{ .gpa = gpa, .area = undefined, .size = size };
        self.delegate = .{ .ctx = self, .snapshot = &onSnapshot, .resize = &onResize };
        const area = canvas.new(&self.delegate);
        _ = c.g_object_ref_sink(area);
        self.area = area;
        c.gtk_widget_set_focusable(area, 1);
        c.gtk_widget_set_hexpand(area, 1);
        c.gtk_widget_set_vexpand(area, 1);
        gtk.addClass(area, "thumbs");

        const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL | c.GTK_EVENT_CONTROLLER_SCROLL_KINETIC);
        gtk.connect(scroll, "scroll", &onScroll, self);
        gtk.connect(scroll, "decelerate", &onDecelerate, self);
        const motion = c.gtk_event_controller_motion_new();
        gtk.connect(motion, "motion", &onMotion, self);
        gtk.connect(motion, "leave", &onLeave, self);
        const click = c.gtk_gesture_click_new();
        gtk.connect(click, "pressed", &onPressed, self);
        const focus = c.gtk_event_controller_focus_new();
        gtk.connect(focus, "enter", &onFocus, self);
        gtk.connect(focus, "leave", &onFocusLeave, self);
        self.controllers = .{ scroll.?, motion.?, @ptrCast(click.?), focus.? };
        for (self.controllers) |ctl| c.gtk_widget_add_controller(area, ctl);
        return self;
    }

    /// Free the grid. Its widget stays in the tree until its parent goes.
    pub fn destroy(self: *Thumbs) void {
        if (self.tick_id != 0) c.gtk_widget_remove_tick_callback(self.area, self.tick_id);
        if (self.render_id != 0) _ = c.g_source_remove(self.render_id);
        canvas.setDelegate(self.area, null);
        _ = c.g_signal_handlers_disconnect_matched(self.area, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
        for (self.controllers) |ctl| _ = c.g_signal_handlers_disconnect_matched(ctl, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
        self.clearCache();
        self.cache.deinit(self.gpa);
        c.g_object_unref(self.area);
        self.gpa.destroy(self);
    }

    // ----- state -----

    pub fn setDocument(self: *Thumbs, doc: ?*const Document, store: ?*const annotations.Store) void {
        self.clearCache();
        self.doc = doc;
        self.store = store;
        self.current = 0;
        self.cursor = 0;
        self.hover = null;
        self.y = 0;
        self.ty = 0;
        self.vy = 0;
        self.aspect = 1.414;
        if (doc) |d| {
            var a: f64 = 0.3;
            for (d.sizes) |s| if (s.w > 0) {
                a = @max(a, s.h / s.w);
            };
            self.aspect = @min(a, 2.5);
        }
        self.reveal_pending = true;
        self.redraw();
    }

    /// Follow the page shown in the viewer. The cursor follows too unless
    /// the grid has the keyboard focus.
    pub fn setCurrent(self: *Thumbs, page: usize) void {
        if (self.doc == null) return;
        const p = @min(page, self.count() -| 1);
        if (p == self.current and !self.reveal_pending) return;
        self.current = p;
        if (!self.focused()) {
            self.cursor = p;
            self.reveal(p, true);
        }
        c.gtk_widget_queue_draw(self.area);
    }

    pub fn setRecolor(self: *Thumbs, on: bool) void {
        if (self.recolor == on) return;
        self.recolor = on;
        self.scheduleRender();
        c.gtk_widget_queue_draw(self.area);
    }

    pub fn setStyle(self: *Thumbs, dark: bool, accent: [3]f64) void {
        self.dark = dark;
        self.accent = accent;
        c.gtk_widget_queue_draw(self.area);
    }

    /// Render again, after the night colors changed.
    pub fn refresh(self: *Thumbs) void {
        var it = self.cache.valueIterator();
        while (it.next()) |e| {
            if (e.recolor) e.stale = true;
            if (e.job != null and e.job_recolor) {
                render.cancel(e.job.?);
                e.job = null;
            }
        }
        self.scheduleRender();
        c.gtk_widget_queue_draw(self.area);
    }

    /// Annotations are drawn over the cached pages, so a redraw shows edits.
    pub fn annotsChanged(self: *Thumbs) void {
        c.gtk_widget_queue_draw(self.area);
    }

    fn redraw(self: *Thumbs) void {
        self.clearCache();
        self.scheduleRender();
        c.gtk_widget_queue_draw(self.area);
    }

    fn clearCache(self: *Thumbs) void {
        var it = self.cache.valueIterator();
        while (it.next()) |e| release(e);
        self.cache.clearRetainingCapacity();
    }

    fn focused(self: *const Thumbs) bool {
        return c.gtk_widget_has_focus(self.area) != 0;
    }

    // ----- keyboard -----

    pub fn count(self: *const Thumbs) usize {
        return if (self.doc) |d| d.pages.len else 0;
    }

    pub fn columns(self: *const Thumbs) usize {
        const avail = @max(1, self.view_w - 2 * pad);
        const n = @floor((avail + col_gap) / (self.size + col_gap));
        return @max(1, @as(usize, @intFromFloat(@max(1, n))));
    }

    /// Rows that fit on the screen.
    pub fn screenRows(self: *const Thumbs) usize {
        return @max(1, @as(usize, @intFromFloat(@floor(self.view_h / self.rowH()))));
    }

    pub fn cursorTo(self: *Thumbs, page: usize) void {
        const n = self.count();
        if (n == 0) return;
        self.cursor = @min(page, n - 1);
        self.show_cursor = true;
        self.reveal(self.cursor, true);
        c.gtk_widget_queue_draw(self.area);
    }

    /// Move the cursor by a number of pages.
    pub fn moveCursor(self: *Thumbs, delta: i64) void {
        const n: i64 = @intCast(self.count());
        if (n == 0) return;
        const to = std.math.clamp(@as(i64, @intCast(self.cursor)) + delta, 0, n - 1);
        self.cursorTo(@intCast(to));
    }

    /// Move the cursor by a number of rows.
    pub fn moveRows(self: *Thumbs, n: i64) void {
        self.moveCursor(n * @as(i64, @intCast(self.columns())));
    }

    pub fn activateCursor(self: *Thumbs) void {
        if (self.count() == 0) return;
        if (self.listener.activate) |f| f(self.listener.ctx, self.cursor);
    }

    /// Make the thumbnails larger (factor > 1) or smaller.
    pub fn zoom(self: *Thumbs, factor: f64) void {
        self.setSize(self.size * factor);
    }

    pub fn setSize(self: *Thumbs, size: f64) void {
        const s = std.math.clamp(size, min_size, max_size);
        if (s == self.size) return;
        self.size = s;
        self.clampScroll();
        self.reveal(self.cursor, false);
        self.scheduleRender();
        c.gtk_widget_queue_draw(self.area);
    }

    // ----- geometry, in pixels with the grid's top at 0 -----

    fn cellW(self: *const Thumbs) f64 {
        const n: f64 = @floatFromInt(self.columns());
        return @max(16, (self.view_w - 2 * pad - (n - 1) * col_gap) / n);
    }

    fn cellH(self: *const Thumbs) f64 {
        return self.cellW() * self.aspect;
    }

    fn rowH(self: *const Thumbs) f64 {
        return self.cellH() + label_h + row_gap;
    }

    fn rows(self: *const Thumbs) usize {
        const n = self.columns();
        return (self.count() + n - 1) / n;
    }

    fn contentH(self: *const Thumbs) f64 {
        if (self.count() == 0) return 0;
        return 2 * pad + @as(f64, @floatFromInt(self.rows())) * self.rowH() - row_gap;
    }

    fn maxY(self: *const Thumbs) f64 {
        return @max(0, self.contentH() - self.view_h);
    }

    /// Top-left corner of the cell of page i.
    fn cellAt(self: *const Thumbs, i: usize) [2]f64 {
        const n = self.columns();
        const col: f64 = @floatFromInt(i % n);
        const row: f64 = @floatFromInt(i / n);
        return .{ pad + col * (self.cellW() + col_gap), pad + row * self.rowH() };
    }

    /// The page of i fitted into its cell, resting on the label: x, y, w, h
    /// and the scale in pixels per point.
    fn pageRect(self: *const Thumbs, i: usize) [5]f64 {
        const o = self.cellAt(i);
        const cw = self.cellW();
        const ch = self.cellH();
        const ps = self.doc.?.sizes[i];
        const s = @min(cw / @max(1, ps.w), ch / @max(1, ps.h));
        const w = ps.w * s;
        const h = ps.h * s;
        return .{ o[0] + (cw - w) / 2, o[1] + ch - h, w, h, s };
    }

    fn indexAt(self: *const Thumbs, wx: f64, wy: f64) ?usize {
        if (self.count() == 0) return null;
        const cy = wy + self.y - pad;
        const cx = wx - pad;
        if (cx < 0 or cy < 0) return null;
        const row: usize = @intFromFloat(@floor(cy / self.rowH()));
        const col: usize = @intFromFloat(@floor(cx / (self.cellW() + col_gap)));
        if (col >= self.columns()) return null;
        if (cx - @as(f64, @floatFromInt(col)) * (self.cellW() + col_gap) > self.cellW()) return null;
        if (cy - @as(f64, @floatFromInt(row)) * self.rowH() > self.cellH() + label_h) return null;
        const i = row * self.columns() + col;
        return if (i < self.count()) i else null;
    }

    /// First and last page with a cell on the screen.
    fn visibleRange(self: *const Thumbs) ?[2]usize {
        const n = self.count();
        if (n == 0 or self.view_h <= 0) return null;
        const rh = self.rowH();
        const first: usize = @intFromFloat(@max(0, @floor((self.y - pad) / rh)));
        const last: usize = @intFromFloat(@max(0, @floor((self.y + self.view_h - pad) / rh)));
        const cols = self.columns();
        const a = @min(first * cols, n - 1);
        const b = @min((last + 1) * cols, n) - 1;
        return .{ a, @max(a, b) };
    }

    // ----- scrolling -----

    fn clampScroll(self: *Thumbs) void {
        self.ty = std.math.clamp(self.ty, 0, self.maxY());
        self.y = std.math.clamp(self.y, 0, self.maxY());
    }

    fn moveTo(self: *Thumbs, y: f64, animate: bool) void {
        self.ty = std.math.clamp(y, 0, self.maxY());
        self.showBar();
        if (animate and config.current.smooth_scroll) return self.ensureTick();
        self.y = self.ty;
        self.scheduleRender();
        c.gtk_widget_queue_draw(self.area);
    }

    /// Scroll so that the cell of page i is on the screen.
    fn reveal(self: *Thumbs, i: usize, animate: bool) void {
        if (self.view_h <= 0 or i >= self.count()) return;
        const o = self.cellAt(i);
        const top = o[1] - pad;
        const bottom = o[1] + self.cellH() + label_h + pad;
        if (top < self.ty) {
            self.moveTo(top, animate);
        } else if (bottom > self.ty + self.view_h) {
            self.moveTo(bottom - self.view_h, animate);
        }
    }

    fn showBar(self: *Thumbs) void {
        self.bar_alpha = 1;
        self.bar_hide_at = c.g_get_monotonic_time() + 900_000;
        self.ensureTick();
    }

    fn ensureTick(self: *Thumbs) void {
        if (self.tick_id == 0) self.tick_id = c.gtk_widget_add_tick_callback(self.area, &onTick, self, null);
    }

    fn onTick(_: ?*c.GtkWidget, clock: ?*c.GdkFrameClock, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Thumbs = @ptrCast(@alignCast(data));
        const now = c.gdk_frame_clock_get_frame_time(clock);
        const dt: f64 = if (self.last_frame == 0) 1.0 / 60.0 else @min(0.05, @as(f64, @floatFromInt(now - self.last_frame)) / 1e6);
        self.last_frame = now;
        var busy = false;
        if (self.vy != 0) {
            self.ty = std.math.clamp(self.ty + self.vy * dt, 0, self.maxY());
            self.y = self.ty;
            self.vy *= @exp(-dt * 3.5);
            if (@abs(self.vy) < 20) self.vy = 0;
            self.showBar();
            busy = true;
        }
        const k = 1 - @exp(-dt * 18);
        if (@abs(self.ty - self.y) < 0.5) self.y = self.ty else {
            self.y += (self.ty - self.y) * k;
            busy = true;
        }
        if (c.g_get_monotonic_time() > self.bar_hide_at) self.bar_alpha = @max(0, self.bar_alpha - dt * 4);
        if (self.bar_alpha > 0) busy = true;
        c.gtk_widget_queue_draw(self.area);
        self.scheduleRender();
        if (busy) return 1;
        self.tick_id = 0;
        self.last_frame = 0;
        return 0;
    }

    fn onScroll(ctrl: ?*c.GtkEventControllerScroll, _: f64, dy: f64, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Thumbs = @ptrCast(@alignCast(data));
        self.vy = 0;
        const wheel = c.gtk_event_controller_scroll_get_unit(ctrl) == c.GDK_SCROLL_UNIT_WHEEL;
        const mods = c.gtk_event_controller_get_current_event_state(@ptrCast(@alignCast(ctrl)));
        if (mods & c.GDK_CONTROL_MASK != 0) {
            self.zoom(if (wheel) std.math.pow(f64, 1.15, -dy) else @exp(-dy * 0.01));
            return 1;
        }
        if (wheel) self.moveTo(self.ty + dy * self.rowH() * 0.5, true) else self.moveTo(self.ty + dy, false);
        return 1;
    }

    fn onDecelerate(_: ?*anyopaque, _: f64, vy: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Thumbs = @ptrCast(@alignCast(data));
        self.vy = vy;
        self.ensureTick();
    }

    // ----- pointer -----

    fn onMotion(_: ?*anyopaque, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Thumbs = @ptrCast(@alignCast(data));
        const h = self.indexAt(x, y);
        if (std.meta.eql(h, self.hover)) return;
        self.hover = h;
        c.gtk_widget_set_cursor_from_name(self.area, if (h != null) "pointer" else null);
        c.gtk_widget_queue_draw(self.area);
    }

    fn onLeave(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self: *Thumbs = @ptrCast(@alignCast(data));
        self.hover = null;
        c.gtk_widget_queue_draw(self.area);
    }

    fn onPressed(_: ?*anyopaque, _: c_int, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Thumbs = @ptrCast(@alignCast(data));
        _ = c.gtk_widget_grab_focus(self.area);
        const i = self.indexAt(x, y) orelse return;
        self.cursor = i;
        c.gtk_widget_queue_draw(self.area);
        self.activateCursor();
    }

    fn onFocus(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self: *Thumbs = @ptrCast(@alignCast(data));
        c.gtk_widget_queue_draw(self.area);
    }

    fn onFocusLeave(_: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self: *Thumbs = @ptrCast(@alignCast(data));
        self.show_cursor = false;
        self.cursor = self.current;
        c.gtk_widget_queue_draw(self.area);
    }

    fn onResize(ctx: ?*anyopaque, w: c_int, h: c_int) void {
        const self: *Thumbs = @ptrCast(@alignCast(ctx));
        const fw: f64 = @floatFromInt(w);
        const fh: f64 = @floatFromInt(h);
        if (fw == self.view_w and fh == self.view_h) return;
        // Keep the top row in place across a change of columns.
        const top = if (self.view_w > 0) self.indexAt(pad + 1, pad + 1) else null;
        self.view_w = fw;
        self.view_h = fh;
        if (top) |t| {
            const y = self.cellAt(t)[1] - pad;
            self.y = y;
            self.ty = y;
        }
        self.clampScroll();
        if (self.reveal_pending and self.doc != null and w > 0 and h > 0) {
            self.reveal_pending = false;
            self.reveal(self.cursor, false);
        }
        self.scheduleRender();
    }

    // ----- rendering -----

    fn wantPx(self: *const Thumbs, i: usize) f64 {
        return self.pageRect(i)[4] * self.dev;
    }

    fn needsRender(self: *const Thumbs, i: usize) bool {
        const e = self.cache.get(i) orelse return true;
        const want = self.wantPx(i);
        const asked = @abs(e.job_px - want) <= want * 0.12 and e.job_recolor == self.recolor;
        if (e.job != null) return !asked;
        if (e.failed and asked) return false;
        return e.texture == null or e.stale or e.recolor != self.recolor or @abs(e.px - want) > want * 0.12;
    }

    fn scheduleRender(self: *Thumbs) void {
        if (self.render_id != 0 or self.doc == null) return;
        self.render_id = c.g_idle_add_full(c.G_PRIORITY_DEFAULT_IDLE + 10, @ptrCast(&onRenderIdle), self, null);
    }

    /// Ask the render thread for page i. Thumbnails come after the pages
    /// of the viewer.
    fn request(self: *Thumbs, i: usize, priority: i32) void {
        const gop = self.cache.getOrPut(self.gpa, i) catch return;
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const e = gop.value_ptr;
        if (e.job) |j| render.cancel(j);
        e.job = null;
        const px = self.wantPx(i);
        e.job_px = px;
        e.job_recolor = self.recolor;
        e.failed = false;
        const d = self.doc.?;
        if (d.renderer) |r| {
            e.job = r.request(i, px, self.recolor, priority, self, &onRendered);
            if (e.job != null) return;
        }
        const night: ?document.Night = if (self.recolor) .{ .paper = document.night_paper, .ink = document.night_ink } else null;
        const surf = document.renderPage(d.pages[i], d.sizes[i], px, night);
        const tex = if (surf) |sf| render.textureOf(sf) else null;
        defer if (tex) |t| c.g_object_unref(t);
        self.setPage(i, tex, px, self.recolor);
    }

    fn setPage(self: *Thumbs, i: usize, tex: ?*c.GdkTexture, px: f64, recolor: bool) void {
        const e = self.cache.getPtr(i) orelse return;
        const t = tex orelse {
            e.failed = true;
            return;
        };
        if (e.texture) |old| c.g_object_unref(old);
        e.texture = @ptrCast(@alignCast(c.g_object_ref(t)));
        e.px = px;
        e.recolor = recolor;
        e.stale = false;
        c.gtk_widget_queue_draw(self.area);
    }

    fn onRendered(ctx: ?*anyopaque, job: *render.Job, tex: ?*c.GdkTexture) void {
        const self: *Thumbs = @ptrCast(@alignCast(ctx));
        const e = self.cache.getPtr(job.page) orelse return;
        if (e.job != job) return;
        e.job = null;
        self.setPage(job.page, tex, job.px, job.recolor);
    }

    fn release(e: *Cached) void {
        if (e.job) |j| render.cancel(j);
        if (e.texture) |t| c.g_object_unref(t);
        e.* = .{};
    }

    /// Queue the visible pages, then a row before and after, and drop
    /// pages far from the screen.
    fn onRenderIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Thumbs = @ptrCast(@alignCast(data));
        self.render_id = 0;
        if (self.doc == null) return 0;
        const r = self.visibleRange() orelse return 0;
        var i = r[0];
        while (i <= r[1]) : (i += 1) if (self.needsRender(i)) self.request(i, 2);
        const cols = self.columns();
        const n = self.count();
        const lo = r[0] -| cols;
        const hi = @min(n - 1, r[1] + cols);
        i = lo;
        while (i <= hi) : (i += 1) if (self.needsRender(i)) self.request(i, 3);
        const keep_lo = r[0] -| 3 * cols;
        const keep_hi = r[1] + 3 * cols;
        var stale: std.ArrayList(usize) = .empty;
        defer stale.deinit(self.gpa);
        var it = self.cache.iterator();
        while (it.next()) |e| if (e.key_ptr.* < keep_lo or e.key_ptr.* > keep_hi) stale.append(self.gpa, e.key_ptr.*) catch break;
        for (stale.items) |k| if (self.cache.fetchRemove(k)) |kv| {
            var e = kv.value;
            release(&e);
        };
        return 0;
    }

    // ----- drawing -----

    fn onSnapshot(ctx: ?*anyopaque, sn: *c.GtkSnapshot) void {
        const self: *Thumbs = @ptrCast(@alignCast(ctx));
        const dev = canvas.deviceScale(self.area);
        if (dev != self.dev) {
            self.dev = dev;
            self.scheduleRender();
        }
        self.snapshot(sn);
    }

    /// Whether page i has annotations drawn in layer.
    fn hasAnnots(self: *const Thumbs, i: usize, layer: viewer.Layer) bool {
        const st = self.store orelse return false;
        for (st.items.items) |an| {
            if (an.page != i) continue;
            const day_mark = an.kind == .highlight and !self.recolor;
            if (layer == .normal or day_mark) return true;
        }
        return false;
    }

    fn drawAnnots(self: *const Thumbs, sn: *c.GtkSnapshot, i: usize, box: [4]f64, s: f64, layer: viewer.Layer) void {
        const cr = canvas.cairo(sn, box[0], box[1], box[2], box[3]) orelse return;
        defer c.cairo_destroy(cr);
        for (self.store.?.items.items) |an| {
            if (an.page == i) viewer.drawAnnot(cr, an, box[0], box[1], s, self.recolor, layer);
        }
    }

    fn snapshot(self: *Thumbs, sn: *c.GtkSnapshot) void {
        const bg = if (self.dark) config.current.background_dark else config.current.background_light;
        canvas.fill(sn, canvas.rgba(bg, 1), 0, 0, self.view_w, self.view_h);
        if (self.doc == null) return;
        const r = self.visibleRange() orelse return;
        const a = self.accent;
        const accent = canvas.rgbaF(a[0], a[1], a[2], 1);
        const fg: f64 = if (self.dark) 1 else 0;
        const has_focus = self.focused() or self.show_cursor;
        const cw = self.cellW();
        const ch = self.cellH();
        var i = r[0];
        while (i <= r[1]) : (i += 1) {
            const o = self.cellAt(i);
            const cy = o[1] - self.y;
            if (i == self.cursor and has_focus) {
                canvas.fillRounded(sn, canvas.rgbaF(a[0], a[1], a[2], 0.2), o[0] - 7, cy - 7, cw + 14, ch + label_h + 7, 10);
            } else if (self.hover == i) {
                canvas.fillRounded(sn, canvas.rgbaF(fg, fg, fg, 0.06), o[0] - 7, cy - 7, cw + 14, ch + label_h + 7, 10);
            }
            const pr = self.pageRect(i);
            const d = self.dev;
            const x = viewer.snap(pr[0], d);
            const y = viewer.snap(pr[1] - self.y, d);
            const w = viewer.snap(pr[0] + pr[2], d) - x;
            const h = viewer.snap(pr[1] - self.y + pr[3], d) - y;
            const box = [4]f64{ x, y, w, h };
            canvas.shadow(sn, x, y, w, h, self.dark);
            canvas.pushClip(sn, x, y, w, h);
            const marks = !self.recolor and self.hasAnnots(i, .multiply);
            if (marks) c.gtk_snapshot_push_blend(sn, c.GSK_BLEND_MODE_MULTIPLY);
            const e = self.cache.get(i) orelse Cached{};
            if (e.texture) |tex| {
                canvas.texture(sn, tex, x, y, pr[4] / e.px, d);
            } else {
                const np = document.night_paper;
                const paper: u32 = if (self.recolor) @as(u32, np[0]) << 16 | @as(u32, np[1]) << 8 | np[2] else 0xffffff;
                canvas.fill(sn, canvas.rgba(paper, 1), x, y, w, h);
            }
            if (marks) {
                c.gtk_snapshot_pop(sn);
                self.drawAnnots(sn, i, box, pr[4], .multiply);
                c.gtk_snapshot_pop(sn);
            }
            if (self.hasAnnots(i, .normal)) self.drawAnnots(sn, i, box, pr[4], .normal);
            c.gtk_snapshot_pop(sn);
            if (i == self.current) canvas.border(sn, accent, x - 4.75, y - 4.75, w + 9.5, h + 9.5, 5.25, 2.5);

            var buf: [24]u8 = undefined;
            const label = c.gtk_widget_create_pango_layout(self.area, gtk.printZ(&buf, "{d}", .{i + 1}));
            defer c.g_object_unref(label);
            var lw: c_int = 0;
            var lh: c_int = 0;
            c.pango_layout_get_pixel_size(label, &lw, &lh);
            const lx = o[0] + (cw - @as(f64, @floatFromInt(lw))) / 2;
            const ly = cy + ch + (label_h - @as(f64, @floatFromInt(lh))) / 2 + 2;
            var color = canvas.rgbaF(fg, fg, fg, 0.65);
            if (i == self.current) {
                const pw = @as(f64, @floatFromInt(lw)) + 14;
                const ph = @as(f64, @floatFromInt(lh)) + 2;
                canvas.fillRounded(sn, accent, o[0] + (cw - pw) / 2, ly - 1, pw, ph, ph / 2);
                color = canvas.rgbaF(1, 1, 1, 1);
            }
            c.gtk_snapshot_save(sn);
            const pt = c.graphene_point_t{ .x = @floatCast(lx), .y = @floatCast(ly) };
            c.gtk_snapshot_translate(sn, &pt);
            c.gtk_snapshot_append_layout(sn, label, &color);
            c.gtk_snapshot_restore(sn);
        }
        self.drawScrollbar(sn);
    }

    fn drawScrollbar(self: *Thumbs, sn: *c.GtkSnapshot) void {
        const ch = self.contentH();
        if (self.bar_alpha <= 0 or ch <= self.view_h) return;
        const thumb = @max(36, self.view_h * self.view_h / ch);
        const avail = self.view_h - thumb - 8;
        const y = 4 + avail * std.math.clamp(self.y / (ch - self.view_h), 0, 1);
        const g: f64 = if (self.dark) 1 else 0;
        canvas.fillRounded(sn, canvas.rgbaF(g, g, g, 0.4 * self.bar_alpha), self.view_w - 9, y, 5, thumb, 2.5);
    }
};

test "thumbs api compiles" {
    std.testing.refAllDecls(Thumbs);
}
