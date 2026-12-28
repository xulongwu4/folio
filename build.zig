const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // C headers for GTK4, libadwaita, poppler and djvulibre, translated into a Zig module.
    const c = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    c.linkSystemLibrary("libadwaita-1", .{});
    c.linkSystemLibrary("poppler-glib", .{});
    c.linkSystemLibrary("ddjvuapi", .{});
    c.linkSystemLibrary("harfbuzz-subset", .{});
    const c_mod = c.createModule();

    const exe = b.addExecutable(.{
        .name = "folio",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "c", .module = c_mod }},
        }),
    });
    b.installArtifact(exe);
    // File managers use this to make PDF thumbnails with "folio --thumbnail".
    b.installFile("data/folio.thumbnailer", "share/thumbnailers/folio.thumbnailer");
    // The desktop entry and icon are named after the application ID, so desktops match them to Folio's windows.
    b.installFile("data/dev.folio.Reader.desktop", "share/applications/dev.folio.Reader.desktop");
    b.installFile("data/dev.folio.Reader.svg", "share/icons/hicolor/scalable/apps/dev.folio.Reader.svg");

    const run_step = b.step("run", "Run Folio");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const tests = b.addTest(.{ .root_module = exe.root_module });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
