//! Colors and the default UI palettes.
//!
//! Every color is 8-bit sRGB with straight (non-premultiplied) alpha. The
//! rasterizer's canonical pixel encoding is `0xAARRGGBB` packed into a `u32`
//! (`Color.toU32`), independent of the native window's pixel format.

const std = @import("std");

pub const Color = struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    a: u8 = 255,

    pub const transparent: Color = .{ .a = 0 };
    pub const black: Color = .{ .r = 0, .g = 0, .b = 0 };
    pub const white: Color = .{ .r = 255, .g = 255, .b = 255 };

    pub fn rgb(r: u8, g: u8, b: u8) Color {
        return .{ .r = r, .g = g, .b = b };
    }

    pub fn rgba(r: u8, g: u8, b: u8, a: u8) Color {
        return .{ .r = r, .g = g, .b = b, .a = a };
    }

    /// `0xRRGGBB`, opaque.
    pub fn hex(v: u32) Color {
        return .{
            .r = @intCast((v >> 16) & 0xFF),
            .g = @intCast((v >> 8) & 0xFF),
            .b = @intCast(v & 0xFF),
        };
    }

    /// `0xAARRGGBB`.
    pub fn argb(v: u32) Color {
        return .{
            .r = @intCast((v >> 16) & 0xFF),
            .g = @intCast((v >> 8) & 0xFF),
            .b = @intCast(v & 0xFF),
            .a = @intCast((v >> 24) & 0xFF),
        };
    }

    pub fn toU32(self: Color) u32 {
        return (@as(u32, self.a) << 24) |
            (@as(u32, self.r) << 16) |
            (@as(u32, self.g) << 8) |
            @as(u32, self.b);
    }

    pub fn withAlpha(self: Color, a: u8) Color {
        return .{ .r = self.r, .g = self.g, .b = self.b, .a = a };
    }

    pub fn lerp(a: Color, b: Color, t: f32) Color {
        const tt = std.math.clamp(t, 0, 1);
        return .{
            .r = @intFromFloat(@round(@as(f32, @floatFromInt(a.r)) + (@as(f32, @floatFromInt(b.r)) - @as(f32, @floatFromInt(a.r))) * tt)),
            .g = @intFromFloat(@round(@as(f32, @floatFromInt(a.g)) + (@as(f32, @floatFromInt(b.g)) - @as(f32, @floatFromInt(a.g))) * tt)),
            .b = @intFromFloat(@round(@as(f32, @floatFromInt(a.b)) + (@as(f32, @floatFromInt(b.b)) - @as(f32, @floatFromInt(a.b))) * tt)),
            .a = @intFromFloat(@round(@as(f32, @floatFromInt(a.a)) + (@as(f32, @floatFromInt(b.a)) - @as(f32, @floatFromInt(a.a))) * tt)),
        };
    }

    pub fn eql(a: Color, b: Color) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
    }
};

/// Color roles used by the built-in widgets. Applications may substitute
/// their own palette; widgets only ever read these fields.
pub const Theme = struct {
    background: Color,
    /// Chrome behind navigation rails.
    sidebar: Color,
    surface: Color,
    /// Raised surface for popovers, list rows and nested cards.
    surface_high: Color,
    surface_hover: Color,
    surface_active: Color,
    text: Color,
    text_muted: Color,
    accent: Color,
    accent_hover: Color,
    success: Color,
    warning: Color,
    danger: Color,
    border: Color,
    shadow: Color,

    pub const dark: Theme = .{
        .background = Color.hex(0x0A0C10),
        .sidebar = Color.hex(0x0C1016),
        .surface = Color.hex(0x151B25),
        .surface_high = Color.hex(0x1C2330),
        .surface_hover = Color.hex(0x1D2430),
        .surface_active = Color.hex(0x253040),
        .text = Color.hex(0xE8EDF4),
        .text_muted = Color.hex(0x8A94A6),
        .accent = Color.hex(0x7C8CF8),
        .accent_hover = Color.hex(0x97A4FF),
        .success = Color.hex(0x4ADE80),
        .warning = Color.hex(0xFBBF24),
        .danger = Color.hex(0xFB7185),
        .border = Color.hex(0x28303E),
        .shadow = Color.rgba(0, 0, 0, 110),
    };

    pub const light: Theme = .{
        .background = Color.hex(0xF5F7FA),
        .sidebar = Color.hex(0xFFFFFF),
        .surface = Color.hex(0xFFFFFF),
        .surface_high = Color.hex(0xF0F3F8),
        .surface_hover = Color.hex(0xEDF1F6),
        .surface_active = Color.hex(0xE1E8F0),
        .text = Color.hex(0x17202B),
        .text_muted = Color.hex(0x5C6B7A),
        .accent = Color.hex(0x5A6BF0),
        .accent_hover = Color.hex(0x3D4FDB),
        .success = Color.hex(0x188A4A),
        .warning = Color.hex(0xB77908),
        .danger = Color.hex(0xC0392B),
        .border = Color.hex(0xD5DDE6),
        .shadow = Color.rgba(15, 30, 45, 40),
    };

    /// Nord.
    pub const nord: Theme = .{
        .background = Color.hex(0x2E3440),
        .sidebar = Color.hex(0x272C36),
        .surface = Color.hex(0x3B4252),
        .surface_high = Color.hex(0x434C5E),
        .surface_hover = Color.hex(0x4C566A),
        .surface_active = Color.hex(0x4C566A),
        .text = Color.hex(0xECEFF4),
        .text_muted = Color.hex(0xA9B1C2),
        .accent = Color.hex(0x88C0D0),
        .accent_hover = Color.hex(0x8FBCBB),
        .success = Color.hex(0xA3BE8C),
        .warning = Color.hex(0xEBCB8B),
        .danger = Color.hex(0xBF616A),
        .border = Color.hex(0x4C566A),
        .shadow = Color.rgba(0, 0, 0, 110),
    };

    /// Rosé Pine.
    pub const rose_pine: Theme = .{
        .background = Color.hex(0x191724),
        .sidebar = Color.hex(0x1F1D2E),
        .surface = Color.hex(0x26233A),
        .surface_high = Color.hex(0x2A273F),
        .surface_hover = Color.hex(0x403D52),
        .surface_active = Color.hex(0x524F67),
        .text = Color.hex(0xE0DEF4),
        .text_muted = Color.hex(0x908CAA),
        .accent = Color.hex(0xC4A7E7),
        .accent_hover = Color.hex(0xEBBCBA),
        .success = Color.hex(0x9CCFD8),
        .warning = Color.hex(0xF6C177),
        .danger = Color.hex(0xEB6F92),
        .border = Color.hex(0x403D52),
        .shadow = Color.rgba(0, 0, 0, 120),
    };

    /// Solarized Dark.
    pub const solarized: Theme = .{
        .background = Color.hex(0x002B36),
        .sidebar = Color.hex(0x00252E),
        .surface = Color.hex(0x073642),
        .surface_high = Color.hex(0x0A4250),
        .surface_hover = Color.hex(0x0E4B5A),
        .surface_active = Color.hex(0x14505C),
        .text = Color.hex(0xEEE8D5),
        .text_muted = Color.hex(0x93A1A1),
        .accent = Color.hex(0x2AA198),
        .accent_hover = Color.hex(0x268BD2),
        .success = Color.hex(0x859900),
        .warning = Color.hex(0xB58900),
        .danger = Color.hex(0xDC322F),
        .border = Color.hex(0x14505C),
        .shadow = Color.rgba(0, 0, 0, 120),
    };

    /// Catppuccin Mocha.
    pub const catppuccin: Theme = .{
        .background = Color.hex(0x1E1E2E),
        .sidebar = Color.hex(0x181825),
        .surface = Color.hex(0x313244),
        .surface_high = Color.hex(0x45475A),
        .surface_hover = Color.hex(0x585B70),
        .surface_active = Color.hex(0x585B70),
        .text = Color.hex(0xCDD6F4),
        .text_muted = Color.hex(0xA6ADC8),
        .accent = Color.hex(0xCBA6F7),
        .accent_hover = Color.hex(0xB4BEFE),
        .success = Color.hex(0xA6E3A1),
        .warning = Color.hex(0xF9E2AF),
        .danger = Color.hex(0xF38BA8),
        .border = Color.hex(0x45475A),
        .shadow = Color.rgba(0, 0, 0, 120),
    };

    /// Warm paper, for a light alternative to the blue-gray daylight theme.
    pub const paper: Theme = .{
        .background = Color.hex(0xF6F1E8),
        .sidebar = Color.hex(0xFFFBF3),
        .surface = Color.hex(0xFFFFFF),
        .surface_high = Color.hex(0xF4ECE0),
        .surface_hover = Color.hex(0xEDE2D3),
        .surface_active = Color.hex(0xE3D6C3),
        .text = Color.hex(0x2B2620),
        .text_muted = Color.hex(0x7A6F62),
        .accent = Color.hex(0xC25E3A),
        .accent_hover = Color.hex(0xA94A2A),
        .success = Color.hex(0x3F7D4E),
        .warning = Color.hex(0xA66A00),
        .danger = Color.hex(0xB33A3A),
        .border = Color.hex(0xE2D8C9),
        .shadow = Color.rgba(60, 40, 20, 40),
    };
};

test "Color packing round-trips" {
    const c = Color.rgba(0x12, 0x34, 0x56, 0x78);
    try std.testing.expectEqual(@as(u32, 0x78123456), c.toU32());
    try std.testing.expectEqual(c, Color.argb(c.toU32()));
    try std.testing.expectEqual(Color.hex(0x123456), Color.rgb(0x12, 0x34, 0x56));
}
