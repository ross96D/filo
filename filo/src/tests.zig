//! Aggregates unit tests that live under `src/` and `src/flutter/`.
//!
//! This file is the root of `zig build test`, so its directory (`src/`) is the
//! module root. That keeps `@import("../engine.zig")` from `src/flutter/*`
//! inside the module path.

test {
    _ = @import("app.zig");
    _ = @import("engine.zig");
    _ = @import("input.zig");
    _ = @import("lib.zig");
    _ = @import("runtime.zig");
    _ = @import("scale.zig");
    _ = @import("wayland/capture.zig");
    _ = @import("wayland/clipboard.zig");
    _ = @import("wayland/connection.zig");
    _ = @import("wayland/frame_clock.zig");
    _ = @import("flutter/channels.zig");
    _ = @import("flutter/codec.zig");
    _ = @import("flutter/mouse_cursor.zig");
    _ = @import("flutter/platform_channel.zig");
    _ = @import("flutter/platform_handler.zig");
    _ = @import("flutter/table.zig");
    _ = @import("flutter/text_input.zig");
    _ = @import("flutter/types/mouse_cursor.zig");
    _ = @import("flutter/types/text_input.zig");
    _ = @import("vulkan.zig");
    _ = @import("wayland/window.zig");
    _ = @import("windowing.zig");
}
