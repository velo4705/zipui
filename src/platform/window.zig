//! Platform window facade.
//!
//! Phase 1 ships two backends: a native X11 client written directly against
//! the wire protocol (`x11.zig`) and an offscreen backend for CI (`headless.zig`).
//! Wayland, Win32 and Cocoa slot in behind this same interface later.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const geometry = @import("../geometry.zig");
const event_mod = @import("event.zig");

pub const Event = event_mod.Event;
pub const MouseButton = event_mod.MouseButton;
pub const Key = event_mod.Key;
pub const PixelRect = geometry.PixelRect;

pub const Backend = enum { auto, x11, headless };

pub const Options = struct {
    title: []const u8 = "ZiPUI",
    width: u32 = 800,
    height: u32 = 600,
    /// X display (":0"). Null means headless.
    display: ?[]const u8 = null,
    xauthority: ?[]const u8 = null,
    home: ?[]const u8 = null,
    backend: Backend = .auto,
};

pub const Window = struct {
    backend: union(BackendKind) {
        x11: if (supports_x11) @import("x11.zig").Window else void,
        headless: @import("headless.zig").Window,
    },

    const BackendKind = enum { x11, headless };
    const supports_x11 = builtin.os.tag != .windows;

    pub fn init(gpa: std.mem.Allocator, io: Io, opts: Options) !Window {
        const want_x11 = supports_x11 and
            opts.backend != .headless and
            opts.display != null and
            (opts.backend == .x11 or opts.backend == .auto);

        if (want_x11) {
            const x11 = @import("x11.zig");
            const win = x11.Window.init(gpa, io, .{
                .title = opts.title,
                .width = opts.width,
                .height = opts.height,
                .display = opts.display.?,
                .xauthority = opts.xauthority,
                .home = opts.home,
            }) catch |err| {
                std.debug.print("zipui: could not open X11 display ({t}); falling back to headless\n", .{err});
                return .{ .backend = .{ .headless = @import("headless.zig").Window.init(.{
                    .width = opts.width,
                    .height = opts.height,
                }) } };
            };
            return .{ .backend = .{ .x11 = win } };
        }

        return .{ .backend = .{ .headless = @import("headless.zig").Window.init(.{
            .width = opts.width,
            .height = opts.height,
        }) } };
    }

    pub fn deinit(self: *Window) void {
        switch (self.backend) {
            .x11 => |*w| w.deinit(),
            .headless => |*w| w.deinit(),
        }
    }

    pub fn size(self: *const Window) geometry.Size {
        return switch (self.backend) {
            .x11 => |*w| w.size(),
            .headless => |*w| w.size(),
        };
    }

    /// Blocks until an event is available.
    pub fn nextEvent(self: *Window) ?Event {
        return self.nextEventTimeout(-1);
    }

    /// Waits up to `timeout_ms` for an event (negative blocks forever).
    pub fn nextEventTimeout(self: *Window, timeout_ms: i32) ?Event {
        return switch (self.backend) {
            .x11 => |*w| w.nextEventTimeout(timeout_ms),
            .headless => |*w| w.nextEvent(),
        };
    }

    /// Drains a pending event without blocking, if any.
    pub fn pollEvent(self: *Window) ?Event {
        return switch (self.backend) {
            .x11 => |*w| w.pollEvent(),
            .headless => |*w| w.pollEvent(),
        };
    }

    pub fn present(self: *Window, pixels: []const u32, stride: u32, regions: []const PixelRect) !void {
        switch (self.backend) {
            .x11 => |*w| try w.present(pixels, stride, regions),
            .headless => |*w| try w.present(pixels, stride, regions),
        }
    }

    /// Reads the platform clipboard into `buf`, returning the used slice.
    pub fn clipboardRead(self: *Window, buf: []u8) []const u8 {
        return switch (self.backend) {
            .x11 => |*w| w.clipboardRead(buf),
            .headless => |*w| w.clipboardRead(buf),
        };
    }

    /// Publishes `text` to the platform clipboard.
    pub fn clipboardWrite(self: *Window, text: []const u8) void {
        switch (self.backend) {
            .x11 => |*w| w.clipboardWrite(text),
            .headless => |*w| w.clipboardWrite(text),
        }
    }

    pub fn isHeadless(self: *const Window) bool {
        return std.meta.activeTag(self.backend) == .headless;
    }
};
