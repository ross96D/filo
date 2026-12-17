const std = @import("std");

const c = @import("flutter");
const engine = @import("../engine.zig");
const channels = @import("channels.zig");
const keycodes = @import("keycodes.zig");

/// The Flutter-facing values derived from a single Wayland key event. The
/// platform layer (xkb) owns producing these; this module only translates them
/// into Flutter's protocol.
pub const Action = enum { down, repeat, up };

pub const KeyInfo = struct {
    /// XKB keycode (evdev code + 8).
    keycode: u32,
    action: Action,
    time_ms: u32,
    /// Level-0 (unshifted) keysym.
    plain_keysym: u32,
    /// Level-affected keysym, reported as the GTK `keyCode`.
    keysym: u32,
    /// Level-affected code point, or 0 when the key produced no character.
    codepoint: u32,
    /// Level-0 code point, reported as `unicodeScalarValues`.
    plain_codepoint: u32,
    /// GDK-style modifier mask.
    modifiers: u32,
    /// True for releases the embedder fabricated because the compositor will
    /// not deliver the real key-up (e.g. the keyboard lost focus).
    synthesized: bool = false,
};

/// Send a key event to the framework.
///
/// Two messages are needed: the modern `FlutterKeyEvent` (KeyData) and the
/// legacy raw key event on `flutter/keyevent`. The framework buffers the former
/// and only dispatches it once the matching raw event arrives.
pub fn send(eng: *engine.Engine, info: KeyInfo) void {
    sendKeyEvent(eng, info);
    sendRawKeyEvent(eng, info);
}

fn sendKeyEvent(eng: *engine.Engine, info: KeyInfo) void {
    var event: c.FlutterKeyEvent = .{
        .struct_size = @sizeOf(c.FlutterKeyEvent),
        .timestamp = @floatFromInt(@as(u64, info.time_ms) * 1000),
        .type = switch (info.action) {
            .down => @intCast(c.kFlutterKeyEventTypeDown),
            .repeat => @intCast(c.kFlutterKeyEventTypeRepeat),
            .up => @intCast(c.kFlutterKeyEventTypeUp),
        },
        // Usage Page (16 bits) | Usage ID (16 bits)
        .physical = keycodes.HID_KEYBOARD_PAGE | keycodes.hid_by_evdev[info.keycode - 8],
        .logical = if (info.plain_keysym != 0) keycodes.keysymToLogical(info.plain_keysym) else 0,
        .character = null,
        .synthesized = info.synthesized,
        .device_type = @intCast(c.kFlutterKeyEventDeviceTypeKeyboard),
    };

    var char_z: [5]u8 = undefined;
    if (info.action != .up and info.codepoint >= 0x20) {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@intCast(info.codepoint), &buf) catch 0;
        if (n > 0) {
            @memcpy(char_z[0..n], buf[0..n]);
            char_z[n] = 0;
            event.character = @ptrCast(&char_z);
        }
    }

    eng.sendKeyEvent(&event);
}

fn sendRawKeyEvent(eng: *engine.Engine, info: KeyInfo) void {
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(
        &buf,
        "{{\"keymap\":\"linux\",\"toolkit\":\"gtk\",\"unicodeScalarValues\":{d},\"keyCode\":{d},\"scanCode\":{d},\"modifiers\":{d},\"type\":\"{s}\"}}",
        .{ info.plain_codepoint, info.keysym, info.keycode, info.modifiers, if (info.action == .up) "keyup" else "keydown" },
    ) catch return;

    eng.sendPlatformMessage(channels.keyevent.name.ptr, msg);
}

const TestCapture = struct {
    event: c.FlutterKeyEvent = undefined,
    character: [5]u8 = undefined,
    message: [256]u8 = undefined,
    message_len: usize = 0,
    eng: engine.Engine = undefined,

    fn init(self: *TestCapture) void {
        self.eng = undefined;
        self.eng.handle = @ptrCast(self);
        self.eng.procs = std.mem.zeroes(c.FlutterEngineProcTable);
        self.eng.procs.SendKeyEvent = captureKeyEvent;
        self.eng.procs.SendPlatformMessage = captureMessage;
    }
};

fn captureKeyEvent(
    handle: c.FlutterEngine,
    event: [*c]const c.FlutterKeyEvent,
    _: c.FlutterKeyEventCallback,
    _: ?*anyopaque,
) callconv(.c) c.FlutterEngineResult {
    const capture: *TestCapture = @ptrCast(@alignCast(handle.?));
    capture.event = event[0];
    if (event[0].character != null) {
        const char = std.mem.span(event[0].character);
        @memcpy(capture.character[0..char.len], char);
        capture.character[char.len] = 0;
        capture.event.character = &capture.character;
    }
    return c.kSuccess;
}

fn captureMessage(handle: c.FlutterEngine, message: [*c]const c.FlutterPlatformMessage) callconv(.c) c.FlutterEngineResult {
    const capture: *TestCapture = @ptrCast(@alignCast(handle.?));
    const msg = message.*;
    const len = @min(msg.message_size, capture.message.len);
    @memcpy(capture.message[0..len], msg.message[0..len]);
    capture.message_len = len;
    return c.kSuccess;
}

test "repeat is a Flutter repeat event and a raw keydown" {
    const testing = std.testing;
    var capture: TestCapture = .{};
    capture.init();

    send(&capture.eng, .{
        .keycode = 38,
        .action = .repeat,
        .time_ms = 10,
        .plain_keysym = 'a',
        .keysym = 'A',
        .codepoint = 'A',
        .plain_codepoint = 'a',
        .modifiers = 1,
    });

    try testing.expectEqual(@as(c_uint, @intCast(c.kFlutterKeyEventTypeRepeat)), capture.event.type);
    try testing.expectEqualStrings("A", std.mem.span(capture.event.character));
    try testing.expectEqualStrings(
        "{\"keymap\":\"linux\",\"toolkit\":\"gtk\",\"unicodeScalarValues\":97,\"keyCode\":65,\"scanCode\":38,\"modifiers\":1,\"type\":\"keydown\"}",
        capture.message[0..capture.message_len],
    );
}
