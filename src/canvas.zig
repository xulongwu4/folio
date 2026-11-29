//! A widget that draws itself into a GtkSnapshot. Pages go to the GPU as
//! textures that GTK scales and composites, so scrolling and zooming do
//! not redraw pixels on the CPU. Cairo is used only for the overlays.
const std = @import("std");
const c = @import("c");

/// Callbacks of one canvas. The owner keeps it alive while the canvas
/// can draw, or clears it with setDelegate.
pub const Delegate = struct {
    ctx: ?*anyopaque = null,
    snapshot: ?*const fn (?*anyopaque, *c.GtkSnapshot) void = null,
    resize: ?*const fn (?*anyopaque, c_int, c_int) void = null,
};

const Instance = extern struct {
    parent: c.GtkWidget,
    delegate: ?*const Delegate,
};

var type_id: c.GType = 0;

fn classInit(klass: c.gpointer, _: c.gpointer) callconv(.c) void {
    const wc: *c.GtkWidgetClass = @ptrCast(@alignCast(klass));
    wc.snapshot = &snapshotImpl;
    wc.size_allocate = &sizeAllocate;
}

fn getType() c.GType {
    if (type_id == 0) type_id = c.g_type_register_static_simple(c.gtk_widget_get_type(), "FolioCanvas", @sizeOf(c.GtkWidgetClass), &classInit, @sizeOf(Instance), null, 0);
    return type_id;
}

/// A new floating canvas widget.
pub fn new(delegate: *const Delegate) *c.GtkWidget {
    const w: *c.GtkWidget = @ptrCast(@alignCast(c.g_object_new_with_properties(getType(), 0, null, null)));
    setDelegate(w, delegate);
    return w;
}

pub fn setDelegate(w: *c.GtkWidget, delegate: ?*const Delegate) void {
    const inst: *Instance = @ptrCast(@alignCast(w));
    inst.delegate = delegate;
}

fn snapshotImpl(widget: [*c]c.GtkWidget, snap: ?*c.GtkSnapshot) callconv(.c) void {
    const inst: *Instance = @ptrCast(@alignCast(widget));
    const d = inst.delegate orelse return;
    if (d.snapshot) |f| f(d.ctx, snap.?);
}

fn sizeAllocate(widget: [*c]c.GtkWidget, width: c_int, height: c_int, _: c_int) callconv(.c) void {
    // Popovers attached to the canvas follow it.
    var child = c.gtk_widget_get_first_child(widget);
    while (child != null) : (child = c.gtk_widget_get_next_sibling(child)) {
        if (c.g_type_check_instance_is_a(@ptrCast(child), c.gtk_popover_get_type()) != 0 and c.gtk_widget_get_visible(child) != 0)
            c.gtk_popover_present(@ptrCast(child));
    }
    const inst: *Instance = @ptrCast(@alignCast(widget));
    const d = inst.delegate orelse return;
    if (d.resize) |f| f(d.ctx, width, height);
}

/// Device pixels per logical pixel of the widget's window.
pub fn deviceScale(w: *c.GtkWidget) f64 {
    const native = c.gtk_widget_get_native(w) orelse return 1;
    const surface = c.gtk_native_get_surface(native) orelse return 1;
    const s = c.gdk_surface_get_scale(surface);
    return if (s > 0) s else 1;
}

// ----- snapshot helpers -----

pub fn rect(x: f64, y: f64, w: f64, h: f64) c.graphene_rect_t {
    return .{ .origin = .{ .x = @floatCast(x), .y = @floatCast(y) }, .size = .{ .width = @floatCast(@max(0, w)), .height = @floatCast(@max(0, h)) } };
}

pub fn rgba(color: u32, alpha: f64) c.GdkRGBA {
    return .{
        .red = @as(f32, @floatFromInt((color >> 16) & 0xff)) / 255,
        .green = @as(f32, @floatFromInt((color >> 8) & 0xff)) / 255,
        .blue = @as(f32, @floatFromInt(color & 0xff)) / 255,
        .alpha = @floatCast(alpha),
    };
}

pub fn rgbaF(r: f64, g: f64, b: f64, a: f64) c.GdkRGBA {
    return .{ .red = @floatCast(r), .green = @floatCast(g), .blue = @floatCast(b), .alpha = @floatCast(a) };
}

pub fn fill(snap: *c.GtkSnapshot, color: c.GdkRGBA, x: f64, y: f64, w: f64, h: f64) void {
    const r = rect(x, y, w, h);
    c.gtk_snapshot_append_color(snap, &color, &r);
}

fn rounded(x: f64, y: f64, w: f64, h: f64, radius: f64) c.GskRoundedRect {
    var rr: c.GskRoundedRect = undefined;
    const r = rect(x, y, w, h);
    _ = c.gsk_rounded_rect_init_from_rect(&rr, &r, @floatCast(@min(radius, @min(w, h) / 2)));
    return rr;
}

pub fn fillRounded(snap: *c.GtkSnapshot, color: c.GdkRGBA, x: f64, y: f64, w: f64, h: f64, radius: f64) void {
    const rr = rounded(x, y, w, h, radius);
    c.gtk_snapshot_push_rounded_clip(snap, &rr);
    fill(snap, color, x, y, w, h);
    c.gtk_snapshot_pop(snap);
}

pub fn border(snap: *c.GtkSnapshot, color: c.GdkRGBA, x: f64, y: f64, w: f64, h: f64, radius: f64, width: f64) void {
    const rr = rounded(x, y, w, h, radius);
    const bw: f32 = @floatCast(width);
    const widths = [4]f32{ bw, bw, bw, bw };
    const colors = [4]c.GdkRGBA{ color, color, color, color };
    c.gtk_snapshot_append_border(snap, &rr, &widths, &colors);
}

/// Soft shadow under a page.
pub fn shadow(snap: *c.GtkSnapshot, x: f64, y: f64, w: f64, h: f64, dark: bool) void {
    const rr = rounded(x, y, w, h, 1);
    const color = rgbaF(0, 0, 0, if (dark) 0.5 else 0.18);
    c.gtk_snapshot_append_outset_shadow(snap, &rr, &color, 0, 2, 0, 7);
}

pub fn pushClip(snap: *c.GtkSnapshot, x: f64, y: f64, w: f64, h: f64) void {
    const r = rect(x, y, w, h);
    c.gtk_snapshot_push_clip(snap, &r);
}

/// Draw a texture at (x, y), scaled by k logical pixels per texture pixel.
/// Unscaled textures keep their pixels exact.
pub fn texture(snap: *c.GtkSnapshot, tex: *c.GdkTexture, x: f64, y: f64, k: f64, dev: f64) void {
    const tw: f64 = @floatFromInt(c.gdk_texture_get_width(tex));
    const th: f64 = @floatFromInt(c.gdk_texture_get_height(tex));
    const r = rect(x, y, tw * k, th * k);
    const exact = @abs(k * dev - 1) < 1e-3;
    c.gtk_snapshot_append_scaled_texture(snap, tex, if (exact) c.GSK_SCALING_FILTER_NEAREST else c.GSK_SCALING_FILTER_TRILINEAR, &r);
}

/// A cairo context for drawing inside the rectangle, in widget coordinates.
/// The caller destroys it.
pub fn cairo(snap: *c.GtkSnapshot, x: f64, y: f64, w: f64, h: f64) ?*c.cairo_t {
    if (w <= 0 or h <= 0) return null;
    const r = rect(x, y, w, h);
    return c.gtk_snapshot_append_cairo(snap, &r);
}

/// Intersection of two rectangles [x, y, w, h], or null when empty.
pub fn intersect(a: [4]f64, b: [4]f64) ?[4]f64 {
    const x1 = @max(a[0], b[0]);
    const y1 = @max(a[1], b[1]);
    const x2 = @min(a[0] + a[2], b[0] + b[2]);
    const y2 = @min(a[1] + a[3], b[1] + b[3]);
    if (x2 <= x1 or y2 <= y1) return null;
    return .{ x1, y1, x2 - x1, y2 - y1 };
}

/// Bounding box of rectangles [x, y, w, h], grown as boxes are added.
pub const Bounds = struct {
    x1: f64 = std.math.inf(f64),
    y1: f64 = std.math.inf(f64),
    x2: f64 = -std.math.inf(f64),
    y2: f64 = -std.math.inf(f64),

    pub fn add(self: *Bounds, x1: f64, y1: f64, x2: f64, y2: f64) void {
        self.x1 = @min(self.x1, @min(x1, x2));
        self.y1 = @min(self.y1, @min(y1, y2));
        self.x2 = @max(self.x2, @max(x1, x2));
        self.y2 = @max(self.y2, @max(y1, y2));
    }

    pub fn get(self: Bounds, pad: f64) ?[4]f64 {
        if (self.x2 < self.x1) return null;
        return .{ self.x1 - pad, self.y1 - pad, self.x2 - self.x1 + 2 * pad, self.y2 - self.y1 + 2 * pad };
    }
};

test "rectangles" {
    try std.testing.expectEqual(@as(?[4]f64, .{ 5, 5, 5, 5 }), intersect(.{ 0, 0, 10, 10 }, .{ 5, 5, 10, 10 }));
    try std.testing.expectEqual(@as(?[4]f64, null), intersect(.{ 0, 0, 10, 10 }, .{ 10, 0, 10, 10 }));
    var b: Bounds = .{};
    try std.testing.expectEqual(@as(?[4]f64, null), b.get(0));
    b.add(1, 2, 3, 4);
    b.add(0, 5, -1, 3);
    try std.testing.expectEqual(@as(?[4]f64, .{ -2, 1, 6, 5 }), b.get(1));
}
