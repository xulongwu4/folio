//! Small helpers for calling GLib/GTK from Zig.
const std = @import("std");
const c = @import("c");

/// g_signal_connect() is a C macro, so call the underlying function.
pub fn connect(instance: anytype, signal: [*:0]const u8, handler: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(@ptrCast(@alignCast(instance)), signal, @ptrCast(@alignCast(handler)), data, null, 0);
}

pub fn addClass(widget: anytype, class: [*:0]const u8) void {
    c.gtk_widget_add_css_class(@ptrCast(@alignCast(widget)), class);
}

/// Format into buf as a NUL-terminated string, truncating if it does not fit.
pub fn printZ(buf: []u8, comptime fmt: []const u8, args: anytype) [:0]const u8 {
    return std.mem.printSentinel(buf, fmt, args, 0) catch {
        buf[buf.len - 1] = 0;
        return buf[0 .. buf.len - 1 :0];
    };
}

/// View a C string as a slice; null becomes "".
pub fn cstr(p: [*c]const u8) []const u8 {
    if (p == null) return "";
    return std.mem.span(@as([*:0]const u8, @ptrCast(@alignCast(p))));
}
