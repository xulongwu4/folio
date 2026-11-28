//! Text boxes: measuring and drawing their text with Pango, so the
//! viewer, the inline editor and the exported PDF agree on the layout.
const std = @import("std");
const c = @import("c");
const annotations = @import("annotations.zig");
const document = @import("document.zig");

const Annot = annotations.Annot;
const Rect = annotations.Rect;

/// Space between the box edge and the text, in points.
pub const pad: f64 = 3;
/// Narrowest box, in points.
pub const min_width: f64 = 16;
pub const font_family = "Helvetica";
/// Font sizes that < and > step through.
pub const sizes = [_]f64{ 6, 8, 9, 10, 11, 12, 14, 16, 18, 20, 24, 28, 32, 40, 48, 64, 72 };

/// The next size up or down from size.
pub fn stepSize(size: f64, up: bool) f64 {
    if (up) {
        for (sizes) |s| if (s > size + 0.01) return s;
        return sizes[sizes.len - 1];
    }
    var i = sizes.len;
    while (i > 0) {
        i -= 1;
        if (sizes[i] < size - 0.01) return sizes[i];
    }
    return sizes[0];
}

/// A layout for txt in user units of cr, which must be points.
fn makeLayout(cr: *c.cairo_t, txt: []const u8, size: f64, width: f64) ?*c.PangoLayout {
    const lay = c.pango_cairo_create_layout(cr) orelse return null;
    // Unhinted metrics keep the layout the same at every zoom level.
    const opts = c.cairo_font_options_create();
    defer c.cairo_font_options_destroy(opts);
    c.cairo_font_options_set_hint_metrics(opts, c.CAIRO_HINT_METRICS_OFF);
    c.cairo_font_options_set_hint_style(opts, c.CAIRO_HINT_STYLE_NONE);
    c.pango_cairo_context_set_font_options(c.pango_layout_get_context(lay), opts);
    c.pango_layout_context_changed(lay);
    const desc = c.pango_font_description_new();
    defer c.pango_font_description_free(desc);
    c.pango_font_description_set_family(desc, font_family);
    c.pango_font_description_set_absolute_size(desc, size * c.PANGO_SCALE);
    c.pango_layout_set_font_description(lay, desc);
    if (width > 0) {
        c.pango_layout_set_width(lay, @intFromFloat(@max(1, width - 2 * pad) * c.PANGO_SCALE));
        c.pango_layout_set_wrap(lay, c.PANGO_WRAP_WORD_CHAR);
    }
    c.pango_layout_set_text(lay, txt.ptr, @intCast(txt.len));
    return lay;
}

/// Box size (w, h) in points for txt at size points, wrapped at width
/// points, or as wide as the text when width is 0.
pub fn measure(txt: []const u8, size: f64, width: f64) [2]f64 {
    const surf = c.cairo_image_surface_create(c.CAIRO_FORMAT_A8, 1, 1);
    defer c.cairo_surface_destroy(surf);
    const cr = c.cairo_create(surf) orelse return .{ min_width, size + 2 * pad };
    defer c.cairo_destroy(cr);
    const lay = makeLayout(cr, if (txt.len == 0) " " else txt, size, width) orelse return .{ min_width, size + 2 * pad };
    defer c.g_object_unref(lay);
    var ink: c.PangoRectangle = undefined;
    var logical: c.PangoRectangle = undefined;
    c.pango_layout_get_extents(lay, &ink, &logical);
    const scale: f64 = c.PANGO_SCALE;
    const w = if (width > 0) width else @as(f64, @floatFromInt(logical.width)) / scale + 2 * pad;
    const h = @as(f64, @floatFromInt(logical.height)) / scale + 2 * pad;
    return .{ @max(min_width, @max(w, size * 0.6 + 2 * pad)), h };
}

/// Set a.rects to one box rect at its current top-left corner that fits
/// its text. buf holds the rect; a must not outlive it.
pub fn fit(a: *Annot, buf: *[1]Rect, x: f64, y: f64) void {
    const sz = measure(a.contents, a.font_size, a.width);
    buf[0] = .{ .x1 = x, .y1 = y, .x2 = x + sz[0], .y2 = y + sz[1] };
    a.rects = buf;
}

fn source(cr: *c.cairo_t, color: u32, night: bool) void {
    const col = if (night) document.recolorPixel(0xff000000 | color) & 0xffffff else color;
    const f = struct {
        fn ch(v: u32) f64 {
            return @as(f64, @floatFromInt(v & 0xff)) / 255.0;
        }
    }.ch;
    c.cairo_set_source_rgb(cr, f(col >> 16), f(col >> 8), f(col));
}

/// Draw a text box; (left, top) is the page origin in widget pixels and s
/// is pixels per point.
pub fn draw(cr: *c.cairo_t, a: Annot, left: f64, top: f64, s: f64, night: bool) void {
    if (a.rects.len == 0) return;
    const r = a.rects[0];
    const x = left + r.x1 * s;
    const y = top + r.y1 * s;
    const w = (r.x2 - r.x1) * s;
    const h = (r.y2 - r.y1) * s;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    switch (a.box) {
        .none => {},
        .fill => {
            source(cr, annotations.tintOf(a.color), night);
            c.cairo_rectangle(cr, x, y, w, h);
            c.cairo_fill(cr);
        },
        .border => {
            const lw = @max(1, s);
            source(cr, a.color, night);
            c.cairo_set_line_width(cr, lw);
            c.cairo_rectangle(cr, x + lw / 2, y + lw / 2, w - lw, h - lw);
            c.cairo_stroke(cr);
        },
    }
    c.cairo_rectangle(cr, x, y, w, h);
    c.cairo_clip(cr);
    c.cairo_translate(cr, x + pad * s, y + pad * s);
    c.cairo_scale(cr, s, s);
    const lay = makeLayout(cr, a.contents, a.font_size, a.width) orelse return;
    defer c.g_object_unref(lay);
    source(cr, a.color, night);
    c.pango_cairo_show_layout(cr, lay);
}

test "text boxes grow with their text and wrap at a set width" {
    const short = measure("Hi", 12, 0);
    const long = measure("Hello there, world", 12, 0);
    try std.testing.expect(long[0] > short[0]);
    try std.testing.expectApproxEqAbs(short[1], long[1], 0.01);
    const wrapped = measure("Hello there, world", 12, 50);
    try std.testing.expectEqual(@as(f64, 50), wrapped[0]);
    try std.testing.expect(wrapped[1] > long[1] * 1.5);
    const two_lines = measure("a\nb", 12, 0);
    try std.testing.expect(two_lines[1] > short[1] * 1.5);
    try std.testing.expect(measure("Hi", 24, 0)[1] - 2 * pad > (short[1] - 2 * pad) * 1.8);
    try std.testing.expectEqual(@as(f64, 14), stepSize(12, true));
    try std.testing.expectEqual(@as(f64, 11), stepSize(12, false));
    try std.testing.expectEqual(@as(f64, 72), stepSize(72, true));
}
