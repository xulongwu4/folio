//! "folio --thumbnail SIZE INPUT OUTPUT": writes a PNG of the first page
//! for file managers (see data/folio.thumbnailer).
const std = @import("std");
const c = @import("c");
const document = @import("document.zig");
const djvu = @import("djvu.zig");

/// Render the first page of the PDF or DjVu file at input (a path or URI)
/// to a PNG at output, scaled so the longer side is size pixels. Returns
/// the exit code.
pub fn run(size_arg: []const u8, input: [*:0]const u8, output: [*:0]const u8) u8 {
    const size = std.fmt.parseInt(u32, size_arg, 10) catch return usage();
    if (size == 0 or size > 4096) return usage();
    const file = c.g_file_new_for_commandline_arg(input);
    defer c.g_object_unref(file);
    if (document.kindOf(file.?) == .djvu) return runDjvu(file.?, size, input, output);
    var err: ?*c.GError = null;
    const doc = c.poppler_document_new_from_gfile(file, null, null, @ptrCast(&err)) orelse {
        std.log.err("cannot open {s}: {s}", .{ input, if (err) |e| std.mem.span(e.message) else "unknown error" });
        if (err) |e| c.g_error_free(e);
        return 1;
    };
    defer c.g_object_unref(doc);
    const page = c.poppler_document_get_page(doc, 0) orelse {
        std.log.err("{s} has no pages", .{input});
        return 1;
    };
    defer c.g_object_unref(page);
    var w: f64 = 0;
    var h: f64 = 0;
    c.poppler_page_get_size(page, &w, &h);
    if (w <= 0 or h <= 0) return 1;
    const scale = @as(f64, @floatFromInt(size)) / @max(w, h);
    const pw: c_int = @max(1, @as(c_int, @intFromFloat(@round(w * scale))));
    const ph: c_int = @max(1, @as(c_int, @intFromFloat(@round(h * scale))));
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_RGB24, pw, ph);
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface);
    c.cairo_set_source_rgb(cr, 1, 1, 1);
    c.cairo_paint(cr);
    c.cairo_scale(cr, scale, scale);
    c.poppler_page_render(page, cr);
    c.cairo_destroy(cr);
    return writePng(surface, output);
}

fn runDjvu(file: *c.GFile, size: u32, input: [*:0]const u8, output: [*:0]const u8) u8 {
    const d = djvu.Doc.open(file) catch {
        std.log.err("cannot open {s}", .{input});
        return 1;
    };
    defer d.deinit();
    if (d.pageCount() == 0) {
        std.log.err("{s} has no pages", .{input});
        return 1;
    }
    const ps = d.pageSize(0);
    const surface = d.renderPage(0, ps, @as(f64, @floatFromInt(size)) / @max(ps.w, ps.h)) orelse return 1;
    defer c.cairo_surface_destroy(surface);
    return writePng(surface, output);
}

fn writePng(surface: ?*c.cairo_surface_t, output: [*:0]const u8) u8 {
    if (c.cairo_surface_write_to_png(surface, output) != c.CAIRO_STATUS_SUCCESS) {
        std.log.err("cannot write {s}", .{output});
        return 1;
    }
    return 0;
}

fn usage() u8 {
    std.log.err("usage: folio --thumbnail SIZE INPUT OUTPUT", .{});
    return 2;
}
