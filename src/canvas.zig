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

/// A GSK color matrix: on unpremultiplied RGBA in 0..1, output channel j
/// is the sum of input channel i times m[i * 4 + j], plus offset[j].
pub const ColorMatrix = struct { m: [16]f32, offset: [4]f32 };

/// Night mode as two color matrices, applied in order with the result
/// of each clamped to 0..1: invert lightness while keeping chroma, then
/// map white..black to paper..ink. Matches document.recolorPixel.
pub fn nightMatrices(paper: [3]u8, ink: [3]u8) [2]ColorMatrix {
    const luma = [3]f32{ 77.0 / 256.0, 150.0 / 256.0, 29.0 / 256.0 };
    var invert: ColorMatrix = .{ .m = @splat(0), .offset = .{ 1, 1, 1, 0 } };
    for (0..3) |i| for (0..3) |j| {
        invert.m[i * 4 + j] = @as(f32, if (i == j) 1 else 0) - 2 * luma[i];
    };
    invert.m[15] = 1;
    var map: ColorMatrix = .{ .m = @splat(0), .offset = @splat(0) };
    for (0..3) |k| {
        const p: f32 = @as(f32, @floatFromInt(paper[k])) / 255;
        const q: f32 = @as(f32, @floatFromInt(ink[k])) / 255;
        map.m[k * 5] = q - p;
        map.offset[k] = p;
    }
    map.m[15] = 1;
    return .{ invert, map };
}

// graphene's matrix and vector hold SIMD fields that translate-c cannot
// put in extern structs, so these are declared here with the same size
// and alignment.
const Matrix = extern struct { v: [16]f32 align(16) };
const Vec4 = extern struct { v: [4]f32 align(16) };
extern fn graphene_matrix_init_from_float(m: *Matrix, v: *const [16]f32) *Matrix;
extern fn graphene_vec4_init(v: *Vec4, x: f32, y: f32, z: f32, w: f32) *Vec4;
extern fn gtk_snapshot_push_color_matrix(snap: *c.GtkSnapshot, m: *const Matrix, offset: *const Vec4) void;

fn pushMatrix(snap: *c.GtkSnapshot, cm: ColorMatrix) void {
    var m: Matrix = undefined;
    _ = graphene_matrix_init_from_float(&m, &cm.m);
    var v: Vec4 = undefined;
    _ = graphene_vec4_init(&v, cm.offset[0], cm.offset[1], cm.offset[2], cm.offset[3]);
    gtk_snapshot_push_color_matrix(snap, &m, &v);
}

/// Draw what follows in night colors, until popNight.
pub fn pushNight(snap: *c.GtkSnapshot, paper: [3]u8, ink: [3]u8) void {
    const ms = nightMatrices(paper, ink);
    // The node pushed first applies last.
    pushMatrix(snap, ms[1]);
    pushMatrix(snap, ms[0]);
}

pub fn popNight(snap: *c.GtkSnapshot) void {
    c.gtk_snapshot_pop(snap);
    c.gtk_snapshot_pop(snap);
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

/// A bookmark ribbon with a notch cut into its end: hanging down from its
/// top edge, or lying with the notch at its left end.
pub fn ribbon(snap: *c.GtkSnapshot, color: c.GdkRGBA, x: f64, y: f64, w: f64, h: f64, hanging: bool) void {
    const cr = cairo(snap, x, y, w, h) orelse return;
    defer c.cairo_destroy(cr);
    c.cairo_move_to(cr, x + w, y);
    c.cairo_line_to(cr, x + w, y + h);
    if (hanging) {
        c.cairo_line_to(cr, x + w / 2, y + h - w / 2);
        c.cairo_line_to(cr, x, y + h);
        c.cairo_line_to(cr, x, y);
    } else {
        c.cairo_line_to(cr, x, y + h);
        c.cairo_line_to(cr, x + h / 2, y + h / 2);
        c.cairo_line_to(cr, x, y);
    }
    c.cairo_close_path(cr);
    c.cairo_set_source_rgba(cr, color.red, color.green, color.blue, color.alpha);
    c.cairo_fill(cr);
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

test "night matrices match the night pixel map" {
    const document = @import("document.zig");
    const paper = [3]u8{ 0x24, 0x24, 0x29 };
    const ink = [3]u8{ 0xdc, 0xdc, 0xe2 };
    const ms = nightMatrices(paper, ink);
    const pixels = [_]u32{ 0xffffffff, 0xff000000, 0xff808080, 0xffff0000, 0xff00ff00, 0xff0000ff, 0xff3584e4, 0xffffe066, 0xff1e1e1e };
    for (pixels) |px| {
        var v = [4]f32{ 0, 0, 0, 1 };
        for (0..3) |k| v[k] = @as(f32, @floatFromInt((px >> @intCast(16 - 8 * k)) & 0xff)) / 255;
        for (ms) |cm| {
            var out: [4]f32 = undefined;
            for (0..4) |j| {
                var sum = cm.offset[j];
                for (0..4) |i| sum += v[i] * cm.m[i * 4 + j];
                out[j] = std.math.clamp(sum, 0, 1);
            }
            v = out;
        }
        const want = document.recolorWith(px, paper, ink);
        for (0..3) |k| {
            const got: i32 = @intFromFloat(@round(v[k] * 255));
            const exp: i32 = @intCast((want >> @intCast(16 - 8 * k)) & 0xff);
            try std.testing.expect(@abs(got - exp) <= 2);
        }
    }
}
