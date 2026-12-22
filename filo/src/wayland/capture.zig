//! One-shot screen capture through wlr-screencopy.
//!
//! A capture copies one output into a temporary shm buffer and delivers the
//! raw mapping and metadata to a callback on the Wayland event loop. The
//! mapping is only valid for the duration of the callback.

const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;

pub const Frame = struct {
    format: wl.Shm.Format,
    width: u32,
    height: u32,
    stride: u32,
    y_invert: bool,
    /// Raw wl_shm mapping, `stride * height` bytes in the native-endian
    /// `format` layout. Valid only during the callback that receives it.
    pixels: []const u8,
};

pub const Failure = enum {
    /// The compositor reported that copying the frame failed.
    failed,
    /// The compositor offered no wl_shm buffer (for example dmabuf-only).
    no_shm_buffer,
    /// The compositor offered buffer dimensions we cannot represent.
    invalid_buffer,
    /// A shm file, mapping, or output buffer could not be allocated.
    out_of_memory,
};

pub const Result = union(enum) {
    frame: Frame,
    failed: Failure,
};

pub const Callback = *const fn (ctx: ?*anyopaque, result: Result) void;

pub const StartOptions = struct {
    shm: *wl.Shm,
    manager: *zwlr.ScreencopyManagerV1,
    output: *wl.Output,
    overlay_cursor: bool = false,
    ctx: ?*anyopaque,
    callback: Callback,
};

/// Request a single frame from `options.output`. The result is delivered
/// asynchronously from the Wayland event loop.
pub fn start(
    allocator: std.mem.Allocator,
    captures: *std.DoublyLinkedList,
    options: StartOptions,
) !void {
    const capture = try allocator.create(Capture);
    errdefer allocator.destroy(capture);

    const frame = try options.manager.captureOutput(
        @intFromBool(options.overlay_cursor),
        options.output,
    );
    errdefer frame.destroy();

    capture.* = .{
        .allocator = allocator,
        .list = captures,
        .frame = frame,
        .shm = options.shm,
        .ctx = options.ctx,
        .callback = options.callback,
    };
    captures.append(&capture.node);
    frame.setListener(*Capture, frameListener, capture);
}

/// Destroy every in-flight capture without invoking its callback.
pub fn cancelAll(allocator: std.mem.Allocator, captures: *std.DoublyLinkedList) void {
    while (captures.first) |node| {
        const capture: *Capture = @fieldParentPtr("node", node);
        capture.release();
        allocator.destroy(capture);
    }
}

const Capture = struct {
    node: std.DoublyLinkedList.Node = .{},
    allocator: std.mem.Allocator,
    list: *std.DoublyLinkedList,
    frame: *zwlr.ScreencopyFrameV1,
    shm: *wl.Shm,
    ctx: ?*anyopaque,
    callback: Callback,

    pool: ?*wl.ShmPool = null,
    buffer: ?*wl.Buffer = null,
    fd: ?std.posix.fd_t = null,
    mapping: ?[]align(std.heap.page_size_min) u8 = null,
    format: wl.Shm.Format = .argb8888,
    width: u32 = 0,
    height: u32 = 0,
    stride: u32 = 0,
    has_buffer_params: bool = false,
    copy_sent: bool = false,
    y_invert: bool = false,

    fn detach(self: *Capture) void {
        self.list.remove(&self.node);
        self.frame.destroy();
    }

    fn release(self: *Capture) void {
        self.detach();
        self.releaseBuffer();
    }

    fn releaseBuffer(self: *Capture) void {
        if (self.buffer) |buffer| buffer.destroy();
        if (self.pool) |pool| pool.destroy();
        if (self.mapping) |mapping| std.posix.munmap(mapping);
        if (self.fd) |fd| _ = std.os.linux.close(fd);
        self.buffer = null;
        self.pool = null;
        self.mapping = null;
        self.fd = null;
    }

    fn deliver(self: *Capture, result: Result) void {
        const allocator = self.allocator;
        const ctx = self.ctx;
        const callback = self.callback;
        self.detach();
        callback(ctx, result);
        self.releaseBuffer();
        allocator.destroy(self);
    }

    fn fail(self: *Capture, reason: Failure) void {
        self.deliver(.{ .failed = reason });
    }

    fn onBuffer(
        self: *Capture,
        format: wl.Shm.Format,
        width: u32,
        height: u32,
        stride: u32,
    ) void {
        if (self.has_buffer_params) return;

        const size = @as(u64, stride) * height;
        if (width == 0 or height == 0 or stride == 0 or
            size > std.math.maxInt(i32) or
            width > std.math.maxInt(i32) or
            height > std.math.maxInt(i32) or
            stride > std.math.maxInt(i32))
        {
            self.fail(.invalid_buffer);
            return;
        }

        const size_usize: usize = @intCast(size);
        const fd = std.posix.memfd_create("filo-capture", 0) catch {
            self.fail(.out_of_memory);
            return;
        };
        if (std.posix.errno(std.posix.system.ftruncate(fd, @intCast(size_usize))) != .SUCCESS) {
            _ = std.os.linux.close(fd);
            self.fail(.out_of_memory);
            return;
        }
        const mapping = std.posix.mmap(
            null,
            size_usize,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        ) catch {
            _ = std.os.linux.close(fd);
            self.fail(.out_of_memory);
            return;
        };

        const pool = self.shm.createPool(fd, @intCast(size_usize)) catch {
            std.posix.munmap(mapping);
            _ = std.os.linux.close(fd);
            self.fail(.out_of_memory);
            return;
        };
        const buffer = pool.createBuffer(
            0,
            @intCast(width),
            @intCast(height),
            @intCast(stride),
            format,
        ) catch {
            pool.destroy();
            std.posix.munmap(mapping);
            _ = std.os.linux.close(fd);
            self.fail(.out_of_memory);
            return;
        };

        self.format = format;
        self.width = width;
        self.height = height;
        self.stride = stride;
        self.fd = fd;
        self.mapping = mapping;
        self.pool = pool;
        self.buffer = buffer;
        self.has_buffer_params = true;

        // Before version 3 there is no buffer_done event; the client sends
        // copy as soon as it has chosen a shm format.
        if (self.frame.getVersion() < 3) self.sendCopy();
    }

    fn onBufferDone(self: *Capture) void {
        if (!self.has_buffer_params) {
            self.fail(.no_shm_buffer);
            return;
        }
        self.sendCopy();
    }

    fn sendCopy(self: *Capture) void {
        if (self.copy_sent) return;
        const buffer = self.buffer orelse {
            self.fail(.no_shm_buffer);
            return;
        };
        self.copy_sent = true;
        self.frame.copy(buffer);
    }

    fn onReady(self: *Capture) void {
        const mapping = self.mapping orelse {
            self.fail(.invalid_buffer);
            return;
        };
        self.deliver(.{ .frame = .{
            .format = self.format,
            .width = self.width,
            .height = self.height,
            .stride = self.stride,
            .y_invert = self.y_invert,
            .pixels = mapping,
        } });
    }
};

fn frameListener(
    _: *zwlr.ScreencopyFrameV1,
    event: zwlr.ScreencopyFrameV1.Event,
    self: *Capture,
) void {
    switch (event) {
        .buffer => |buffer| self.onBuffer(
            buffer.format,
            buffer.width,
            buffer.height,
            buffer.stride,
        ),
        .buffer_done => self.onBufferDone(),
        .flags => |flags| self.y_invert = flags.flags.y_invert,
        .ready => self.onReady(),
        .failed => self.fail(.failed),
        .damage, .linux_dmabuf => {},
    }
}
