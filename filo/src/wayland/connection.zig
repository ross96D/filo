const std = @import("std");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const xdg = wayland.client.xdg;
const ext = wayland.client.ext;
const wp = wayland.client.wp;
const zwlr = wayland.client.zwlr;

const engine = @import("../engine.zig");
const input = @import("../input.zig");
const capture = @import("capture.zig");
const clipboard = @import("clipboard.zig");
const mouse_cursor = @import("../flutter/types/mouse_cursor.zig");
const window = @import("window.zig");
const windowing = @import("../windowing.zig");
const Context = @import("../context.zig").Context;

/// A bound compositor output. The id is the connector name (`DP-1`, ...) when
/// the compositor provides one, so it survives an output being unplugged and
/// plugged back in. `registry_name` is private: it is only the key for
/// `wl_registry.global_remove`.
pub const Output = struct {
    /// Intrusive link in `Connection.outputs`.
    node: std.DoublyLinkedList.Node = .{},
    registry_name: u32,
    proxy: *wl.Output,
    /// Connector name from `wl_output.name`, when available.
    name: ?[:0]u8 = null,
    /// Human-readable description from `wl_output.description`, when available.
    description: ?[:0]u8 = null,
    /// Current mode in physical pixels.
    width: u32 = 0,
    height: u32 = 0,
    /// Integer buffer scale.
    scale: u32 = 1,
    /// Current mode refresh rate in mHz, or zero when unknown.
    refresh_mhz: u32 = 0,

    pub fn fromNode(node: *std.DoublyLinkedList.Node) *Output {
        return @fieldParentPtr("node", node);
    }
};

pub const GlobalType = union(enum) {
    output: u32,
};

/// The registry and everything that is a Wayland global: the display and its
/// registry, the compositor, xdg-shell, the data device manager, the optional
/// protocol managers, and the outputs. This lives outside `Connection`; a
/// `Connection` only references it.
pub const Globals = struct {
    allocator: std.mem.Allocator,
    observer: ?GlobalObserver = null,

    display: *wl.Display,
    registry: *wl.Registry,

    compositor: ?*wl.Compositor = null,
    wm_base: ?*xdg.WmBase = null,
    data_device_manager: ?*wl.DataDeviceManager = null,
    seat_name: ?u32 = null,

    /// The compositor's wlr-layer-shell implementation, if it advertises one.
    layer_shell: ?*zwlr.LayerShellV1 = null,
    /// wl_shm, used for one-shot screencopy buffers.
    shm: ?*wl.Shm = null,
    /// The compositor's wlr-screencopy implementation, if it advertises one.
    screencopy_manager: ?*zwlr.ScreencopyManagerV1 = null,
    /// In-flight one-shot screen captures.
    captures: std.DoublyLinkedList = .{},
    /// The compositor's xdg-activation support, if it advertises the global.
    /// Without it, activation requests fall back to the compositor's policy.
    activation: ?*xdg.ActivationV1 = null,
    /// The compositor's ext-background-effect support, if it advertises the
    /// global. Without it, background effect requests report unsupported.
    background_effect_manager: ?*ext.BackgroundEffectManagerV1 = null,
    /// Whether the compositor currently advertises the blur capability.
    blur_supported: bool = false,
    /// The compositor's cursor-shape-v1 support, if it advertises the global.
    /// Without it the named cursor requests are ignored, but `none` can still
    /// hide the pointer through `wl_pointer.set_cursor`.
    cursor_shape_manager: ?*wp.CursorShapeManagerV1 = null,

    /// Every currently connected output, in insertion order. The display
    /// output drives the display metrics and the frame clock; layer surfaces
    /// can target any of them.
    outputs: std.DoublyLinkedList = .{},
    /// The output currently used for display metrics and the frame clock. Null
    /// before the first output is bound and after the last one is removed.
    display_output: ?*Output = null,
    /// The output's current mode, for `FlutterEngineNotifyDisplayUpdate` and
    /// the frame clock.
    display_width: u32 = 0,
    display_height: u32 = 0,
    refresh_mhz: u32 = 0,
    frame_period_ns: u64 = engine.default_frame_period_ns,
    /// The output-wide integer buffer scale (`ceil` of its fractional scale),
    /// used as a fallback when the compositor does not send a per-surface
    /// `wl_surface.preferred_buffer_scale`. Windows render
    /// `logical * display_scale` pixels in that case.
    display_scale: u32 = 1,
    /// The compositor changed the output scale; the event loop applies it to
    /// every window.
    scale_dirty: bool = false,

    fn addOutput(self: *Globals, registry_name: u32, version: u32) !void {
        const bind_version = @min(version, wl.Output.generated_version);
        const proxy = try self.registry.bind(registry_name, wl.Output, bind_version);
        errdefer if (proxy.getVersion() >= 3) {
            proxy.release();
        } else {
            @as(*wl.Proxy, @ptrCast(proxy)).destroy();
        };

        const output = try self.allocator.create(Output);
        errdefer self.allocator.destroy(output);

        output.* = .{
            .registry_name = registry_name,
            .proxy = proxy,
        };
        proxy.setListener(*Globals, outputListener, self);
        self.outputs.append(&output.node);

        if (self.display_output == null) self.display_output = output;
    }

    fn removeOutput(self: *Globals, registry_name: u32) bool {
        var found: ?*Output = null;
        var it = self.outputs.first;
        while (it) |node| : (it = node.next) {
            const output = Output.fromNode(node);
            if (output.registry_name == registry_name) {
                found = output;
                break;
            }
        }
        const removed = found orelse return false;

        self.outputs.remove(&removed.node);

        if (self.display_output == removed) {
            self.display_output = if (self.outputs.first) |first|
                Output.fromNode(first)
            else
                null;
            self.applyDisplayMetrics();
        }
        self.destroyOutput(removed);
        return true;
    }

    fn destroyOutput(self: *Globals, output: *Output) void {
        // `release` needs version 3; below that the proxy is all there is.
        if (output.proxy.getVersion() >= 3) {
            output.proxy.release();
        } else {
            @as(*wl.Proxy, @ptrCast(output.proxy)).destroy();
        }
        if (output.name) |name| self.allocator.free(name);
        if (output.description) |description| self.allocator.free(description);
        self.allocator.destroy(output);
    }

    /// Recompute the display-wide values from `display_output`.
    fn applyDisplayMetrics(self: *Globals) void {
        const output = self.display_output orelse {
            self.display_width = 0;
            self.display_height = 0;
            self.refresh_mhz = 0;
            self.display_scale = 1;
            self.frame_period_ns = engine.default_frame_period_ns;
            self.scale_dirty = true;
            return;
        };

        self.display_width = output.width;
        self.display_height = output.height;
        self.refresh_mhz = output.refresh_mhz;
        self.display_scale = @max(1, output.scale);
        self.frame_period_ns = if (output.refresh_mhz > 0)
            framePeriodNs(output.refresh_mhz)
        else
            engine.default_frame_period_ns;
        self.scale_dirty = true;
    }

    /// Resolve a stable output id (connector name) to the bound output.
    pub fn outputForId(self: *const Globals, id: u32) ?*Output {
        var it = self.outputs.first;
        while (it) |node| : (it = node.next) {
            const output = Output.fromNode(node);
            if (output.registry_name == id) return output;
        }
        return null;
    }

    /// Resolve a connector name such as `DP-1` to the bound output.
    pub fn outputByName(self: *const Globals, name: []const u8) ?*Output {
        var it = self.outputs.first;
        while (it) |node| : (it = node.next) {
            const output = Output.fromNode(node);
            if (output.name) |output_name| {
                if (std.mem.eql(u8, output_name, name)) return output;
            }
        }
        return null;
    }

    /// Whether a one-shot screencopy can be requested.
    pub fn captureAvailable(self: *const Globals) bool {
        return self.shm != null and self.screencopy_manager != null;
    }

    fn outputForProxy(self: *const Globals, proxy: *wl.Output) ?*Output {
        var it = self.outputs.first;
        while (it) |node| : (it = node.next) {
            const output = Output.fromNode(node);
            if (output.proxy.getId() == proxy.getId()) return output;
        }
        return null;
    }

    /// The logical size of the display output, used as the ceiling for window
    /// sizes. Falls back to a fixed value before the output mode is known.
    pub fn maxContentSize(self: *const Globals) windowing.Size {
        if (self.display_width == 0 or self.display_height == 0) {
            return .{
                .width = window.fallback_max_content_size,
                .height = window.fallback_max_content_size,
            };
        }

        const scale = @max(1, self.display_scale);
        return .{
            .width = @max(1, self.display_width / scale),
            .height = @max(1, self.display_height / scale),
        };
    }

    /// Create a toplevel window on this connection.
    pub fn createWindow(self: *Globals) !*window.Window {
        const surface = try self.compositor.?.createSurface();
        errdefer surface.destroy();
        const xdg_surface = try self.wm_base.?.getXdgSurface(surface);
        errdefer xdg_surface.destroy();
        const toplevel = try xdg_surface.getToplevel();
        errdefer toplevel.destroy();

        return window.Window.create(
            self.allocator,
            surface,
            .{ .toplevel = .{
                .xdg_surface = xdg_surface,
                .toplevel = toplevel,
            } },
            window.default_size,
            self.maxContentSize(),
        );
    }

    /// Everything a layer window needs beyond the surface itself.
    pub const LayerOptions = struct {
        state: windowing.LayerSurface,
        /// Null lets the compositor choose which output to place it on.
        output: ?*wl.Output,
        /// Non-empty NUL-terminated namespace, e.g. "filo-bar".
        namespace: [*:0]const u8,
        /// Requested surface size; zero lets the compositor choose, which is
        /// only valid for dimensions anchored to opposite edges.
        width: u32,
        height: u32,
    };

    /// Create a wlr-layer-shell surface. Fails with `error.LayerShellUnavailable`
    /// when the compositor does not implement `zwlr_layer_shell_v1`.
    pub fn createLayer(self: *Globals, options: LayerOptions) !*window.Window {
        const layer_shell = self.layer_shell orelse return error.LayerShellUnavailable;

        const surface = try self.compositor.?.createSurface();
        errdefer surface.destroy();

        const layer: zwlr.LayerShellV1.Layer = switch (options.state.layer) {
            0 => .background,
            1 => .bottom,
            2 => .top,
            3 => .overlay,
            else => return error.InvalidLayer,
        };

        const layer_surface = try layer_shell.getLayerSurface(
            surface,
            options.output,
            layer,
            options.namespace,
        );
        errdefer layer_surface.destroy();

        // An empty input region makes the surface click-through. A null
        // region (the default) means the whole surface accepts input.
        try self.setSurfaceInputRegion(surface, options.state.accepts_input != 0);

        const max_size = self.maxContentSize();
        const size = windowing.Size{
            .width = if (options.width == 0) 0 else @max(1, @min(options.width, max_size.width)),
            .height = if (options.height == 0) 0 else @max(1, @min(options.height, max_size.height)),
        };
        return window.Window.create(
            self.allocator,
            surface,
            .{ .layer = .{
                .layer_surface = layer_surface,
                .state = options.state,
            } },
            size,
            max_size,
        );
    }

    /// Make a surface's input region empty (click-through) or restore the
    /// default whole-surface region. Applied by the next `wl_surface.commit`.
    pub fn setSurfaceInputRegion(self: *Globals, surface: *wl.Surface, accepts_input: bool) !void {
        if (accepts_input) {
            surface.setInputRegion(null);
            return;
        }
        const region = try self.compositor.?.createRegion();
        defer region.destroy();
        surface.setInputRegion(region);
    }

    /// Whether the compositor advertises ext-background-effect and the blur
    /// capability. This is a snapshot of the latest capabilities event.
    pub fn backgroundEffectAvailable(self: *const Globals) bool {
        return self.background_effect_manager != null and self.blur_supported;
    }

    /// Apply a background effect behind `win`'s surface. The region is in
    /// surface-local coordinates and is clipped by the compositor to the
    /// surface size. The request is double-buffered on the surface, so the
    /// caller commits it.
    ///
    /// Fails with `error.BackgroundEffectUnavailable` when the compositor does
    /// not implement ext-background-effect or does not advertise blur.
    pub fn setWindowBackgroundEffect(
        self: *Globals,
        win: *window.Window,
        effect: windowing.BackgroundEffect,
        region: windowing.Rect,
    ) !void {
        switch (effect) {
            .blur => {},
        }

        if (!self.backgroundEffectAvailable()) return error.BackgroundEffectUnavailable;
        const manager = self.background_effect_manager.?;

        const effect_surface = win.background_effect orelse blk: {
            const created = try manager.getBackgroundEffect(win.surface);
            win.background_effect = created;
            break :blk created;
        };

        // `wl_region` has copy semantics here: the compositor copies it into
        // the pending surface state, so it can be destroyed immediately.
        const wl_region = try self.compositor.?.createRegion();
        defer wl_region.destroy();
        wl_region.add(region.x, region.y, region.width, region.height);
        effect_surface.setBlurRegion(wl_region);
    }

    /// Remove the background effect from `win`'s surface. The request is
    /// double-buffered, so the caller commits it.
    pub fn removeWindowBackgroundEffect(_: *Globals, win: *window.Window) void {
        if (win.background_effect) |effect_surface| effect_surface.setBlurRegion(null);
    }

    fn backgroundEffectListener(
        _: *ext.BackgroundEffectManagerV1,
        event: ext.BackgroundEffectManagerV1.Event,
        self: *Globals,
    ) void {
        switch (event) {
            .capabilities => |caps| self.blur_supported = caps.flags.blur,
        }
    }

    fn outputListener(proxy: *wl.Output, event: wl.Output.Event, self: *Globals) void {
        const output = self.outputForProxy(proxy) orelse return;
        switch (event) {
            .mode => |mode| {
                // Modes that are not current are what the output *could* do.
                if (!mode.flags.current) return;
                if (mode.width <= 0 or mode.height <= 0) return;
                output.width = @intCast(mode.width);
                output.height = @intCast(mode.height);
                output.refresh_mhz = if (mode.refresh > 0) @intCast(mode.refresh) else 0;
                if (output == self.display_output) self.applyDisplayMetrics();
            },
            .scale => |value| {
                // `wl_output.scale` is already the integer scale a client
                // should render at; compositors with fractional scaling send
                // its ceiling (1.5 -> 2) so clients without fractional support
                // can still render sharply.
                if (value.factor <= 0) return;
                output.scale = @intCast(value.factor);
                if (output == self.display_output) self.applyDisplayMetrics();
            },
            .name => |event_name| {
                const name: [:0]const u8 = std.mem.span(event_name.name);
                const new_name = self.allocator.dupeSentinel(u8, name, 0) catch return;
                if (output.name) |old| self.allocator.free(old);
                output.name = new_name;
            },
            .description => |event_description| {
                const description: [:0]const u8 = std.mem.span(event_description.description);
                const owned = self.allocator.dupeSentinel(u8, description, 0) catch return;
                if (output.description) |old| self.allocator.free(old);
                output.description = owned;
            },
            else => {},
        }
        if (self.observer) |obs| {
            obs.notify(obs.ctx, .{ .updated = .{ .output = output.registry_name } });
        }
    }

    fn registryListener(registry: *wl.Registry, event: wl.Registry.Event, self: *Globals) void {
        switch (event) {
            .global => |global| {
                if (std.mem.orderZ(u8, global.interface, wl.Compositor.interface.name) == .eq) {
                    // Version 3 adds `wl_surface.set_buffer_scale`, which is
                    // how the embedder implements HiDPI.
                    const version = @min(global.version, wl.Compositor.generated_version);
                    self.compositor = registry.bind(global.name, wl.Compositor, version) catch return;
                } else if (std.mem.orderZ(u8, global.interface, xdg.WmBase.interface.name) == .eq) {
                    // Bind as high as the compositor advertises (capped by the
                    // generated protocol) so xdg_toplevel.configure_bounds (v4)
                    // and wm_capabilities (v5) are delivered.
                    const version = @min(global.version, xdg.WmBase.generated_version);
                    self.wm_base = registry.bind(global.name, xdg.WmBase, version) catch return;
                } else if (std.mem.orderZ(u8, global.interface, wl.DataDeviceManager.interface.name) == .eq) {
                    self.data_device_manager = registry.bind(global.name, wl.DataDeviceManager, @min(global.version, 3)) catch return;
                } else if (std.mem.orderZ(u8, global.interface, wl.Shm.interface.name) == .eq) {
                    if (self.shm == null) {
                        const version = @min(global.version, wl.Shm.generated_version);
                        self.shm = registry.bind(global.name, wl.Shm, version) catch null;
                    }
                } else if (std.mem.orderZ(u8, global.interface, wl.Seat.interface.name) == .eq) {
                    self.seat_name = global.name;
                } else if (std.mem.orderZ(u8, global.interface, wl.Output.interface.name) == .eq) {
                    self.addOutput(global.name, global.version) catch @panic("TODO: handle OOM");
                } else if (std.mem.orderZ(u8, global.interface, wp.CursorShapeManagerV1.interface.name) == .eq) {
                    if (self.cursor_shape_manager == null) {
                        const version = @min(global.version, wp.CursorShapeManagerV1.generated_version);
                        self.cursor_shape_manager = registry.bind(global.name, wp.CursorShapeManagerV1, version) catch null;
                    }
                } else if (std.mem.orderZ(u8, global.interface, zwlr.LayerShellV1.interface.name) == .eq) {
                    if (self.layer_shell == null) {
                        const version = @min(global.version, zwlr.LayerShellV1.generated_version);
                        self.layer_shell = registry.bind(global.name, zwlr.LayerShellV1, version) catch null;
                    }
                } else if (std.mem.orderZ(u8, global.interface, zwlr.ScreencopyManagerV1.interface.name) == .eq) {
                    if (self.screencopy_manager == null) {
                        const version = @min(global.version, zwlr.ScreencopyManagerV1.generated_version);
                        self.screencopy_manager = registry.bind(
                            global.name,
                            zwlr.ScreencopyManagerV1,
                            version,
                        ) catch null;
                    }
                } else if (std.mem.orderZ(u8, global.interface, xdg.ActivationV1.interface.name) == .eq) {
                    if (self.activation == null) {
                        const version = @min(global.version, xdg.ActivationV1.generated_version);
                        self.activation = registry.bind(global.name, xdg.ActivationV1, version) catch null;
                    }
                } else if (std.mem.orderZ(u8, global.interface, ext.BackgroundEffectManagerV1.interface.name) == .eq) {
                    if (self.background_effect_manager == null) {
                        const version = @min(
                            global.version,
                            ext.BackgroundEffectManagerV1.generated_version,
                        );
                        self.background_effect_manager = registry.bind(
                            global.name,
                            ext.BackgroundEffectManagerV1,
                            version,
                        ) catch null;
                        if (self.background_effect_manager) |manager| {
                            manager.setListener(*Globals, backgroundEffectListener, self);
                        }
                    }
                }

                // TODO notify addition on other interfaces
                if (std.mem.orderZ(u8, global.interface, wl.Output.interface.name) == .eq) {
                    if (self.observer) |obs| {
                        obs.notify(obs.ctx, .{ .added = .{ .output = global.name } });
                    }
                }
            },
            .global_remove => |removed| {
                if (self.removeOutput(removed.name)) {
                    if (self.observer) |obs| {
                        obs.notify(obs.ctx, .{
                            .removed = .{
                                .output = removed.name,
                            },
                        });
                    }
                }
            },
        }
    }

    pub fn connect(allocator: std.mem.Allocator) !*Globals {
        const display = try wl.Display.connect(null);
        errdefer display.disconnect();
        const registry = try display.getRegistry();
        errdefer registry.destroy();

        const self = try allocator.create(Globals);
        self.* = .{
            .allocator = allocator,
            .display = display,
            .registry = registry,
        };
        errdefer {
            self.destroyResources();
            allocator.destroy(self);
        }

        // A proxy can only have one dispatcher. Install it once, on the
        // long-lived Globals that handles both discovery and later hotplug.
        registry.setListener(*Globals, registryListener, self);

        if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

        _ = self.compositor orelse return error.NoCompositor;
        _ = self.wm_base orelse return error.NoXdgWmBase;
        _ = self.data_device_manager orelse return error.NoDataDeviceManager;
        _ = self.seat_name orelse return error.NoSeat;

        // Outputs are bound while the registry events are dispatched; this
        // roundtrip delivers their name/description/mode/scale events.
        if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

        return self;
    }

    pub fn deinit(self: *Globals) void {
        self.destroyResources();
        self.registry.destroy();
        self.display.disconnect();
        self.allocator.destroy(self);
    }

    fn destroyResources(self: *Globals) void {
        capture.cancelAll(self.allocator, &self.captures);
        var it = self.outputs.first;
        while (it) |node| {
            const next = node.next;
            self.destroyOutput(Output.fromNode(node));
            it = next;
        }
        if (self.cursor_shape_manager) |manager| manager.destroy();
        if (self.layer_shell) |ls| {
            // `destroy` needs version 3; below that drop the proxy directly.
            if (ls.getVersion() >= 3) ls.destroy() else @as(*wl.Proxy, @ptrCast(ls)).destroy();
        }
        if (self.screencopy_manager) |manager| manager.destroy();
        if (self.shm) |shm| shm.destroy();
        if (self.activation) |activation| activation.destroy();
        if (self.background_effect_manager) |manager| manager.destroy();
        // `wl_data_device_manager` has no destructor below version 4, which is
        // all we bind, so drop the proxy directly.
        if (self.data_device_manager) |manager| @as(*wl.Proxy, @ptrCast(manager)).destroy();
        if (self.wm_base) |wm_base| wm_base.destroy();
        if (self.compositor) |compositor| compositor.destroy();
    }
};

/// The per-session side of the Wayland connection: the seat and its input
/// devices, the clipboard, and the connections to `Globals`. A `Connection`
/// does not own the registry or any global object; `Globals` does.
pub const Connection = struct {
    allocator: std.mem.Allocator,
    globals: *Globals,

    seat: ?*wl.Seat = null,
    pointer: ?*wl.Pointer = null,
    keyboard: ?*wl.Keyboard = null,
    cursor_shape_device: ?*wp.CursorShapeDeviceV1 = null,
    /// The last `wl_pointer.enter` serial: the only serial `set_shape` accepts.
    pointer_enter_serial: ?u32 = null,
    /// The most recent input serial. `xdg_popup.grab` needs one from the input
    /// event that opened the popup.
    last_serial: ?u32 = null,
    /// The shape the framework last asked for, re-applied on pointer enter.
    cursor: ?mouse_cursor.Cursor = null,
    cursor_shape_warned: bool = false,
    /// The engine-facing input and clipboard handlers, wired by `bindSeat`.
    input: ?*input.Input = null,
    clipboard: ?*clipboard.Clipboard = null,

    pub fn initConnection(allocator: std.mem.Allocator, globals: *Globals) !*Connection {
        const self = try allocator.create(Connection);
        self.* = .{
            .allocator = allocator,
            .globals = globals,
        };
        return self;
    }

    pub fn deinit(self: *Connection) void {
        if (self.clipboard) |clip| clip.deinit();
        if (self.cursor_shape_device) |device| device.destroy();
        if (self.keyboard) |k| k.destroy();
        if (self.pointer) |p| p.destroy();
        if (self.seat) |s| s.destroy();
        self.allocator.destroy(self);
    }

    /// The fd the event loop watches for compositor events.
    pub fn getFd(self: *const Connection) std.posix.fd_t {
        return self.globals.display.getFd();
    }

    /// Read and dispatch one batch of compositor events. Called by the event
    /// loop when the fd is readable, so the wait inside does not block.
    pub fn dispatch(self: *Connection) !void {
        if (self.globals.display.prepareRead()) {
            const err = self.globals.display.readEvents();
            if (err != .SUCCESS and err != .AGAIN) return error.DispatchFailed;
        }
        if (self.globals.display.dispatchPending() != .SUCCESS) return error.DispatchFailed;
    }

    /// Send any requests queued by the last dispatch.
    pub fn flush(self: *Connection) void {
        _ = self.globals.display.flush();
    }

    pub fn roundtrip(self: *Connection) !void {
        if (self.globals.display.roundtrip() != .SUCCESS) return error.RoundtripFailed;
    }

    /// Whether an explicit popup grab can be sent right now: there must be a
    /// seat and a recent input serial from the action that opened the popup.
    pub fn canGrab(self: *const Connection) bool {
        return self.seat != null and self.last_serial != null;
    }

    /// Create a popup attached to `parent` and positioned by `positioner`. The
    /// positioner is only needed for this call; the caller may destroy it once
    /// this returns.
    pub fn createPopup(
        self: *Connection,
        parent: *window.Window,
        positioner: *xdg.Positioner,
        grab: bool,
    ) !*window.Window {
        const surface = try self.globals.compositor.?.createSurface();
        errdefer surface.destroy();
        const xdg_surface = try self.globals.wm_base.?.getXdgSurface(surface);
        errdefer xdg_surface.destroy();
        const parent_xdg_surface: ?*xdg.Surface = switch (parent.role) {
            .toplevel => |toplevel| toplevel.xdg_surface,
            .popup => |popup| popup.xdg_surface,
            .layer => null,
        };
        const popup = try xdg_surface.getPopup(parent_xdg_surface, positioner);
        errdefer popup.destroy();

        // A layer surface is not an xdg_surface, so its popups are attached
        // through zwlr_layer_surface_v1.get_popup instead.
        switch (parent.role) {
            .layer => |layer| layer.layer_surface.getPopup(popup),
            .toplevel, .popup => {},
        }

        if (grab) {
            if (self.seat) |seat| {
                if (self.last_serial) |serial| popup.grab(seat, serial);
            }
        }

        return window.Window.create(
            self.allocator,
            surface,
            .{ .popup = .{
                .xdg_surface = xdg_surface,
                .popup = popup,
            } },
            window.default_size,
            self.globals.maxContentSize(),
        );
    }

    /// Block until the compositor has sent the initial configure and the
    /// output's mode has been reported, so the surface is ready for buffers and
    /// the engine can be told the display it draws on.
    pub fn waitReady(self: *Connection, win: *window.Window) !void {
        while (!win.configured) try self.roundtrip();
        // The output's mode arrives in response to the bind, which happened
        // before this; one more roundtrip makes sure it has been dispatched.
        if (self.globals.refresh_mhz == 0) try self.roundtrip();
        // Apply the buffer scale the compositor reported. The per-surface
        // preferred scale is authoritative; fall back to the output scale for
        // compositors older than core Wayland 6.
        if (!win.scale_from_compositor) win.setPixelRatio(@floatFromInt(self.globals.display_scale));
        win.scale_dirty = false;
        // The caller creates the swapchain and sends the initial window metrics
        // from `width`/`height` right after this, so a configure that arrived
        // while we waited is already accounted for.
        win.resized = false;
    }

    /// Bind the seat and its keyboard/pointer/clipboard, and give them the
    /// engine-facing input handler.
    pub fn bindSeat(self: *Connection, ctx: *Context, inp: *input.Input) !void {
        self.input = inp;
        self.seat = try self.globals.registry.bind(self.globals.seat_name.?, wl.Seat, 8);
        self.seat.?.setListener(*Connection, seatListener, self);
        try self.roundtrip();

        self.clipboard = try clipboard.Clipboard.init(ctx, self.seat.?);
    }

    /// Show the cursor the framework last asked for. Call on the Wayland thread.
    pub fn setCursor(self: *Connection, cursor: mouse_cursor.Cursor) void {
        self.cursor = cursor;
        self.applyCursor();
    }

    fn applyCursor(self: *Connection) void {
        // `set_shape` and `set_cursor` only accept a serial from the latest
        // pointer enter. Requests that arrive while the pointer is elsewhere
        // stay stored and are applied on the next enter.
        const serial = self.pointer_enter_serial orelse return;
        const pointer = self.pointer orelse return;
        const cursor = self.cursor orelse return;

        switch (cursor) {
            .hidden => pointer.setCursor(serial, null, 0, 0),
            .shape => |shape| {
                const device = self.cursor_shape_device orelse {
                    if (!self.cursor_shape_warned) {
                        std.debug.print("filo: compositor has no wp_cursor_shape_manager_v1; ignoring cursor changes\n", .{});
                        self.cursor_shape_warned = true;
                    }
                    return;
                };
                device.setShape(serial, protocolShape(shape));
            },
        }
    }

    fn seatListener(seat: *wl.Seat, event: wl.Seat.Event, self: *Connection) void {
        switch (event) {
            .capabilities => |caps| {
                if (caps.capabilities.pointer and self.pointer == null) {
                    const pointer = seat.getPointer() catch return;
                    self.pointer = pointer;
                    pointer.setListener(*Connection, pointerListener, self);
                    if (self.globals.cursor_shape_manager) |manager| {
                        self.cursor_shape_device = manager.getPointer(pointer) catch null;
                    }
                }
                if (caps.capabilities.keyboard and self.keyboard == null) {
                    const keyboard = seat.getKeyboard() catch return;
                    self.keyboard = keyboard;
                    keyboard.setListener(*Connection, keyboardListener, self);
                }
            },
            .name => {},
        }
    }

    fn pointerListener(_: *wl.Pointer, event: wl.Pointer.Event, self: *Connection) void {
        const inp = self.input orelse return;
        switch (event) {
            .enter => |e| {
                if (self.clipboard) |clip| clip.updateSerial(e.serial);
                self.pointer_enter_serial = e.serial;
                self.last_serial = e.serial;
                self.applyCursor();
                inp.pointerEnter(e.surface, e.surface_x.toDouble(), e.surface_y.toDouble());
            },
            .leave => {
                self.pointer_enter_serial = null;
                inp.pointerLeave();
            },
            .motion => |m| {
                inp.pointerMotion(m.surface_x.toDouble(), m.surface_y.toDouble(), m.time);
            },
            .button => |b| {
                if (self.clipboard) |clip| clip.updateSerial(b.serial);
                self.last_serial = b.serial;
                inp.pointerButton(b.button, b.state == .pressed, b.time);
            },
            .axis => |a| {
                inp.pointerAxis(a.axis == .vertical_scroll, a.value.toDouble(), a.time);
            },
            else => {},
        }
    }

    fn keyboardListener(_: *wl.Keyboard, event: wl.Keyboard.Event, self: *Connection) void {
        const inp = self.input orelse return;
        switch (event) {
            .keymap => |km| {
                if (km.format != .xkb_v1) return;
                defer _ = std.os.linux.close(km.fd);
                const mapped = std.posix.mmap(
                    null,
                    km.size,
                    .{ .READ = true },
                    .{ .TYPE = .PRIVATE },
                    km.fd,
                    0,
                ) catch return;
                defer std.posix.munmap(mapped);
                inp.setKeymapFromBuffer(mapped);
            },
            .enter => |e| {
                // `set_selection` is only accepted with a serial from a recent
                // seat event, and gaining focus is one.
                if (self.clipboard) |clip| clip.updateSerial(e.serial);
                self.last_serial = e.serial;
                inp.keyboardEnter(e.surface);
            },
            .leave => {
                inp.keyboardLeave();
            },
            .key => |k| {
                if (self.clipboard) |clip| clip.updateSerial(k.serial);
                self.last_serial = k.serial;
                inp.handleKey(k.key + 8, if (k.state == .pressed) .down else .up, k.time, false);
            },
            .repeat_info => |info| {
                inp.setKeyRepeat(info.rate, info.delay);
            },
            .modifiers => |m| {
                inp.updateModifiers(m.mods_depressed, m.mods_latched, m.mods_locked, m.group);
            },
        }
    }
};

/// The cursor-shape-v1 shape for a framework cursor shape. The enums have the
/// same names; this switch keeps the dependency explicit and compiler-checked.
fn protocolShape(shape: mouse_cursor.Cursor.Shape) wp.CursorShapeDeviceV1.Shape {
    return switch (shape) {
        .default => .default,
        .context_menu => .context_menu,
        .help => .help,
        .pointer => .pointer,
        .progress => .progress,
        .wait => .wait,
        .cell => .cell,
        .crosshair => .crosshair,
        .text => .text,
        .vertical_text => .vertical_text,
        .alias => .alias,
        .copy => .copy,
        .move => .move,
        .no_drop => .no_drop,
        .not_allowed => .not_allowed,
        .grab => .grab,
        .grabbing => .grabbing,
        .e_resize => .e_resize,
        .n_resize => .n_resize,
        .ne_resize => .ne_resize,
        .nw_resize => .nw_resize,
        .s_resize => .s_resize,
        .se_resize => .se_resize,
        .sw_resize => .sw_resize,
        .w_resize => .w_resize,
        .ew_resize => .ew_resize,
        .ns_resize => .ns_resize,
        .nesw_resize => .nesw_resize,
        .nwse_resize => .nwse_resize,
        .col_resize => .col_resize,
        .row_resize => .row_resize,
        .all_scroll => .all_scroll,
        .zoom_in => .zoom_in,
        .zoom_out => .zoom_out,
    };
}

pub const GlobalEvent = union(enum) {
    added: GlobalType,
    removed: GlobalType,
    updated: GlobalType,
};

pub const GlobalObserver = struct {
    ctx: *anyopaque,
    notify: *const fn (ctx: *anyopaque, event: GlobalEvent) void,
};

/// How long one refresh lasts, from a `wl_output` mode's refresh rate in mHz.
fn framePeriodNs(refresh_mhz: u32) u64 {
    return std.time.ns_per_s * @as(u64, std.time.ms_per_s) / refresh_mhz;
}

test "the refresh period follows the output mode" {
    const testing = std.testing;
    try testing.expectEqual(@as(u64, 6_060_238), framePeriodNs(165_010));
}
