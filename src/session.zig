//! Per-file reading position and global settings, kept in a GKeyFile at
//! $XDG_STATE_HOME/folio/session.ini.
const std = @import("std");
const c = @import("c");
const layout = @import("layout.zig");

const settings_group = "settings";

pub const Session = struct {
    kf: *c.GKeyFile,
    path: [*c]u8,

    pub fn load() Session {
        const kf = c.g_key_file_new().?;
        const path = c.g_build_filename(c.g_get_user_state_dir(), "folio", "session.ini", @as(?*anyopaque, null));
        _ = c.g_key_file_load_from_file(kf, path, c.G_KEY_FILE_NONE, null);
        return .{ .kf = kf, .path = path };
    }

    pub fn deinit(self: *Session) void {
        c.g_key_file_free(self.kf);
        c.g_free(self.path);
    }

    fn group(uri: [*:0]const u8) [*c]u8 {
        return c.g_compute_checksum_for_string(c.G_CHECKSUM_SHA256, uri, -1);
    }

    pub fn get(self: Session, uri: [*:0]const u8) ?layout.ViewState {
        const g = group(uri);
        defer c.g_free(g);
        if (c.g_key_file_has_group(self.kf, g) == 0) return null;
        const fit = c.g_key_file_get_integer(self.kf, g, "fit", null);
        return .{
            .page = @intCast(@max(0, c.g_key_file_get_integer(self.kf, g, "page", null))),
            .frac = std.math.clamp(c.g_key_file_get_double(self.kf, g, "offset", null), 0, 1),
            .scale = std.math.clamp(c.g_key_file_get_double(self.kf, g, "scale", null), 0.1, 8),
            .fit = if (fit >= 0 and fit <= 2) @enumFromInt(fit) else .width,
        };
    }

    pub fn put(self: Session, uri: [*:0]const u8, st: layout.ViewState) void {
        const g = group(uri);
        defer c.g_free(g);
        c.g_key_file_set_string(self.kf, g, "uri", uri);
        c.g_key_file_set_integer(self.kf, g, "page", @intCast(st.page));
        c.g_key_file_set_double(self.kf, g, "offset", st.frac);
        c.g_key_file_set_double(self.kf, g, "scale", st.scale);
        c.g_key_file_set_integer(self.kf, g, "fit", @intFromEnum(st.fit));
    }

    pub fn recolor(self: Session) bool {
        return c.g_key_file_get_boolean(self.kf, settings_group, "recolor", null) != 0;
    }

    pub fn setRecolor(self: Session, on: bool) void {
        c.g_key_file_set_boolean(self.kf, settings_group, "recolor", @intFromBool(on));
    }

    pub fn save(self: Session) void {
        const dir = c.g_path_get_dirname(self.path);
        defer c.g_free(dir);
        _ = c.g_mkdir_with_parents(dir, 0o700);
        _ = c.g_key_file_save_to_file(self.kf, self.path, null);
    }
};
