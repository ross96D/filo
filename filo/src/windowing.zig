//! The native side of the `filo_windowing` backend contract.
//!
//! Dart reaches these symbols through `dart:ffi`. The embedder installs a
//! `Host` at startup; the exported functions are thin, C-ABI wrappers around it
//! so the wire structs live in one place and the implementation stays in
//! `app.zig`, where the `App` and its window registry live.
//!
//! The functions must be called from the main (UI) thread. `AddView` is only
//! synchronous on that thread; see `engine.zig`'s task-runner comment.

const std = @import("std");

/// The roles a window can have. The Dart controller types (regular, dialog,
/// tooltip, popup, satellite) all map onto `toplevel` or `popup`; `layer` is the
/// wlr-layer-shell surface used by `FiloLayerWindowController`.
pub const Kind = enum(i32) {
    toplevel = 0,
    popup = 1,
    layer = 2,
};

/// `zwlr_layer_shell_v1.layer`: the z depth of a layer surface.
pub const Layer = enum(i32) {
    background = 0,
    bottom = 1,
    top = 2,
    overlay = 3,
};

/// `zwlr_layer_surface_v1.anchor`, as a bitmask.
pub const LayerAnchor = struct {
    pub const top: u32 = 1 << 0;
    pub const bottom: u32 = 1 << 1;
    pub const left: u32 = 1 << 2;
    pub const right: u32 = 1 << 3;
};

/// `zwlr_layer_surface_v1.keyboard_interactivity`.
pub const LayerKeyboardInteractivity = enum(i32) {
    none = 0,
    exclusive = 1,
    on_demand = 2,
};

/// A background effect the compositor can apply behind a translucent surface.
/// Mirrors `FiloBackgroundEffect` in the Dart package.
pub const BackgroundEffect = enum(i32) {
    blur = 0,
};

/// The wlr-layer-shell properties of a layer window. Everything but the
/// namespace and output can be changed after creation through
/// `filo_window_update_layer_surface`.
pub const LayerSurface = extern struct {
    /// `Layer` value.
    layer: i32,
    /// `LayerAnchor` bitmask.
    anchor: u32,
    /// Positive reserves space, zero avoids other exclusive zones, -1 ignores
    /// them entirely.
    exclusive_zone: i32,
    /// `LayerKeyboardInteractivity` value.
    keyboard_interactivity: i32,
    margin_top: i32,
    margin_right: i32,
    margin_bottom: i32,
    margin_left: i32,
    /// NUL-terminated stable output id (the connector name, e.g. "DP-1"), or
    /// null to let the compositor choose. Only read during the create call:
    /// wlr-layer-shell cannot move an existing surface to another output.
    output: ?[*:0]const u8,
    /// NUL-terminated, nullable. Only read during the create call.
    namespace: ?[*:0]const u8,
    /// Whether the surface receives pointer/touch input. A wallpaper or
    /// overlay that should not intercept the desktop sets this to zero.
    accepts_input: u8,
};

/// Bits in `LayerSurfaceUpdate.fields`. Keep in sync with the Dart package.
pub const LayerSurfaceField = struct {
    pub const layer: u32 = 1 << 0;
    pub const anchor: u32 = 1 << 1;
    pub const exclusive_zone: u32 = 1 << 2;
    pub const keyboard_interactivity: u32 = 1 << 3;
    pub const margin: u32 = 1 << 4;
    pub const accepts_input: u32 = 1 << 5;

    pub const all: u32 = layer | anchor | exclusive_zone |
        keyboard_interactivity | margin | accepts_input;
};

/// A partial update to a layer window's state.
///
/// Only the fields selected by [fields] are read and applied. In particular,
/// the surface input region is only touched when `accepts_input` is selected,
/// so clients that install their own input region can update unrelated
/// properties without clearing it.
pub const LayerSurfaceUpdate = extern struct {
    /// Bitmask of [LayerSurfaceField] values.
    fields: u32,
    /// `Layer` value. Read when the `layer` bit is set.
    layer: i32,
    /// `LayerAnchor` bitmask. Read when the `anchor` bit is set.
    anchor: u32,
    /// Read when the `exclusive_zone` bit is set.
    exclusive_zone: i32,
    /// `LayerKeyboardInteractivity` value. Read when the
    /// `keyboard_interactivity` bit is set.
    keyboard_interactivity: i32,
    /// Read when the `margin` bit is set.
    margin_top: i32,
    margin_right: i32,
    margin_bottom: i32,
    margin_left: i32,
    /// Whether the surface receives pointer/touch input. Read when the
    /// `accepts_input` bit is set.
    accepts_input: u8,
};

/// One compositor output, as reported to Dart. All strings are NUL-terminated
/// and valid only for the duration of the `filo_outputs` call.
pub const OutputInfo = extern struct {
    /// Stable id and connector name ("DP-1", "HDMI-A-1", ...). Always
    /// non-null; the id survives an output being unplugged and plugged back
    /// in.
    id: [*:0]const u8,
    /// Human-readable description, when the compositor provides one.
    description: ?[*:0]const u8,
};

pub const Size = extern struct {
    width: u32,
    height: u32,
};

pub const Offset = extern struct {
    x: i32,
    y: i32,
};

pub const Rect = extern struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
};

/// Mirrors `FiloPositioner` in the Dart package, i.e. `xdg_positioner`.
/// `anchor`/`gravity` use the same numeric values as `xdg_positioner`, and
/// `constraint_adjustment` is its bitmask verbatim.
pub const Positioner = extern struct {
    size: Size,
    anchor_rect: Rect,
    anchor: i32,
    gravity: i32,
    constraint_adjustment: u32,
    offset: Offset,
};

/// One `createWindow` request. All sizes are logical pixels.
pub const WindowRequest = extern struct {
    kind: i32,
    /// Preferred content size. A zero dimension is only meaningful for a layer
    /// axis anchored to both opposite edges; the compositor chooses it then.
    size: Size,
    // 0 / maxInt(i32) mean unbounded.
    min_size: Size,
    max_size: Size,
    resizable: u8,
    /// Derive the window size from the rendered content. Non-resizable windows
    /// keep tracking later content changes; resizable windows only use their
    /// content for the initial size.
    sized_to_content: u8,
    modal: u8,
    decorated: u8,
    /// Request an explicit `xdg_popup.grab` with the last input serial. Ignored
    /// for toplevels and layer surfaces.
    grab: u8,
    /// NUL-terminated, nullable. Copied before the call returns.
    title: ?[*:0]const u8,
    /// -1 means no parent.
    parent_view_id: i64,
    /// Suggested view id (0 = adopt the implicit view if possible).
    preferred_view_id: i64,
    /// Popups/satellites.
    positioner: Positioner,
    /// Layer windows. Ignored for the xdg-shell roles.
    layer_surface: LayerSurface,
};

/// The initial state of a created window, so a controller can be fully built
/// before any event is delivered.
pub const WindowHandle = extern struct {
    view_id: i64,
    /// Logical (surface-local) content size. This is the same coordinate space
    /// as the Dart windowing API and Flutter's logical pixels.
    content_size: Size,
    /// NUL-terminated; valid only for the duration of the create call.
    title: ?[*:0]const u8,
    /// Bitmask of `ToplevelState`; several states can be set at once.
    toplevel_state: u32,
    /// Bitmask of `WmCapabilities`.
    wm_capabilities: u32,
    /// Popups: top-left corner relative to the parent client area.
    offset_from_parent: Offset,
};

/// `xdg_toplevel.state` / `FiloToplevelState` as a bitmask. State value `n`
/// (1-based in the Dart enum) is bit `n - 1`, and several may be set at once.
pub const ToplevelState = struct {
    pub const maximized: u32 = 1 << 0;
    pub const fullscreen: u32 = 1 << 1;
    pub const resizing: u32 = 1 << 2;
    pub const activated: u32 = 1 << 3;
    pub const tiled_left: u32 = 1 << 4;
    pub const tiled_right: u32 = 1 << 5;
    pub const tiled_top: u32 = 1 << 6;
    pub const tiled_bottom: u32 = 1 << 7;
    pub const suspended: u32 = 1 << 8;
    pub const constrained_left: u32 = 1 << 9;
    pub const constrained_right: u32 = 1 << 10;
    pub const constrained_top: u32 = 1 << 11;
    pub const constrained_bottom: u32 = 1 << 12;
};

/// `xdg_toplevel.wm_capabilities` / `FiloToplevelWMCapabilities` as a bitmask.
pub const WmCapabilities = struct {
    pub const window_menu: u32 = 1 << 0;
    pub const maximize: u32 = 1 << 1;
    pub const fullscreen: u32 = 1 << 2;
    pub const minimize: u32 = 1 << 3;
};

pub const ConfigureFn = *const fn (width: i32, height: i32) callconv(.c) void;
pub const StateFn = *const fn (toplevel_state: u32) callconv(.c) void;
pub const CapabilitiesFn = *const fn (wm_capabilities: u32) callconv(.c) void;
pub const TitleFn = *const fn (title: [*:0]const u8) callconv(.c) void;
pub const MovedFn = *const fn (x: i32, y: i32) callconv(.c) void;
pub const NotifyFn = *const fn () callconv(.c) void;

/// Per-window event callbacks. Dart registers `NativeCallable`s for the ones it
/// cares about and must keep them alive until `on_destroy` has been invoked.
pub const WindowCallbacks = extern struct {
    on_configure: ?ConfigureFn,
    on_state: ?StateFn,
    on_capabilities: ?CapabilitiesFn,
    on_title: ?TitleFn,
    on_moved: ?MovedFn,
    on_close: ?NotifyFn,
    on_destroy: ?NotifyFn,

    /// Whether no observer has been registered. Views created by the embedder
    /// itself (the implicit view) have no callbacks; every view a Dart
    /// controller created has all of them.
    pub fn isEmpty(self: WindowCallbacks) bool {
        return self.on_configure == null and
            self.on_state == null and
            self.on_capabilities == null and
            self.on_title == null and
            self.on_moved == null and
            self.on_close == null and
            self.on_destroy == null;
    }
};

pub const empty_callbacks = WindowCallbacks{
    .on_configure = null,
    .on_state = null,
    .on_capabilities = null,
    .on_title = null,
    .on_moved = null,
    .on_close = null,
    .on_destroy = null,
};

pub const Status = enum(i32) { ok = 0, invalid_argument = 1, unknown_view = 2, unsupported = 3, backend_failed = 4 };

/// The embedder's implementation of the ABI. `runtime.zig` fills this in and
/// calls `install` once the `App` exists.
pub const Host = struct {
    ctx: ?*anyopaque,
    vtable: VTable,

    pub const VTable = struct {
        create: *const fn (ctx: ?*anyopaque, request: *WindowRequest, out: *WindowHandle) Status,
        destroy: *const fn (ctx: ?*anyopaque, view_id: i64) void,
        observe: *const fn (ctx: ?*anyopaque, view_id: i64, callbacks: WindowCallbacks) Status,

        set_title: *const fn (ctx: ?*anyopaque, view_id: i64, title: ?[*:0]const u8) Status,
        set_size: *const fn (ctx: ?*anyopaque, view_id: i64, size: Size) Status,
        set_constraints: *const fn (ctx: ?*anyopaque, view_id: i64, min: Size, max: Size) Status,
        activate: *const fn (ctx: ?*anyopaque, view_id: i64) Status,
        set_maximized: *const fn (ctx: ?*anyopaque, view_id: i64, maximized: bool) Status,
        set_minimized: *const fn (ctx: ?*anyopaque, view_id: i64, minimized: bool) Status,
        set_fullscreen: *const fn (ctx: ?*anyopaque, view_id: i64, fullscreen: bool) Status,
        set_parent: *const fn (ctx: ?*anyopaque, view_id: i64, parent_view_id: i64) Status,
        update_position: *const fn (ctx: ?*anyopaque, view_id: i64, anchor: ?*const Rect, positioner: ?*const Positioner) Status,
        update_layer_surface: *const fn (ctx: ?*anyopaque, view_id: i64, update: *const LayerSurfaceUpdate) Status,
        set_background_effect: *const fn (ctx: ?*anyopaque, view_id: i64, effect: BackgroundEffect, region: *const Rect) Status,
        remove_background_effect: *const fn (ctx: ?*anyopaque, view_id: i64) Status,
        background_effect_available: *const fn (ctx: ?*anyopaque) bool,
        list_outputs: *const fn (ctx: ?*anyopaque, out: ?[*]OutputInfo, capacity: u32) u32,

        get_size: *const fn (ctx: ?*anyopaque, view_id: i64, out: *Size) Status,
        get_state: *const fn (ctx: ?*anyopaque, view_id: i64, out: *u32) Status,
        get_capabilities: *const fn (ctx: ?*anyopaque, view_id: i64, out: *u32) Status,
        get_title: *const fn (ctx: ?*anyopaque, view_id: i64, buf: [*]u8, len: u32) Status,
        get_offset: *const fn (ctx: ?*anyopaque, view_id: i64, out: *Offset) Status,
    };

    pub fn create(self: Host, request: *WindowRequest, out: *WindowHandle) Status {
        return self.vtable.create(self.ctx, request, out);
    }

    pub fn destroy(self: Host, view_id: i64) void {
        return self.vtable.destroy(self.ctx, view_id);
    }

    pub fn observe(self: Host, view_id: i64, callbacks: WindowCallbacks) Status {
        return self.vtable.observe(self.ctx, view_id, callbacks);
    }

    pub fn setTitle(self: Host, view_id: i64, title: ?[*:0]const u8) Status {
        return self.vtable.set_title(self.ctx, view_id, title);
    }

    pub fn setSize(self: Host, view_id: i64, size: Size) Status {
        return self.vtable.set_size(self.ctx, view_id, size);
    }

    pub fn setConstraints(self: Host, view_id: i64, min: Size, max: Size) Status {
        return self.vtable.set_constraints(self.ctx, view_id, min, max);
    }

    pub fn activate(self: Host, view_id: i64) Status {
        return self.vtable.activate(self.ctx, view_id);
    }

    pub fn setMaximized(self: Host, view_id: i64, maximized: bool) Status {
        return self.vtable.set_maximized(self.ctx, view_id, maximized);
    }

    pub fn setMinimized(self: Host, view_id: i64, minimized: bool) Status {
        return self.vtable.set_minimized(self.ctx, view_id, minimized);
    }

    pub fn setFullscreen(self: Host, view_id: i64, fullscreen: bool) Status {
        return self.vtable.set_fullscreen(self.ctx, view_id, fullscreen);
    }

    pub fn setParent(self: Host, view_id: i64, parent_view_id: i64) Status {
        return self.vtable.set_parent(self.ctx, view_id, parent_view_id);
    }

    pub fn updatePosition(
        self: Host,
        view_id: i64,
        anchor: ?*const Rect,
        positioner: ?*const Positioner,
    ) Status {
        return self.vtable.update_position(self.ctx, view_id, anchor, positioner);
    }

    pub fn updateLayerSurface(
        self: Host,
        view_id: i64,
        update: *const LayerSurfaceUpdate,
    ) Status {
        return self.vtable.update_layer_surface(self.ctx, view_id, update);
    }

    pub fn setBackgroundEffect(
        self: Host,
        view_id: i64,
        effect: BackgroundEffect,
        region: *const Rect,
    ) Status {
        return self.vtable.set_background_effect(self.ctx, view_id, effect, region);
    }

    pub fn removeBackgroundEffect(self: Host, view_id: i64) Status {
        return self.vtable.remove_background_effect(self.ctx, view_id);
    }

    pub fn backgroundEffectAvailable(self: Host) bool {
        return self.vtable.background_effect_available(self.ctx);
    }

    pub fn listOutputs(self: Host, out: ?[*]OutputInfo, capacity: u32) u32 {
        return self.vtable.list_outputs(self.ctx, out, capacity);
    }

    pub fn getSize(self: Host, view_id: i64, out: *Size) Status {
        return self.vtable.get_size(self.ctx, view_id, out);
    }

    pub fn getState(self: Host, view_id: i64, out: *u32) Status {
        return self.vtable.get_state(self.ctx, view_id, out);
    }

    pub fn getCapabilities(self: Host, view_id: i64, out: *u32) Status {
        return self.vtable.get_capabilities(self.ctx, view_id, out);
    }

    pub fn getTitle(self: Host, view_id: i64, buf: [*]u8, len: u32) Status {
        return self.vtable.get_title(self.ctx, view_id, buf, len);
    }

    pub fn getOffset(self: Host, view_id: i64, out: *Offset) Status {
        return self.vtable.get_offset(self.ctx, view_id, out);
    }
};

var host: Host = undefined;

pub fn install(new_host: Host) void {
    host = new_host;
}

/// Clear the installed host. Called once the engine and views are gone, so a
/// late call cannot reach freed embedder state; the bridge callbacks see a null
/// context and panic rather than following a stale pointer.
pub fn uninstall() void {
    host.ctx = null;
}

//------------------------------------------------------------------------------
// Exported C ABI. These are the symbols Dart looks up on the process image.
//------------------------------------------------------------------------------

pub export fn filo_window_create(request: ?*WindowRequest, out: ?*WindowHandle) i32 {
    const req = request orelse return @backingInt(Status.invalid_argument);
    const handle = out orelse return @backingInt(Status.invalid_argument);
    handle.* = std.mem.zeroes(WindowHandle);
    return @backingInt(host.create(req, handle));
}

pub export fn filo_window_destroy(view_id: i64) i32 {
    host.destroy(view_id);
    return @backingInt(Status.ok);
}

pub export fn filo_window_observe(
    view_id: i64,
    on_configure: ?ConfigureFn,
    on_state: ?StateFn,
    on_capabilities: ?CapabilitiesFn,
    on_title: ?TitleFn,
    on_moved: ?MovedFn,
    on_close: ?NotifyFn,
    on_destroy: ?NotifyFn,
) i32 {
    return @backingInt(host.observe(view_id, .{
        .on_capabilities = on_capabilities,
        .on_close = on_close,
        .on_configure = on_configure,
        .on_destroy = on_destroy,
        .on_moved = on_moved,
        .on_state = on_state,
        .on_title = on_title,
    }));
}

pub export fn filo_window_set_title(view_id: i64, title: ?[*:0]const u8) i32 {
    return @backingInt(host.setTitle(view_id, title));
}

pub export fn filo_window_set_size(view_id: i64, width: i32, height: i32) i32 {
    if (width < 0 or height < 0) return @backingInt(Status.invalid_argument);
    return @backingInt(host.setSize(view_id, .{ .width = @intCast(width), .height = @intCast(height) }));
}

pub export fn filo_window_set_constraints(
    view_id: i64,
    min_width: i32,
    min_height: i32,
    max_width: i32,
    max_height: i32,
) i32 {
    if (min_width < 0 or min_height < 0 or max_width < 0 or max_height < 0) {
        return @backingInt(Status.invalid_argument);
    }
    return @backingInt(host.setConstraints(
        view_id,
        .{ .width = @intCast(min_width), .height = @intCast(min_height) },
        .{ .width = @intCast(max_width), .height = @intCast(max_height) },
    ));
}

pub export fn filo_window_activate(view_id: i64) i32 {
    return @backingInt(host.activate(view_id));
}

pub export fn filo_window_set_maximized(view_id: i64, maximized: u8) i32 {
    return @backingInt(host.setMaximized(view_id, maximized != 0));
}

pub export fn filo_window_set_minimized(view_id: i64, minimized: u8) i32 {
    return @backingInt(host.setMinimized(view_id, minimized != 0));
}

pub export fn filo_window_set_fullscreen(view_id: i64, fullscreen: u8) i32 {
    return @backingInt(host.setFullscreen(view_id, fullscreen != 0));
}

pub export fn filo_window_set_parent(view_id: i64, parent_view_id: i64) i32 {
    return @backingInt(host.setParent(view_id, parent_view_id));
}

pub export fn filo_window_update_position(
    view_id: i64,
    anchor: ?*const Rect,
    positioner: ?*const Positioner,
) i32 {
    return @backingInt(host.updatePosition(view_id, anchor, positioner));
}

pub export fn filo_window_update_layer_surface(
    view_id: i64,
    update: ?*const LayerSurfaceUpdate,
) i32 {
    const value = update orelse return @backingInt(Status.invalid_argument);
    if (value.fields & ~LayerSurfaceField.all != 0) {
        return @backingInt(Status.invalid_argument);
    }
    return @backingInt(host.updateLayerSurface(view_id, value));
}

pub export fn filo_window_set_background_effect(
    view_id: i64,
    effect: i32,
    region: ?*const Rect,
) i32 {
    const value = region orelse return @backingInt(Status.invalid_argument);
    if (value.width <= 0 or value.height <= 0) return @backingInt(Status.invalid_argument);
    const parsed = std.enums.fromInt(BackgroundEffect, effect) orelse
        return @backingInt(Status.invalid_argument);
    return @backingInt(host.setBackgroundEffect(view_id, parsed, value));
}

pub export fn filo_window_remove_background_effect(view_id: i64) i32 {
    return @backingInt(host.removeBackgroundEffect(view_id));
}

pub export fn filo_background_effect_available() u8 {
    return if (host.backgroundEffectAvailable()) 1 else 0;
}

pub export fn filo_outputs(out: ?[*]OutputInfo, capacity: u32) u32 {
    return host.listOutputs(out, capacity);
}

pub export fn filo_window_get_size(view_id: i64, out: ?*Size) i32 {
    const size = out orelse return @backingInt(Status.invalid_argument);
    return @backingInt(host.getSize(view_id, size));
}

pub export fn filo_window_get_state(view_id: i64, out: ?*u32) i32 {
    const state = out orelse return @backingInt(Status.invalid_argument);
    return @backingInt(host.getState(view_id, state));
}

pub export fn filo_window_get_capabilities(view_id: i64, out: ?*u32) i32 {
    const capabilities = out orelse return @backingInt(Status.invalid_argument);
    return @backingInt(host.getCapabilities(view_id, capabilities));
}

pub export fn filo_window_get_title(view_id: i64, buf: ?[*]u8, len: u32) i32 {
    const buffer = buf orelse return @backingInt(Status.invalid_argument);
    return @backingInt(host.getTitle(view_id, buffer, len));
}

pub export fn filo_window_get_offset(view_id: i64, out: ?*Offset) i32 {
    const offset = out orelse return @backingInt(Status.invalid_argument);
    return @backingInt(host.getOffset(view_id, offset));
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

test "the wire structs use C layout" {
    // The handle is the stable part the Dart side mirrors; a field changing
    // place would silently break the bridge.
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(WindowHandle, "view_id"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(WindowHandle, "content_size"));
    try std.testing.expectEqual(@sizeOf(?*const anyopaque), @sizeOf(?[*:0]const u8));
    try std.testing.expect(@sizeOf(WindowRequest) > @sizeOf(WindowHandle));

    // Dart mirrors this struct field for field in `_LayerSurface`.
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(LayerSurface, "layer"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(LayerSurface, "output"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(LayerSurface, "namespace"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(LayerSurface, "accepts_input"));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(LayerSurface));

    // Dart mirrors this struct field for field in `_LayerSurfaceUpdate`.
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(LayerSurfaceUpdate, "fields"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(LayerSurfaceUpdate, "layer"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(LayerSurfaceUpdate, "anchor"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(LayerSurfaceUpdate, "exclusive_zone"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(LayerSurfaceUpdate, "keyboard_interactivity"));
    try std.testing.expectEqual(@as(usize, 20), @offsetOf(LayerSurfaceUpdate, "margin_top"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(LayerSurfaceUpdate, "margin_left"));
    try std.testing.expectEqual(@as(usize, 36), @offsetOf(LayerSurfaceUpdate, "accepts_input"));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(LayerSurfaceUpdate));

    // Dart mirrors this struct field for field in `_OutputInfo`.
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(OutputInfo, "id"));
    try std.testing.expectEqual(
        @sizeOf(?*const anyopaque),
        @offsetOf(OutputInfo, "description"),
    );
    try std.testing.expectEqual(2 * @sizeOf(?*const anyopaque), @sizeOf(OutputInfo));
}

var test_seen: i64 = 0;

fn testCreate(_: ?*anyopaque, _: *const WindowRequest, out: *WindowHandle) Status {
    out.* = std.mem.zeroes(WindowHandle);
    out.view_id = 42;
    out.content_size = .{ .width = 640, .height = 480 };
    test_seen = 42;
    return .ok;
}

fn testDestroy(_: ?*anyopaque, view_id: i64) void {
    test_seen = view_id;
}

fn testObserve(_: ?*anyopaque, _: i64, _: WindowCallbacks) Status {
    return .ok;
}

fn testStatus0(_: ?*anyopaque, _: i64) Status {
    return .unsupported;
}

fn testStatusBool(_: ?*anyopaque, _: i64, _: bool) Status {
    return .unsupported;
}

fn testStatusSize(_: ?*anyopaque, _: i64, _: Size) Status {
    return .unsupported;
}

fn testStatusConstraints(_: ?*anyopaque, _: i64, _: Size, _: Size) Status {
    return .unsupported;
}

fn testStatusParent(_: ?*anyopaque, _: i64, _: i64) Status {
    return .unsupported;
}

fn testUpdatePosition(_: ?*anyopaque, _: i64, _: ?*const Rect, _: ?*const Positioner) Status {
    return .unsupported;
}

var test_layer_update: LayerSurfaceUpdate = std.mem.zeroes(LayerSurfaceUpdate);

fn testUpdateLayerSurface(_: ?*anyopaque, _: i64, update: *const LayerSurfaceUpdate) Status {
    test_layer_update = update.*;
    return .ok;
}

fn testSetBackgroundEffect(_: ?*anyopaque, _: i64, _: BackgroundEffect, _: *const Rect) Status {
    return .ok;
}

fn testRemoveBackgroundEffect(_: ?*anyopaque, _: i64) Status {
    return .ok;
}

fn testBackgroundEffectAvailable(_: ?*anyopaque) bool {
    return true;
}

fn testListOutputs(_: ?*anyopaque, _: ?[*]OutputInfo, _: u32) u32 {
    return 0;
}

fn testStatusTitle(_: ?*anyopaque, _: i64, _: ?[*:0]const u8) Status {
    return .unsupported;
}

fn testGetSize(_: ?*anyopaque, _: i64, _: *Size) Status {
    return .unsupported;
}

fn testGetU32(_: ?*anyopaque, _: i64, _: *u32) Status {
    return .unsupported;
}

fn testGetTitle(_: ?*anyopaque, _: i64, _: [*]u8, _: u32) Status {
    return .unsupported;
}

fn testGetOffset(_: ?*anyopaque, _: i64, _: *Offset) Status {
    return .unsupported;
}

test "the exported entry points forward to the host" {
    const fake = Host{
        .ctx = null,
        .vtable = .{
            .create = testCreate,
            .destroy = testDestroy,
            .observe = testObserve,
            .set_title = testStatusTitle,
            .set_size = testStatusSize,
            .set_constraints = testStatusConstraints,
            .activate = testStatus0,
            .set_maximized = testStatusBool,
            .set_minimized = testStatusBool,
            .set_fullscreen = testStatusBool,
            .set_parent = testStatusParent,
            .update_position = testUpdatePosition,
            .update_layer_surface = testUpdateLayerSurface,
            .set_background_effect = testSetBackgroundEffect,
            .remove_background_effect = testRemoveBackgroundEffect,
            .background_effect_available = testBackgroundEffectAvailable,
            .list_outputs = testListOutputs,
            .get_size = testGetSize,
            .get_state = testGetU32,
            .get_capabilities = testGetU32,
            .get_title = testGetTitle,
            .get_offset = testGetOffset,
        },
    };
    install(fake);

    var request = std.mem.zeroes(WindowRequest);
    var handle = std.mem.zeroes(WindowHandle);
    handle.view_id = 99;
    try std.testing.expectEqual(@as(i32, 0), filo_window_create(&request, &handle));
    try std.testing.expectEqual(@as(i64, 42), handle.view_id);
    try std.testing.expectEqual(@as(u32, 640), handle.content_size.width);

    try std.testing.expectEqual(@as(i32, 0), filo_window_destroy(7));
    try std.testing.expectEqual(@as(i64, 7), test_seen);

    // Layer-surface updates only carry the fields the caller selected.
    var update = std.mem.zeroes(LayerSurfaceUpdate);
    update.fields = LayerSurfaceField.keyboard_interactivity;
    update.keyboard_interactivity = @backingInt(LayerKeyboardInteractivity.exclusive);
    try std.testing.expectEqual(@as(i32, 0), filo_window_update_layer_surface(7, &update));
    try std.testing.expectEqual(LayerSurfaceField.keyboard_interactivity, test_layer_update.fields);
    try std.testing.expectEqual(
        @backingInt(LayerKeyboardInteractivity.exclusive),
        test_layer_update.keyboard_interactivity,
    );
    update.fields = 1 << 31;
    try std.testing.expectEqual(
        @as(i32, @backingInt(Status.invalid_argument)),
        filo_window_update_layer_surface(7, &update),
    );
    try std.testing.expectEqual(
        @as(i32, @backingInt(Status.invalid_argument)),
        filo_window_update_layer_surface(7, null),
    );

    var region = Rect{ .x = 0, .y = 0, .width = 10, .height = 10 };
    try std.testing.expectEqual(
        @as(i32, 0),
        filo_window_set_background_effect(7, @backingInt(BackgroundEffect.blur), &region),
    );
    try std.testing.expectEqual(@as(i32, 0), filo_window_remove_background_effect(7));
    try std.testing.expectEqual(@as(u8, 1), filo_background_effect_available());
    try std.testing.expectEqual(@as(u32, 0), filo_outputs(null, 0));

    // A null or empty region and an unknown effect are rejected before the
    // host is consulted.
    try std.testing.expectEqual(
        @as(i32, @backingInt(Status.invalid_argument)),
        filo_window_set_background_effect(7, @backingInt(BackgroundEffect.blur), null),
    );
    region.width = 0;
    try std.testing.expectEqual(
        @as(i32, @backingInt(Status.invalid_argument)),
        filo_window_set_background_effect(7, @backingInt(BackgroundEffect.blur), &region),
    );
    region.width = 10;
    try std.testing.expectEqual(
        @as(i32, @backingInt(Status.invalid_argument)),
        filo_window_set_background_effect(7, 99, &region),
    );
}
