//! Background page rendering. Each document gets a worker thread with
//! its own copy of the document, so pages render while the interface keeps
//! running. Finished pages come back to the main thread as GdkTextures.
const std = @import("std");
const c = @import("c");
const layout = @import("layout.zig");
const document = @import("document.zig");
const djvu = @import("djvu.zig");

const gpa = std.heap.c_allocator;

pub const Done = *const fn (?*anyopaque, *Job, ?*c.GdkTexture) void;

/// One page to render. The requester keeps the pointer until done is
/// called, or until it calls cancel(); after that the job is not its own.
pub const Job = struct {
    renderer: *Renderer,
    page: usize,
    /// Device pixels per point.
    px: f64,
    /// Lower runs first.
    priority: i32,
    seq: u64,
    ctx: ?*anyopaque,
    done: Done,
    cancelled: std.atomic.Value(bool) = .init(false),
    surface: ?*c.cairo_surface_t = null,
};

/// Drop a job. Its done callback will not run.
pub fn cancel(job: *Job) void {
    job.cancelled.store(true, .release);
}

pub const Renderer = struct {
    file: *c.GFile,
    sizes: []const layout.Size,
    pool: *c.GThreadPool,
    seq: u64 = 0,
    closing: std.atomic.Value(bool) = .init(false),
    kind: document.Kind,
    /// Used by the worker only.
    doc: ?*c.PopplerDocument = null,
    djvu_doc: ?djvu.Doc = null,
    open_failed: bool = false,

    /// sizes must outlive the renderer.
    pub fn create(file: *c.GFile, kind: document.Kind, sizes: []const layout.Size) !*Renderer {
        const self = try gpa.create(Renderer);
        errdefer gpa.destroy(self);
        // One thread: a document must not be used concurrently.
        const pool = c.g_thread_pool_new(&work, null, 1, 0, null) orelse return error.ThreadFailed;
        c.g_thread_pool_set_sort_function(pool, &compare, null);
        self.* = .{ .file = @ptrCast(c.g_object_ref(file)), .kind = kind, .sizes = sizes, .pool = pool };
        return self;
    }

    /// Wait for the page being rendered; queued jobs are dropped.
    pub fn destroy(self: *Renderer) void {
        self.closing.store(true, .release);
        c.g_thread_pool_free(self.pool, 0, 1);
        if (self.doc) |d| c.g_object_unref(d);
        if (self.djvu_doc) |d| d.deinit();
        c.g_object_unref(self.file);
        gpa.destroy(self);
    }

    /// Queue page i at px device pixels per point. Returns null when the
    /// job could not be queued.
    pub fn request(self: *Renderer, page: usize, px: f64, priority: i32, ctx: ?*anyopaque, done: Done) ?*Job {
        if (page >= self.sizes.len) return null;
        const job = gpa.create(Job) catch return null;
        self.seq += 1;
        job.* = .{
            .renderer = self,
            .page = page,
            .px = px,
            .priority = priority,
            .seq = self.seq,
            .ctx = ctx,
            .done = done,
        };
        if (c.g_thread_pool_push(self.pool, job, null) == 0) {
            gpa.destroy(job);
            return null;
        }
        return job;
    }

    fn render(self: *Renderer, job: *Job) ?*c.cairo_surface_t {
        if (self.kind == .djvu) {
            if (self.djvu_doc == null and !self.open_failed) {
                self.djvu_doc = djvu.Doc.open(self.file) catch null;
                self.open_failed = self.djvu_doc == null;
            }
            const d = self.djvu_doc orelse return null;
            return d.renderPage(job.page, self.sizes[job.page], job.px);
        }
        if (self.doc == null and !self.open_failed) {
            self.doc = c.poppler_document_new_from_gfile(self.file, null, null, null);
            self.open_failed = self.doc == null;
        }
        const doc = self.doc orelse return null;
        const page = c.poppler_document_get_page(doc, @intCast(job.page)) orelse return null;
        defer c.g_object_unref(page);
        return document.renderPage(page, self.sizes[job.page], job.px);
    }
};

fn compare(a: c.gconstpointer, b: c.gconstpointer, _: c.gpointer) callconv(.c) c.gint {
    const x: *const Job = @ptrCast(@alignCast(a));
    const y: *const Job = @ptrCast(@alignCast(b));
    if (x.priority != y.priority) return if (x.priority < y.priority) -1 else 1;
    return if (x.seq < y.seq) -1 else if (x.seq > y.seq) 1 else 0;
}

fn work(data: c.gpointer, _: c.gpointer) callconv(.c) void {
    const job: *Job = @ptrCast(@alignCast(data));
    const self = job.renderer;
    if (!job.cancelled.load(.acquire) and !self.closing.load(.acquire)) job.surface = self.render(job);
    _ = c.g_idle_add_full(c.G_PRIORITY_DEFAULT, &deliver, job, null);
}

fn destroySurface(data: c.gpointer) callconv(.c) void {
    c.cairo_surface_destroy(@ptrCast(@alignCast(data)));
}

/// Wrap an image surface in a texture without copying it; takes the
/// surface.
pub fn textureOf(surf: *c.cairo_surface_t) ?*c.GdkTexture {
    const data = c.cairo_image_surface_get_data(surf);
    const w = c.cairo_image_surface_get_width(surf);
    const h = c.cairo_image_surface_get_height(surf);
    const stride = c.cairo_image_surface_get_stride(surf);
    if (data == null or w <= 0 or h <= 0) {
        c.cairo_surface_destroy(surf);
        return null;
    }
    const bytes = c.g_bytes_new_with_free_func(data, @intCast(stride * h), &destroySurface, surf);
    defer c.g_bytes_unref(bytes);
    // Cairo's ARGB32 is GTK's default memory format.
    return c.gdk_memory_texture_new(w, h, c.GDK_MEMORY_DEFAULT, bytes, @intCast(stride));
}

/// On the main thread: hand the page to its requester and free the job.
fn deliver(data: c.gpointer) callconv(.c) c.gboolean {
    const job: *Job = @ptrCast(@alignCast(data));
    defer gpa.destroy(job);
    if (job.cancelled.load(.acquire)) {
        if (job.surface) |s| c.cairo_surface_destroy(s);
        return 0;
    }
    const tex = if (job.surface) |s| textureOf(s) else null;
    defer if (tex) |t| c.g_object_unref(t);
    job.done(job.ctx, job, tex);
    return 0;
}

test "renderer api compiles" {
    std.testing.refAllDecls(Renderer);
}
