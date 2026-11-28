//! A document with its outline and annotations, shared by every pane
//! that shows it.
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

    fn sidecarPath(self: *Book) [*c]u8 {
        const sum = c.g_compute_checksum_for_string(c.G_CHECKSUM_SHA256, self.uri, -1);
        defer c.g_free(sum);
        var buf: [96]u8 = undefined;
        const name = gtk.printZ(&buf, "{s}.json", .{gtk.cstr(sum)});
        return c.g_build_filename(c.g_get_user_state_dir(), "folio", "annotations", name.ptr, @as(?*anyopaque, null));
    }

    /// Load annotations from the sidecar file, or from the PDF when the
    /// sidecar is missing or belongs to an older version of the file.
    fn loadAnnots(self: *Book) void {
        self.fp = self.doc.fingerprint();
        self.store.clear();
        defer self.saved_version = self.store.version;
        const path = self.sidecarPath();
        defer c.g_free(path);
        var contents: [*c]u8 = null;
        var len: c.gsize = 0;
        if (c.g_file_get_contents(path, &contents, &len, null) != 0) {
            defer c.g_free(contents);
            if (annotations.fromJson(gpa, contents[0..@intCast(len)])) |loaded| {
                const same = loaded.pdf.size == self.fp.size and loaded.pdf.mtime == self.fp.mtime;
                if (same or loaded.dirty) {
                    if (!same) self.notice = "The PDF changed on disk; showing Folio\u{2019}s unsaved annotations";
                    self.store.adopt(loaded.items, loaded.dirty) catch {};
                    gpa.free(loaded.items);
                    return;
                }
                loaded.deinit(gpa);
            } else |_| self.notice = "Could not read the saved annotations";
        }
        var list: std.ArrayList(annotations.Annot) = .empty;
        defer list.deinit(gpa);
        self.doc.importAnnots(gpa, &list) catch {};
        self.store.adopt(list.items, false) catch {};
    }

    /// Write the store to the sidecar file if it changed.
    pub fn save(self: *Book) void {
        if (self.save_timeout != 0) _ = c.g_source_remove(self.save_timeout);
        self.save_timeout = 0;
        if (self.store.version == self.saved_version) return;
        const path = self.sidecarPath();
        defer c.g_free(path);
        if (self.store.items.items.len == 0 and !self.store.dirty) {
            const file = c.g_file_new_for_path(path);
            defer c.g_object_unref(file);
            _ = c.g_file_delete(file, null, null);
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
        self.save();
        return .{ .in_place = true, .fonts = fonts };
    }
};
