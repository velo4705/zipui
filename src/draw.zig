//! Flat display list consumed by the software rasterizer.
//!
//! Widgets and layout never touch pixels. They append small value types to a
//! command buffer; the rasterizer replays that buffer independently. This is
//! what makes partial (dirty-rectangle) redraws possible: any region can be
//! re-rendered by replaying the list with a different initial clip.

const geometry = @import("geometry.zig");
const color_mod = @import("color.zig");

pub const Rect = geometry.Rect;
pub const Vec2 = geometry.Vec2;
pub const Color = color_mod.Color;

pub const Border = struct {
    width: f32 = 1,
    color: Color = .{},
};

pub const RectCommand = struct {
    rect: Rect,
    color: Color,
};

pub const RoundedRectCommand = struct {
    rect: Rect,
    radius: f32,
    fill: Color,
    gradient: ?FillGradient = null,
    border: ?Border = null,
    shadow: ?Shadow = null,
    /// Faint inner highlight along the top edge (a "rim light").
    rim: ?Color = null,
};

/// A pre-rasterized layer, copied verbatim into the target surface.
pub const ImageCommand = struct {
    rect: Rect,
    pixels: []const u32,
    stride: u32,
};

pub const TextCommand = struct {
    pos: Vec2,
    text: []const u8,
    color: Color,
    scale: u8 = 1,
};

pub const GradientAxis = enum { vertical, horizontal };

/// Two-stop linear gradient. Vertical is the fast path (one SIMD span per row).
pub const GradientCommand = struct {
    rect: Rect,
    from: Color,
    to: Color,
    axis: GradientAxis = .vertical,
};

/// Radial gradient, used for glows and vignettes.
pub const RadialGradientCommand = struct {
    rect: Rect,
    center: Vec2,
    radius: f32,
    inner: Color,
    outer: Color,
};

/// Vertical two-stop fill for a rounded rectangle (and its border/shadow).
pub const FillGradient = struct {
    top: Color,
    bottom: Color,
};

pub const Shadow = struct {
    offset: Vec2 = .{ .x = 0, .y = 8 },
    blur: f32 = 20,
    color: Color = .{ .r = 0, .g = 0, .b = 0, .a = 90 },
};

/// A single drawing primitive. The set is deliberately tiny: everything in
/// the UI (cards, buttons, separators, text) lowers to these five commands.
pub const DrawCommand = union(enum) {
    /// Axis-aligned solid (possibly translucent) rectangle.
    rect: RectCommand,
    /// Anti-aliased rounded rectangle with optional border, using a signed
    /// distance field evaluated with SIMD.
    rounded_rect_sdf: RoundedRectCommand,
    /// Bitmap text, scaled by an integer factor.
    text: TextCommand,
    /// Two-stop linear gradient.
    linear_gradient: GradientCommand,
    /// Radial gradient for glows.
    radial_gradient: RadialGradientCommand,
    /// Cached layer blit.
    image: ImageCommand,
    /// Intersect the current clip with `rect`.
    push_clip: Rect,
    /// Restore the previous clip.
    pop_clip: void,
};

test "DrawCommand is a small value type" {
    const std = @import("std");
    // Keeping commands compact matters: a frame can contain thousands.
    try std.testing.expect(@sizeOf(DrawCommand) <= 96);
}
