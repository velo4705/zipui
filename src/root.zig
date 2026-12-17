//! ziPUI public namespace.
//!
//! ziPUI is an immediate-mode UI toolkit that paints with the CPU into a flat
//! `[]u32` framebuffer and blits it to a native window - no GPU, no SDL/GLFW.
//! `Context` is the widget surface, `App` wires it to a window and event loop,
//! and the remaining exports are the value types an application composes.
//!
//! ## Quick start
//!
//! ```zig
//! const zipui = @import("zipui");
//!
//! pub fn main(init: std.process.Init) !void {
//!     var app = try zipui.App.init(init.gpa, init.io, .{
//!         .window = .{ .title = "Hello", .width = 800, .height = 600 },
//!     });
//!     defer app.deinit();
//!     try app.run(draw, null);
//! }
//!
//! fn draw(ui: *zipui.Context, _: ?*anyopaque) void {
//!     _ = ui.text("Hello, ziPUI", .{ .scale = 2 });
//! }
//! ```
//!
//! ## Frame rules
//!
//! - Every scope opened with `row`/`column`/`card`/`frameAt` must be closed
//!   with `end()` before `endFrame()`. A `defer frame.end()` inside a loop
//!   runs after the frame is already finished - use an explicit block instead.
//! - Overlays (menus, modals, tooltips) are drawn last, laid out with
//!   `frameAt`, and own input while open: set `input_locked` while drawing the
//!   background so clicks and keys cannot leak through.
//! - Focus is application-managed: assign `focused_id` to focus a text field
//!   and read key edges from `input` for shortcuts.
//! - Text is single-line ASCII from the embedded atlas; there is no shaping,
//!   wrapping, IME or accessibility tree yet.

const std = @import("std");

pub const App = @import("app.zig").App;
pub const Context = @import("context.zig").Context;
pub const Frame = @import("context.zig").Frame;
pub const FrameOptions = @import("context.zig").FrameOptions;
pub const TextOptions = @import("context.zig").TextOptions;
pub const WrappedTextOptions = @import("context.zig").WrappedTextOptions;
pub const ScrollOptions = @import("context.zig").ScrollOptions;
pub const ScrollArea = @import("context.zig").ScrollArea;
pub const TextInputOptions = @import("context.zig").TextInputOptions;
pub const TextInputResult = @import("context.zig").TextInputResult;
pub const ButtonOptions = @import("context.zig").ButtonOptions;
pub const ButtonResult = @import("context.zig").ButtonResult;
pub const BadgeOptions = @import("context.zig").BadgeOptions;
pub const Align = @import("context.zig").Align;
pub const Clipboard = @import("clipboard.zig").Clipboard;
pub const Preedit = @import("input.zig").Preedit;
pub const Semantics = @import("semantics.zig");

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
pub const KeyEvent = @import("input.zig").KeyEvent;
pub const Modifiers = @import("input.zig").Modifiers;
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
    _ = @import("golden.zig");
    _ = @import("fuzz.zig");
    _ = @import("semantics.zig");
}
