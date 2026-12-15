//! ziPUI public namespace.
//!
//! `Context` is the immediate-mode UI surface, `App` wires it to a native
//! window, `Window` is the platform layer itself, and the remaining exports
//! are the value types an application composes.

const std = @import("std");

pub const App = @import("app.zig").App;
pub const Context = @import("context.zig").Context;
pub const Frame = @import("context.zig").Frame;
pub const FrameOptions = @import("context.zig").FrameOptions;
pub const TextOptions = @import("context.zig").TextOptions;
pub const ButtonOptions = @import("context.zig").ButtonOptions;
pub const ButtonResult = @import("context.zig").ButtonResult;
pub const Align = @import("context.zig").Align;

pub const Window = @import("platform/window.zig").Window;
pub const WindowOptions = @import("platform/window.zig").Options;
pub const Backend = @import("platform/window.zig").Backend;

pub const Color = @import("color.zig").Color;
pub const Theme = @import("color.zig").Theme;
pub const Rect = @import("geometry.zig").Rect;
pub const Vec2 = @import("geometry.zig").Vec2;
pub const Edges = @import("geometry.zig").Edges;
pub const PixelRect = @import("geometry.zig").PixelRect;
pub const Size = @import("geometry.zig").Size;

pub const Surface = @import("render/rasterizer.zig").Surface;
/// The software rasterizer, exposed for advanced use and benchmarks.
pub const rasterizer = @import("render/rasterizer.zig");
/// Family name of the embedded text atlas, e.g. "Noto Sans".
pub const font_family = @import("render/font.zig").family_name;
/// Total bytes of embedded glyph coverage across all atlas sizes.
pub const font_atlas_bytes = blk: {
    var total: usize = 0;
    for (@import("render/font.zig").atlases) |a| total += a.pixels.len;
    break :blk total;
};
pub const DirtyRectTracker = @import("render/dirty.zig").DirtyRectTracker;
pub const DrawCommand = @import("draw.zig").DrawCommand;
pub const Border = @import("draw.zig").Border;
pub const InputState = @import("input.zig").InputState;
pub const InputEvent = @import("input.zig").Event;
pub const Key = @import("input.zig").Key;
pub const MouseButton = @import("input.zig").MouseButton;

test {
    _ = @import("context.zig");
    _ = @import("app.zig");
    _ = @import("platform/window.zig");
    _ = @import("platform/x11.zig");
    _ = @import("platform/headless.zig");
    _ = @import("render/dirty.zig");
    _ = @import("render/rasterizer.zig");
    _ = @import("render/font.zig");
    _ = @import("geometry.zig");
    _ = @import("color.zig");
    _ = @import("draw.zig");
    _ = @import("input.zig");
}
