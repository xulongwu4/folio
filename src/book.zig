//! A document with its outline and annotations, shared by every pane
//! that shows it.
//!
//! Annotations are kept in a sidecar file named after the SHA-256 of the
//! PDF's contents, so they follow the file when it is moved, renamed or
//! copied. An index maps each path to the contents Folio last saw there;
//! it finds the unsaved annotations of a PDF that changed on disk.
const std = @import("std");
const c = @import("c");
const gtk = @import("gtk.zig");
const document = @import("document.zig");
const annotations = @import("annotations.zig");

const Document = document.Document;
const gpa = std.heap.c_allocator;

/// Every open book, so a file opened twice shares one Book.
var books: std.ArrayList(*Book) = .empty;

pub const Book = struct {
    doc: Document,
    uri: [*c]u8,
    title: [*c]u8,
    outline: []document.OutlineItem = &.{},
    store: annotations.Store,
    /// Fingerprint of the PDF the annotations belong to.
    fp: annotations.Fingerprint = .{},
    /// Hex SHA-256 of the PDF's contents: the name of the sidecar file.
    key: Key = undefined,
    /// Hex SHA-256 of the URI: the key of the path in the index, and the
    /// sidecar name used by older versions of Folio.
    path_key: Key = undefined,
    /// A sidecar the annotations were loaded from under another name; it
    /// is removed once they are saved under key.
    old_key: ?Key = null,
    /// Store version last written to the sidecar file.
    saved_version: u64 = 0,
    save_timeout: c_uint = 0,
    /// Number of panes showing the book.
    refs: u32 = 1,
    /// Something the user should know about how the annotations loaded.
    notice: ?[]const u8 = null,

    /// Return the open book for file, or open it.
    pub fn acquire(file: *c.GFile, err: *?*c.GError) !*Book {
        for (books.items) |b| {
            if (c.g_file_equal(b.doc.file, file) != 0) {
                b.refs += 1;
                return b;
            }
        }
        var doc = try Document.open(gpa, file, err);
        const self = gpa.create(Book) catch |e| {
            doc.deinit(gpa);
            return e;
        };
        self.* = .{
            .doc = doc,
            .uri = c.g_file_get_uri(file),
            .title = doc.title(),
            .store = annotations.Store.init(gpa),
        };
        self.path_key = hexSum(self.uri);
        books.append(gpa, self) catch {};
        self.outline = self.doc.outline(gpa) catch &.{};
        self.loadAnnots();
        return self;
    }

    /// Drop one reference; the last one saves and frees the book.
    pub fn release(self: *Book) void {
        self.refs -= 1;
        if (self.refs > 0) return;
        self.save();
        if (std.mem.indexOfScalar(*Book, books.items, self)) |i| _ = books.swapRemove(i);
        self.store.deinit();
        self.doc.deinit(gpa);
        Document.freeOutline(gpa, self.outline);
        c.g_free(self.uri);
        c.g_free(self.title);
        gpa.destroy(self);
    }

    /// Open the file again. Detach every viewer of the book first.
    pub fn reopen(self: *Book, err: *?*c.GError) !void {
        const doc = try Document.open(gpa, self.doc.file, err);
        self.save();
        self.doc.deinit(gpa);
        self.doc = doc;
        c.g_free(self.title);
        self.title = doc.title();
        Document.freeOutline(gpa, self.outline);
        self.outline = self.doc.outline(gpa) catch &.{};
        self.loadAnnots();
    }

    /// Load annotations from the sidecar file, or from the PDF when no
    /// sidecar belongs to it.
    fn loadAnnots(self: *Book) void {
        self.fp = self.doc.fingerprint();
        self.key = contentKey(self.doc.file) orelse self.path_key;
        self.old_key = null;
        self.store.clear();
        self.saved_version = self.store.version;
        // Annotations saved for exactly these contents, wherever the file was.
        if (self.readSidecar(self.key)) |loaded| {
            self.adopt(loaded);
            if (self.store.items.items.len > 0 or self.store.dirty) indexPut(self.path_key, self.key);
            return;
        }
        // Annotations for this path: an earlier version of the file, or a
        // sidecar named after the path by an older Folio. Use them when they
        // still match the file or hold unsaved changes.
        const candidates = [_]?Key{ indexGet(self.path_key), self.path_key };
        for (candidates) |cand| {
            const old = cand orelse continue;
            if (std.mem.eql(u8, &old, &self.key)) continue;
            const loaded = self.readSidecar(old) orelse continue;
            const same = loaded.pdf.size == self.fp.size and loaded.pdf.mtime == self.fp.mtime;
            if (!same and !loaded.dirty) {
                loaded.deinit(gpa);
                continue;
            }
            if (!same) self.notice = "The PDF changed on disk; showing Folio\u{2019}s unsaved annotations";
            self.adopt(loaded);
            // Move them to the sidecar of the current contents.
            self.old_key = old;
            self.saved_version = self.store.version -% 1;
            return;
        }
        var list: std.ArrayList(annotations.Annot) = .empty;
        defer list.deinit(gpa);
        self.doc.importAnnots(gpa, &list) catch {};
        self.store.adopt(list.items, false) catch {};
        self.saved_version = self.store.version;
    }

    fn readSidecar(self: *Book, key: Key) ?annotations.Loaded {
        const path = sidecarPath(key);
        defer c.g_free(path);
        var contents: [*c]u8 = null;
        var len: c.gsize = 0;
        if (c.g_file_get_contents(path, &contents, &len, null) == 0) return null;
        defer c.g_free(contents);
        return annotations.fromJson(gpa, contents[0..@intCast(len)]) catch {
            self.notice = "Could not read the saved annotations";
            return null;
        };
    }

    fn adopt(self: *Book, loaded: annotations.Loaded) void {
        self.store.adopt(loaded.items, loaded.dirty) catch {};
        gpa.free(loaded.items);
        self.saved_version = self.store.version;
    }

    /// Write the store to the sidecar file if it changed.
    pub fn save(self: *Book) void {
        if (self.save_timeout != 0) _ = c.g_source_remove(self.save_timeout);
        self.save_timeout = 0;
        if (self.store.version == self.saved_version) return;
        const path = sidecarPath(self.key);
        defer c.g_free(path);
        if (self.store.items.items.len == 0 and !self.store.dirty) {
            const file = c.g_file_new_for_path(path);
            defer c.g_object_unref(file);
            _ = c.g_file_delete(file, null, null);
            indexPut(self.path_key, null);
        } else {
            const json = self.store.toJson(gpa, std.mem.span(@as([*:0]const u8, @ptrCast(self.uri))), self.fp) catch return;
            defer gpa.free(json);
            const dir = c.g_path_get_dirname(path);
            defer c.g_free(dir);
            _ = c.g_mkdir_with_parents(dir, 0o700);
            var err: ?*c.GError = null;
            if (c.g_file_set_contents(path, json.ptr, @intCast(json.len), @ptrCast(&err)) == 0) {
                std.log.warn("could not save annotations: {s}", .{if (err) |e| gtk.cstr(e.message) else "unknown error"});
                if (err) |e| c.g_error_free(e);
                return;
            }
            indexPut(self.path_key, self.key);
        }
        if (self.old_key) |old| {
            if (!std.mem.eql(u8, &old, &self.key)) deleteSidecar(old);
            self.old_key = null;
        }
        self.saved_version = self.store.version;
    }

    /// Save the sidecar file shortly, so bursts of edits write once.
    pub fn scheduleSave(self: *Book) void {
        if (self.save_timeout == 0) self.save_timeout = c.g_timeout_add(1000, @ptrCast(&onSaveTimeout), self);
    }

    fn onSaveTimeout(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Book = @ptrCast(@alignCast(data));
        self.save_timeout = 0;
        self.save();
        return 0;
    }

    /// Save the annotations into the PDF, or into a copy at target.
    /// Returns true when the PDF itself was written.
    pub const Written = struct {
        /// The annotations went into the document's own file.
        in_place: bool,
        /// Text boxes carry their fonts (false: viewers fall back to Helvetica).
        fonts: bool,
    };

    pub fn write(self: *Book, target: ?*c.GFile, err: *?*c.GError) !Written {
        const fonts = try self.doc.save(gpa, self.store.items.items, target, err);
        if (target) |t| if (c.g_file_equal(t, self.doc.file) == 0) return .{ .in_place = false, .fonts = fonts };
        self.store.dirty = false;
        self.store.version +%= 1;
        self.fp = self.doc.fingerprint();
        // The contents changed, so the sidecar moves to their new name.
        if (contentKey(self.doc.file)) |k| if (!std.mem.eql(u8, &k, &self.key)) {
            if (self.old_key == null) self.old_key = self.key;
            self.key = k;
        };
        self.save();
        return .{ .in_place = true, .fonts = fonts };
    }
};

/// A hex SHA-256.
const Key = [64]u8;

fn hexSum(s: [*c]const u8) Key {
    const sum = c.g_compute_checksum_for_string(c.G_CHECKSUM_SHA256, s, -1);
    defer c.g_free(sum);
    var key: Key = undefined;
    @memcpy(&key, gtk.cstr(sum)[0..key.len]);
    return key;
}

/// The SHA-256 of a file's contents.
fn contentKey(file: *c.GFile) ?Key {
    const is = c.g_file_read(file, null, null) orelse return null;
    defer c.g_object_unref(is);
    const sum = c.g_checksum_new(c.G_CHECKSUM_SHA256) orelse return null;
    defer c.g_checksum_free(sum);
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = c.g_input_stream_read(@ptrCast(is), &buf, buf.len, null, null);
        if (n < 0) return null;
        if (n == 0) break;
        c.g_checksum_update(sum, &buf, n);
    }
    var key: Key = undefined;
    @memcpy(&key, gtk.cstr(c.g_checksum_get_string(sum))[0..key.len]);
    return key;
}

fn sidecarPath(key: Key) [*c]u8 {
    var buf: [80]u8 = undefined;
    const name = gtk.printZ(&buf, "{s}.json", .{&key});
    return c.g_build_filename(c.g_get_user_state_dir(), "folio", "annotations", name.ptr, @as(?*anyopaque, null));
}

fn deleteSidecar(key: Key) void {
    const path = sidecarPath(key);
    defer c.g_free(path);
    _ = c.g_remove(path);
}

fn indexPath() [*c]u8 {
    return c.g_build_filename(c.g_get_user_state_dir(), "folio", "annotations", "index.ini", @as(?*anyopaque, null));
}

/// The contents last seen at the path with path_key.
fn indexGet(path_key: Key) ?Key {
    const kf = c.g_key_file_new();
    defer c.g_key_file_free(kf);
    const path = indexPath();
    defer c.g_free(path);
    if (c.g_key_file_load_from_file(kf, path, c.G_KEY_FILE_NONE, null) == 0) return null;
    const name: [65]u8 = path_key ++ [1]u8{0};
    const v = c.g_key_file_get_string(kf, "paths", &name, null) orelse return null;
    defer c.g_free(v);
    const s = gtk.cstr(v);
    if (s.len != 64) return null;
    return s[0..64].*;
}

/// Record the contents at a path, or forget the path when key is null.
fn indexPut(path_key: Key, key: ?Key) void {
    if (indexGet(path_key)) |old| {
        if (key != null and std.mem.eql(u8, &old, &key.?)) return;
    } else if (key == null) return;
    const kf = c.g_key_file_new();
    defer c.g_key_file_free(kf);
    const path = indexPath();
    defer c.g_free(path);
    _ = c.g_key_file_load_from_file(kf, path, c.G_KEY_FILE_KEEP_COMMENTS, null);
    const name: [65]u8 = path_key ++ [1]u8{0};
    if (key) |k| {
        const value: [65]u8 = k ++ [1]u8{0};
        c.g_key_file_set_string(kf, "paths", &name, &value);
    } else _ = c.g_key_file_remove_key(kf, "paths", &name, null);
    const dir = c.g_path_get_dirname(path);
    defer c.g_free(dir);
    _ = c.g_mkdir_with_parents(dir, 0o700);
    _ = c.g_key_file_save_to_file(kf, path, null);
}

fn exists(path: [*c]const u8) bool {
    return c.g_file_test(path, c.G_FILE_TEST_EXISTS) != 0;
}

fn sidecarExists(key: Key) bool {
    const path = sidecarPath(key);
    defer c.g_free(path);
    return exists(path);
}

fn makePdf(path: [*c]const u8) void {
    const surface = c.cairo_pdf_surface_create(path, 200, 200);
    const cr = c.cairo_create(surface);
    c.cairo_move_to(cr, 20, 100);
    c.cairo_show_text(cr, "hello world");
    c.cairo_show_page(cr);
    c.cairo_destroy(cr);
    c.cairo_surface_destroy(surface);
}

fn removeTree(path: [*c]const u8) void {
    if (c.g_file_test(path, c.G_FILE_TEST_IS_DIR) != 0) {
        if (c.g_dir_open(path, 0, null)) |dir| {
            defer c.g_dir_close(dir);
            while (c.g_dir_read_name(dir)) |name| {
                const child = c.g_build_filename(path, name, @as(?*anyopaque, null));
                defer c.g_free(child);
                removeTree(child);
            }
        }
    }
    _ = c.g_remove(path);
}

fn highlight(y: f64) annotations.Annot {
    const rects = struct {
        var r: [1]annotations.Rect = undefined;
    };
    rects.r[0] = .{ .x1 = 10, .y1 = y, .x2 = 50, .y2 = y + 10 };
    return .{ .kind = .highlight, .page = 0, .color = 0xffe066, .rects = &rects.r };
}

test "annotations follow the pdf" {
    const testing = std.testing;
    const tmp = c.g_dir_make_tmp("folio-test-XXXXXX", null) orelse return error.SkipZigTest;
    defer c.g_free(tmp);
    defer removeTree(tmp);
    const state = c.g_build_filename(tmp, "state", @as(?*anyopaque, null));
    defer c.g_free(state);
    _ = c.g_setenv("XDG_STATE_HOME", state, 1);
    // GLib reads the variable once per process.
    if (!std.mem.eql(u8, gtk.cstr(c.g_get_user_state_dir()), gtk.cstr(state))) return error.SkipZigTest;
    var err: ?*c.GError = null;
    defer if (err) |e| c.g_error_free(e);

    const a_path = c.g_build_filename(tmp, "a.pdf", @as(?*anyopaque, null));
    defer c.g_free(a_path);
    makePdf(a_path);
    const fa = c.g_file_new_for_path(a_path).?;
    defer c.g_object_unref(fa);

    // Unsaved annotations follow a move.
    var b = try Book.acquire(fa, &err);
    _ = try b.store.add(highlight(10));
    b.release();
    const b_path = c.g_build_filename(tmp, "moved.pdf", @as(?*anyopaque, null));
    defer c.g_free(b_path);
    const fb = c.g_file_new_for_path(b_path).?;
    defer c.g_object_unref(fb);
    try testing.expect(c.g_file_move(fa, fb, c.G_FILE_COPY_NONE, null, null, null, &err) != 0);
    b = try Book.acquire(fb, &err);
    try testing.expectEqual(@as(usize, 1), b.store.items.items.len);
    try testing.expect(b.store.dirty);
    try testing.expect(b.notice == null);

    // Saving into the PDF renames the sidecar after the new contents.
    const before = b.key;
    _ = try b.write(null, &err);
    try testing.expect(!std.mem.eql(u8, &before, &b.key));
    try testing.expect(!sidecarExists(before));
    try testing.expect(sidecarExists(b.key));
    b.release();
    b = try Book.acquire(fb, &err);
    try testing.expectEqual(@as(usize, 1), b.store.items.items.len);
    try testing.expect(!b.store.dirty);

    // Unsaved annotations survive a change to the file on disk.
    _ = try b.store.add(highlight(40));
    const saved = b.key;
    b.release();
    const os = c.g_file_append_to(fb, c.G_FILE_CREATE_NONE, null, &err) orelse return error.TestUnexpectedResult;
    const extra = "\n% changed\n";
    _ = c.g_output_stream_write_all(@ptrCast(os), extra, extra.len, null, null, null);
    _ = c.g_output_stream_close(@ptrCast(os), null, null);
    c.g_object_unref(os);
    b = try Book.acquire(fb, &err);
    try testing.expectEqual(@as(usize, 2), b.store.items.items.len);
    try testing.expect(b.notice != null);
    const changed = b.key;
    try testing.expect(!std.mem.eql(u8, &saved, &changed));
    b.release();
    try testing.expect(!sidecarExists(saved));
    try testing.expect(sidecarExists(changed));

    // A sidecar named after the path by an older Folio is picked up and renamed.
    b = try Book.acquire(fb, &err);
    const path_key = b.path_key;
    b.release();
    const new_name = sidecarPath(changed);
    defer c.g_free(new_name);
    const old_name = sidecarPath(path_key);
    defer c.g_free(old_name);
    try testing.expect(c.g_rename(new_name, old_name) == 0);
    b = try Book.acquire(fb, &err);
    try testing.expectEqual(@as(usize, 2), b.store.items.items.len);
    b.release();
    try testing.expect(sidecarExists(changed));
    try testing.expect(!sidecarExists(path_key));
}
