const std = @import("std");
const app = @import("app.zig");

pub fn main(init: std.process.Init) u8 {
    const argv = init.minimal.args.vector;
    return app.run(@intCast(argv.len), @ptrCast(@constCast(argv.ptr)));
}

test {
    _ = @import("layout.zig");
    _ = @import("keymap.zig");
    _ = @import("commands.zig");
    _ = @import("text.zig");
    _ = @import("annotations.zig");
    _ = @import("document.zig");
    _ = @import("viewer.zig");
    _ = @import("pdfap.zig");
    _ = @import("config.zig");
    _ = @import("book.zig");
}
