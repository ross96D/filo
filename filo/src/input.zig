const std = @import("std");

const c = @import("flutter");
const xkb = @import("xkb");
const zio = @import("zio");
const ev = zio.ev;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const engine = @import("engine.zig");
const keyboard = @import("flutter/keyboard.zig");
const text_input = @import("flutter/text_input.zig");
const app_mod = @import("app.zig");

const CONTEXT_NO_FLAGS: xkb.enum_xkb_context_flags = @intCast(xkb.XKB_CONTEXT_NO_FLAGS);
const KEYMAP_FORMAT_TEXT_V1: xkb.enum_xkb_keymap_format = @intCast(xkb.XKB_KEYMAP_FORMAT_TEXT_V1);
const KEYMAP_COMPILE_NO_FLAGS: xkb.enum_xkb_keymap_compile_flags = @intCast(xkb.XKB_KEYMAP_COMPILE_NO_FLAGS);
const KEY_DOWN: xkb.enum_xkb_key_direction = @intCast(xkb.XKB_KEY_DOWN);
const KEY_UP: xkb.enum_xkb_key_direction = @intCast(xkb.XKB_KEY_UP);
/// 16 because 16 * 4 is 64 which is the size of the cache line
const MAX_PRESSED_KEYS = 16;

/// Build a GDK-style modifier mask from the active XKB modifiers. Flutter's
/// RawKeyEventDataLinux reads this bitmask with GdkModifierType semantics.
fn modifierMask(state: *xkb.xkb_state) u32 {
    const effective: xkb.enum_xkb_state_component = @intCast(xkb.XKB_STATE_MODS_EFFECTIVE);
    var mask: u32 = 0;
    if (xkb.xkb_state_mod_name_is_active(state, "Shift", effective) != 0) mask |= 1 << 0;
    if (xkb.xkb_state_mod_name_is_active(state, "Lock", effective) != 0) mask |= 1 << 1;
    if (xkb.xkb_state_mod_name_is_active(state, "Control", effective) != 0) mask |= 1 << 2;
    if (xkb.xkb_state_mod_name_is_active(state, "Mod1", effective) != 0) mask |= 1 << 3;
    if (xkb.xkb_state_mod_name_is_active(state, "Mod2", effective) != 0) mask |= 1 << 4;
    if (xkb.xkb_state_mod_name_is_active(state, "Mod4", effective) != 0) mask |= 1 << 26;
    return mask;
}

pub const Input = struct {
    eng: *engine.Engine,
    text_input: *text_input.TextInput,
    xkb_ctx: ?*xkb.xkb_context,
    keymap: ?*xkb.xkb_keymap,
    state: ?*xkb.xkb_state,
    mouse_x: f64,
    mouse_y: f64,
    buttons: i64,
    device: i32,
    /// The view the pointer is currently over. Pointer events carry it, while
    /// the engine routes keyboard events to whichever view it considers focused.
    pointer_view: engine.ViewId,
    /// The view that last received platform keyboard focus, if any.
    focused_view: ?engine.ViewId,
    resolve_ctx: ?*anyopaque = null,
    resolve_fn: ?*const fn (?*anyopaque, *wl.Surface) ?*app_mod.View = null,
    /// The surface the pointer is over, so each event can ask its view for the
    /// buffer scale. Wayland positions are surface-local/logical; the Flutter
    /// embedder expects physical pixels.
    pointer_surface: ?*wl.Surface = null,
    resolve_ratio_ctx: ?*anyopaque = null,
    resolve_ratio_fn: ?*const fn (?*anyopaque, *wl.Surface) f64 = null,

    loop: ?*ev.Loop = null,
    repeat_rate: u32 = 0,
    repeat_delay_ms: u32 = 0,
    repeat_keycode: ?u32 = null,
    repeat_plain_keysym: u32 = 0,
    repeat_plain_codepoint: u32 = 0,
    repeat_base_time_ms: u32 = 0,
    repeat_timer_started_ms: u64 = 0,
    repeat_timer_armed: bool = false,
    repeat_started: bool = false,
    timer: ev.Timer = .init(.none),

    /// XKB keycodes currently held down. Wayland does not send key-ups for keys
    /// still held when the keyboard leaves a surface, so these are released
    /// synthetically on focus loss.
    pressed_keys: [MAX_PRESSED_KEYS]u32 = undefined,
    pressed_key_count: usize = 0,
    last_key_time_ms: u32 = 0,

    pub fn init(eng: *engine.Engine, ti: *text_input.TextInput) !Input {
        const ctx = xkb.xkb_context_new(CONTEXT_NO_FLAGS) orelse return error.XkbContextFailed;
        return .{
            .eng = eng,
            .text_input = ti,
            .xkb_ctx = ctx,
            .keymap = null,
            .state = null,
            .mouse_x = 0,
            .mouse_y = 0,
            .buttons = 0,
            .device = 0,
            .pointer_view = 0,
            .focused_view = null,
        };
    }

    /// Give the input handler the window registry's surface → view lookup. The
    /// connection owns the seat listeners; this is how it finds the view a
    /// surface belongs to.
    pub fn setViewResolver(
        self: *Input,
        ctx: ?*anyopaque,
        resolve: *const fn (?*anyopaque, *wl.Surface) ?*app_mod.View,
    ) void {
        self.resolve_ctx = ctx;
        self.resolve_fn = resolve;
    }

    /// Give the input handler a way to read a view's buffer scale. Pointer
    /// coordinates are physical in the embedder ABI.
    pub fn setScaleResolver(
        self: *Input,
        ctx: ?*anyopaque,
        resolve: *const fn (?*anyopaque, *wl.Surface) f64,
    ) void {
        self.resolve_ratio_ctx = ctx;
        self.resolve_ratio_fn = resolve;
    }

    /// Give the input handler the loop that drives key repeat. Call once,
    /// after the `Input` has its final address.
    pub fn setLoop(self: *Input, loop: *ev.Loop) void {
        self.loop = loop;
        self.timer.c.userdata = self;
        self.timer.c.callback = onRepeatTimeout;
    }

    fn pointerRatio(self: *const Input) f64 {
        const surface = self.pointer_surface orelse return 1.0;
        const resolve = self.resolve_ratio_fn orelse return 1.0;
        const ratio = resolve(self.resolve_ratio_ctx, surface);
        return if (ratio > 0) ratio else 1.0;
    }

    /// Flutter's pointer converter treats a pointer as down when *any* button
    /// is held, not only the primary button. Phase selection has to use the
    /// same definition or the converter aborts on the resulting hover event.
    fn movePhase(self: *const Input) c_int {
        return if (self.buttons != 0) c.kMove else c.kHover;
    }

    fn viewForSurface(self: *Input, surface: ?*wl.Surface) ?*app_mod.View {
        const s = surface orelse return null;
        const resolve = self.resolve_fn orelse return null;
        return resolve(self.resolve_ctx, s);
    }

    pub fn deinit(self: *Input) void {
        self.clearRepeatTimer();
        if (self.state) |s| xkb.xkb_state_unref(s);
        if (self.keymap) |k| xkb.xkb_keymap_unref(k);
        if (self.xkb_ctx) |ctx| xkb.xkb_context_unref(ctx);
    }

    /// The seat's keyboard entered `surface`: that window's view now has
    /// platform focus. Sent once per transition; the compositor can repeat an
    /// enter without an intervening leave.
    pub fn keyboardEnter(self: *Input, surface: ?*wl.Surface) void {
        const view = self.viewForSurface(surface) orelse return;

        if (self.focused_view) |previous| {
            if (previous == view.id) return;
            self.releaseHeldKeys();
            self.eng.sendViewFocusEvent(previous, .unfocused, .none);
        }
        self.focused_view = view.id;
        self.eng.sendViewFocusEvent(view.id, .focused, .none);
    }

    /// The seat's keyboard left the surface: the view no longer has platform
    /// focus. Keys still held are released before the view is told it lost
    /// focus, while the engine still routes key events to it.
    pub fn keyboardLeave(self: *Input) void {
        self.releaseHeldKeys();
        const view_id = self.focused_view orelse return;
        self.focused_view = null;
        self.eng.sendViewFocusEvent(view_id, .unfocused, .none);
    }

    /// Release every held key with a synthesized key-up, as if the compositor
    /// had delivered the releases we will never receive after focus loss.
    fn releaseHeldKeys(self: *Input) void {
        self.stopRepeat();
        while (self.pressed_key_count > 0) {
            self.pressed_key_count -= 1;
            const keycode = self.pressed_keys[self.pressed_key_count];
            self.handleKey(keycode, .up, self.last_key_time_ms, true);
        }
    }

    fn addPressedKey(self: *Input, keycode: u32) void {
        for (self.pressed_keys[0..self.pressed_key_count]) |held| {
            if (held == keycode) return;
        }
        if (self.pressed_key_count == self.pressed_keys.len) return;
        self.pressed_keys[self.pressed_key_count] = keycode;
        self.pressed_key_count += 1;
    }

    fn removePressedKey(self: *Input, keycode: u32) void {
        for (self.pressed_keys[0..self.pressed_key_count], 0..) |held, index| {
            if (held != keycode) continue;
            const new_count = self.pressed_key_count - 1;
            for (self.pressed_keys[index..new_count], self.pressed_keys[index + 1 .. new_count + 1]) |*slot, next| {
                slot.* = next;
            }
            self.pressed_key_count = new_count;
            return;
        }
    }

    /// Install a new keymap from the raw XKB text provided by wl_keyboard.keymap.
    pub fn setKeymapFromBuffer(self: *Input, buffer: []const u8) void {
        self.releaseHeldKeys();
        if (self.state) |s| xkb.xkb_state_unref(s);
        if (self.keymap) |k| xkb.xkb_keymap_unref(k);
        self.keymap = xkb.xkb_keymap_new_from_buffer(
            self.xkb_ctx,
            buffer.ptr,
            buffer.len,
            KEYMAP_FORMAT_TEXT_V1,
            KEYMAP_COMPILE_NO_FLAGS,
        );
        if (self.keymap == null) {
            std.debug.print("filo: failed to compile xkb keymap\n", .{});
        }
        self.state = if (self.keymap) |k| xkb.xkb_state_new(k) else null;
    }

    pub fn updateModifiers(self: *Input, depressed: u32, latched: u32, locked: u32, group: u32) void {
        const state = self.state orelse return;
        _ = xkb.xkb_state_update_mask(state, depressed, latched, locked, 0, 0, group);
    }

    pub fn setKeyRepeat(self: *Input, rate: i32, delay_ms: i32) void {
        self.repeat_rate = if (rate > 0) @intCast(rate) else 0;
        self.repeat_delay_ms = if (delay_ms > 0) @intCast(delay_ms) else 0;

        if (self.repeat_rate == 0) {
            self.clearRepeatTimer();
            self.repeat_started = false;
            return;
        }
        if (self.repeat_keycode == null) return;

        self.clearRepeatTimer();
        self.armRepeatTimer(if (self.repeat_started)
            repeatIntervalNs(self.repeat_rate)
        else
            delayNs(self.repeat_delay_ms));
    }

    pub fn handleKey(self: *Input, keycode: u32, action: keyboard.Action, time_ms: u32, synthesized: bool) void {
        const state = self.state orelse return;
        const keymap = self.keymap orelse return;
        self.last_key_time_ms = time_ms;

        switch (action) {
            .down => {
                _ = xkb.xkb_state_update_key(state, keycode, KEY_DOWN);
                self.addPressedKey(keycode);
            },
            .up => {
                _ = xkb.xkb_state_update_key(state, keycode, KEY_UP);
                self.removePressedKey(keycode);
            },
            .repeat => {},
        }

        var plain_keysym: u32 = 0;
        var plain_codepoint: u32 = 0;
        if (action != .repeat and
            !(action == .up and self.repeat_keycode == keycode))
        {
            var syms: [*c]const xkb.xkb_keysym_t = null;
            if (xkb.xkb_keymap_key_get_syms_by_level(keymap, keycode, 0, 0, &syms) > 0 and syms != null) {
                plain_keysym = syms[0];
            }
            plain_codepoint = @intCast(xkb.xkb_keysym_to_utf32(plain_keysym));
        } else {
            plain_keysym = self.repeat_plain_keysym;
            plain_codepoint = self.repeat_plain_codepoint;
        }

        const codepoint = xkb.xkb_state_key_get_utf32(state, keycode);
        if (action != .up) self.text_input.handleKey(plain_keysym, codepoint, action);

        keyboard.send(self.eng, .{
            .keycode = keycode,
            .action = action,
            .time_ms = time_ms,
            .plain_keysym = plain_keysym,
            .keysym = xkb.xkb_state_key_get_one_sym(state, keycode),
            .codepoint = codepoint,
            .plain_codepoint = plain_codepoint,
            .modifiers = modifierMask(state),
            .synthesized = synthesized,
        });

        switch (action) {
            .down => {
                self.repeat_plain_keysym = plain_keysym;
                self.repeat_plain_codepoint = plain_codepoint;
                self.repeat_keycode = keycode;
                self.repeat_base_time_ms = time_ms;
                self.repeat_timer_started_ms = monotonicMs();
                self.repeat_started = false;
                self.clearRepeatTimer();
                if (self.repeat_rate != 0) {
                    self.armRepeatTimer(delayNs(self.repeat_delay_ms));
                }
            },
            .up => {
                if (self.repeat_keycode == keycode) self.stopRepeat();
            },
            .repeat => {},
        }
    }

    fn armRepeatTimer(self: *Input, delay_ns: u64) void {
        const loop = self.loop orelse return;
        loop.setTimer(&self.timer, .{
            .duration = .fromNanoseconds(delay_ns),
        });
        self.repeat_timer_armed = true;
    }

    fn clearRepeatTimer(self: *Input) void {
        if (!self.repeat_timer_armed) return;
        self.repeat_timer_armed = false;
        if (self.loop) |loop| _ = loop.clearTimer(&self.timer);
    }

    fn stopRepeat(self: *Input) void {
        self.clearRepeatTimer();
        self.repeat_keycode = null;
        self.repeat_started = false;
    }

    /// The repeat timestamp stays in the same clock and base as the key down
    /// that started the sequence, even though the timer uses the local
    /// monotonic clock.
    fn repeatTimeMs(self: *const Input) u32 {
        const elapsed = monotonicMs() - self.repeat_timer_started_ms;
        return self.repeat_base_time_ms +% @as(u32, @truncate(elapsed));
    }

    fn onRepeatTimeout(_: *ev.Loop, completion: *ev.Completion) void {
        const self: *Input = @ptrCast(@alignCast(completion.userdata.?));
        self.repeat_timer_armed = false;

        const keycode = self.repeat_keycode orelse return;
        if (self.repeat_rate == 0) return;

        self.repeat_started = true;
        self.handleKey(keycode, .repeat, self.repeatTimeMs(), false);
        if (self.repeat_keycode == keycode) {
            self.armRepeatTimer(repeatIntervalNs(self.repeat_rate));
        }
    }

    pub fn pointerEnter(self: *Input, surface: ?*wl.Surface, x: f64, y: f64) void {
        self.pointer_surface = surface;
        if (self.viewForSurface(surface)) |view| self.pointer_view = view.id;
        self.mouse_x = x;
        self.mouse_y = y;
        // An added pointer starts up. If a button is still physically held its
        // press belonged to the surface being left; Wayland will not deliver
        // that release here, so carrying the mask over would desynchronize the
        // engine's per-device button state.
        self.buttons = 0;
        self.sendPointer(c.kAdd, 0, 0, 0, c.kFlutterPointerSignalKindNone);
    }

    pub fn pointerLeave(self: *Input) void {
        self.sendPointer(c.kRemove, 0, 0, 0, c.kFlutterPointerSignalKindNone);
        self.pointer_surface = null;
        // kRemove cancels a down pointer in the engine. Drop the local mask so
        // a later enter starts from the same up state.
        self.buttons = 0;
    }

    pub fn pointerMotion(self: *Input, x: f64, y: f64, time_ms: u32) void {
        self.mouse_x = x;
        self.mouse_y = y;
        const phase = self.movePhase();
        self.sendPointer(phase, time_ms, 0, 0, c.kFlutterPointerSignalKindNone);
    }

    pub fn pointerButton(self: *Input, button: u32, pressed: bool, time_ms: u32) void {
        const flutter_button: i64 = switch (button) {
            0x110 => c.kFlutterPointerButtonMousePrimary, // BTN_LEFT
            0x111 => c.kFlutterPointerButtonMouseSecondary, // BTN_RIGHT
            0x112 => c.kFlutterPointerButtonMouseMiddle, // BTN_MIDDLE
            0x113 => c.kFlutterPointerButtonMouseBack, // BTN_SIDE
            0x114 => c.kFlutterPointerButtonMouseForward, // BTN_EXTRA
            else => 0,
        };
        if (flutter_button == 0) return;

        const before = self.buttons;
        const after = if (pressed) before | flutter_button else before & ~flutter_button;
        if (after == before) return;
        self.buttons = after;

        const phase: c_int = if (after == 0) c.kUp else if (before == 0) c.kDown else c.kMove;
        self.sendPointer(phase, time_ms, 0, 0, c.kFlutterPointerSignalKindNone);
    }

    pub fn pointerAxis(self: *Input, vertical: bool, value: f64, time_ms: u32) void {
        const dx = if (vertical) 0.0 else value;
        const dy = if (vertical) value else 0.0;
        const phase = self.movePhase();
        self.sendPointer(phase, time_ms, dx, dy, c.kFlutterPointerSignalKindScroll);
    }

    fn sendPointer(self: *Input, phase: c_int, time_ms: u32, scroll_dx: f64, scroll_dy: f64, signal_kind: c_int) void {
        // Wayland positions and scroll deltas are surface-local; the embedder
        // ABI wants physical pixels.
        const ratio = self.pointerRatio();
        const event = c.FlutterPointerEvent{
            .struct_size = @sizeOf(c.FlutterPointerEvent),
            .phase = @intCast(phase),
            .timestamp = @as(usize, time_ms) * 1000,
            .x = self.mouse_x * ratio,
            .y = self.mouse_y * ratio,
            .device = self.device,
            .signal_kind = @intCast(signal_kind),
            .scroll_delta_x = scroll_dx * ratio,
            .scroll_delta_y = scroll_dy * ratio,
            .device_kind = @intCast(c.kFlutterPointerDeviceKindMouse),
            .buttons = self.buttons,
            .pan_x = 0,
            .pan_y = 0,
            .scale = 0,
            .rotation = 0,
            .view_id = self.pointer_view,
            .pressure = 0,
            .pressure_min = 0,
            .pressure_max = 0,
        };
        self.eng.sendPointerEvent(&event);
    }
};

fn delayNs(delay_ms: u32) u64 {
    return @as(u64, delay_ms) * std.time.ns_per_ms;
}

fn repeatIntervalNs(rate: u32) u64 {
    if (rate == 0) return 0;
    return @max(std.time.ns_per_ms, std.time.ns_per_s / @as(u64, rate));
}

fn monotonicMs() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ms_per_s +
        @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

const TestHarness = struct {
    captured: std.ArrayListUnmanaged(c.FlutterPointerEvent) = .empty,
    eng: engine.Engine = undefined,
    input: Input = undefined,

    fn init(self: *TestHarness) void {
        self.eng = undefined;
        self.eng.handle = @ptrCast(&self.captured);
        self.eng.procs = std.mem.zeroes(c.FlutterEngineProcTable);
        self.eng.procs.SendPointerEvent = capturePointerEvent;
        self.input = .{
            .eng = &self.eng,
            .text_input = undefined,
            .xkb_ctx = null,
            .keymap = null,
            .state = null,
            .mouse_x = 0,
            .mouse_y = 0,
            .buttons = 0,
            .device = 0,
            .pointer_view = 0,
            .focused_view = null,
        };
    }

    fn deinit(self: *TestHarness) void {
        self.captured.deinit(std.testing.allocator);
    }
};

fn capturePointerEvent(
    handle: c.FlutterEngine,
    events: [*c]const c.FlutterPointerEvent,
    count: usize,
) callconv(.c) c.FlutterEngineResult {
    const captured: *std.ArrayListUnmanaged(c.FlutterPointerEvent) =
        @ptrCast(@alignCast(handle.?));
    for (events[0..count]) |event| {
        captured.append(std.testing.allocator, event) catch unreachable;
    }
    return c.kSuccess;
}

const ProtocolState = struct {
    added: bool = false,
    down: bool = false,
};

/// Check the same invariants the engine's PointerDataPacketConverter enforces.
fn expectProtocolEvent(state: *ProtocolState, event: c.FlutterPointerEvent) !void {
    const phase: c_int = @intCast(event.phase);
    if (phase == c.kAdd) {
        if (state.added) {
            // The converter synthesizes cancel+remove before accepting an add
            // for a pointer that is still registered.
            state.down = false;
        }
        state.added = true;
        try std.testing.expectEqual(@as(i64, 0), event.buttons);
    } else if (phase == c.kRemove) {
        try std.testing.expect(state.added);
        state.added = false;
        state.down = false;
    } else if (phase == c.kDown) {
        try std.testing.expect(state.added);
        try std.testing.expect(!state.down);
        try std.testing.expect(event.buttons != 0);
        state.down = true;
    } else if (phase == c.kMove) {
        try std.testing.expect(state.added);
        try std.testing.expect(state.down);
        try std.testing.expect(event.buttons != 0);
    } else if (phase == c.kUp) {
        try std.testing.expect(state.added);
        try std.testing.expect(state.down);
        try std.testing.expectEqual(@as(i64, 0), event.buttons);
        state.down = false;
    } else if (phase == c.kHover) {
        try std.testing.expect(state.added);
        try std.testing.expect(!state.down);
        try std.testing.expectEqual(@as(i64, 0), event.buttons);
    } else {
        return error.UnexpectedPointerPhase;
    }
}

fn expectPhases(harness: *TestHarness, expected: []const c_int) !void {
    try std.testing.expectEqual(expected.len, harness.captured.items.len);
    var state = ProtocolState{};
    for (harness.captured.items, expected) |event, phase| {
        try expectProtocolEvent(&state, event);
        try std.testing.expectEqual(phase, @as(c_int, @intCast(event.phase)));
    }
}

test "drag with a non-primary button emits move, not hover" {
    var harness = TestHarness{};
    defer harness.deinit();
    harness.init();

    harness.input.pointerEnter(null, 10, 10);
    harness.input.pointerButton(0x111, true, 1); // BTN_RIGHT
    harness.input.pointerMotion(11, 10, 2);
    harness.input.pointerAxis(true, 1.0, 3);
    harness.input.pointerButton(0x111, false, 4);

    try expectPhases(&harness, &[_]c_int{
        c.kAdd,
        c.kDown,
        c.kMove,
        c.kMove,
        c.kUp,
    });
}

test "button transitions use move between down and up" {
    var harness = TestHarness{};
    defer harness.deinit();
    harness.init();

    harness.input.pointerEnter(null, 0, 0);
    harness.input.pointerButton(0x110, true, 1); // BTN_LEFT
    harness.input.pointerButton(0x111, true, 2); // BTN_RIGHT
    harness.input.pointerButton(0x110, false, 3);
    harness.input.pointerButton(0x111, false, 4);

    try expectPhases(&harness, &[_]c_int{
        c.kAdd,
        c.kDown,
        c.kMove,
        c.kMove,
        c.kUp,
    });
}

test "leave and re-enter while a button is held starts from up" {
    var harness = TestHarness{};
    defer harness.deinit();
    harness.init();

    harness.input.pointerEnter(null, 0, 0);
    harness.input.pointerButton(0x110, true, 1);
    harness.input.pointerLeave();
    harness.input.pointerEnter(null, 5, 5);
    harness.input.pointerMotion(6, 6, 2);
    harness.input.pointerButton(0x110, false, 3); // release from the old surface
    harness.input.pointerButton(0x111, true, 4); // fresh press in the new view

    try expectPhases(&harness, &[_]c_int{
        c.kAdd,
        c.kDown,
        c.kRemove,
        c.kAdd,
        c.kHover,
        c.kDown,
    });
}

test "enter without leave resets a held button" {
    var harness = TestHarness{};
    defer harness.deinit();
    harness.init();

    harness.input.pointerEnter(null, 0, 0);
    harness.input.pointerButton(0x110, true, 1);
    harness.input.pointerEnter(null, 2, 2);
    harness.input.pointerMotion(3, 3, 2);

    try expectPhases(&harness, &[_]c_int{
        c.kAdd,
        c.kDown,
        c.kAdd,
        c.kHover,
    });
}
