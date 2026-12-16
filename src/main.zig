const std = @import("std");
const app = @import("app.zig");
const thumbnailer = @import("thumbnailer.zig");

pub fn main(init: std.process.Init) u8 {
    const argv = init.minimal.args.vector;
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--thumbnail")) {
        if (argv.len != 5) return thumbnailer.run("", "", "");
        return thumbnailer.run(std.mem.span(argv[2]), argv[3], argv[4]);
    }
    return app.run(@intCast(argv.len), @ptrCast(@constCast(argv.ptr)));
}

test {
    _ = @import("layout.zig");
    _ = @import("bookmarks.zig");
    _ = @import("figure.zig");
    _ = @import("keymap.zig");
    _ = @import("commands.zig");
    _ = @import("text.zig");
    _ = @import("annotations.zig");
    _ = @import("document.zig");
    _ = @import("djvu.zig");
    _ = @import("viewer.zig");
    _ = @import("pdfap.zig");
    _ = @import("config.zig");
    _ = @import("book.zig");
    _ = @import("thumbs.zig");
    _ = @import("thumbnailer.zig");
    _ = @import("canvas.zig");
    _ = @import("render.zig");
}
