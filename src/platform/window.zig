//! Platform window facade.
//!
//! Current backends: a native X11 client written directly against the wire
//! protocol (`x11.zig`), a native Win32 window with GDI blitting (`win32.zig`,
//! cross-compiled and CI-verified only) and an offscreen backend for CI
//! (`headless.zig`). Wayland and Cocoa slot in behind this same interface.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const geometry = @import("../geometry.zig");
const event_mod = @import("event.zig");

pub const Event = event_mod.Event;
pub const MouseButton = event_mod.MouseButton;
pub const Key = event_mod.Key;
pub const PixelRect = geometry.PixelRect;

pub const Backend = enum { auto, x11, wayland, win32, headless };

pub const Options = struct {
    title: []const u8 = "ZiPUI",
    width: u32 = 800,
    height: u32 = 600,
    /// X display (":0"). Null means headless.
    display: ?[]const u8 = null,
    xauthority: ?[]const u8 = null,
    home: ?[]const u8 = null,
    /// Wayland socket name ("wayland-0"). Null disables the Wayland backend.
    wayland_display: ?[]const u8 = null,
    /// Directory holding the Wayland socket, usually $XDG_RUNTIME_DIR.
    runtime_dir: ?[]const u8 = null,
    backend: Backend = .auto,
};

pub const Window = struct {
    backend: union(BackendKind) {
        x11: if (supports_x11) @import("x11.zig").Window else void,
        wayland: if (supports_wayland) @import("wayland.zig").Window else void,
        win32: if (supports_win32) @import("win32.zig").Window else void,
        headless: @import("headless.zig").Window,
    },

    const BackendKind = enum { x11, wayland, win32, headless };
    const supports_x11 = builtin.os.tag != .windows;
    const supports_wayland = builtin.os.tag == .linux;
    const supports_win32 = builtin.os.tag == .windows;

    pub fn init(gpa: std.mem.Allocator, io: Io, opts: Options) !Window {
        if (supports_win32 and opts.backend != .headless) {
            const win32 = @import("win32.zig");
            const win = win32.Window.init(gpa, io, .{
                .title = opts.title,
                .width = opts.width,
                .height = opts.height,
            }) catch |err| {
                std.debug.print("zipui: could not create Win32 window ({t}); falling back to headless\n", .{err});
                return .{ .backend = .{ .headless = @import("headless.zig").Window.init(.{
                    .width = opts.width,
                    .height = opts.height,
                }) } };
            };
            return .{ .backend = .{ .win32 = win } };
        }

        const want_wayland = supports_wayland and
            opts.backend != .headless and
            opts.wayland_display != null and
            opts.runtime_dir != null and
            (opts.backend == .wayland or opts.backend == .auto);

        if (want_wayland) {
            const wayland = @import("wayland.zig");
            const win = wayland.Window.init(gpa, io, .{
                .title = opts.title,
                .width = opts.width,
                .height = opts.height,
                .wayland_display = opts.wayland_display.?,
                .runtime_dir = opts.runtime_dir.?,
            }) catch |err| {
                std.debug.print("zipui: could not open Wayland display ({t}); falling back\n", .{err});
                // Fall through to X11 or headless.
                return fallback(gpa, io, opts);
            };
            return .{ .backend = .{ .wayland = win } };
        }

        return fallback(gpa, io, opts);
    }

    fn fallback(gpa: std.mem.Allocator, io: Io, opts: Options) Window {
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
            .x11 => |*w| backendDeinit(w),
            .wayland => |*w| backendDeinit(w),
            .win32 => |*w| backendDeinit(w),
            .headless => |*w| w.deinit(),
        }
    }

    pub fn size(self: *const Window) geometry.Size {
        return switch (self.backend) {
            .x11 => |*w| backendSize(w),
            .wayland => |*w| backendSize(w),
            .win32 => |*w| backendSize(w),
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
            .x11 => |*w| backendNextEvent(w, timeout_ms),
            .wayland => |*w| backendNextEvent(w, timeout_ms),
            .win32 => |*w| backendNextEvent(w, timeout_ms),
            .headless => |*w| w.nextEvent(),
        };
    }

    /// Drains a pending event without blocking, if any.
    pub fn pollEvent(self: *Window) ?Event {
        return switch (self.backend) {
            .x11 => |*w| backendPollEvent(w),
            .wayland => |*w| backendPollEvent(w),
            .win32 => |*w| backendPollEvent(w),
            .headless => |*w| w.pollEvent(),
        };
    }

    pub fn present(self: *Window, pixels: []const u32, stride: u32, regions: []const PixelRect) !void {
        switch (self.backend) {
            .x11 => |*w| try backendPresent(w, pixels, stride, regions),
            .wayland => |*w| try backendPresent(w, pixels, stride, regions),
            .win32 => |*w| try backendPresent(w, pixels, stride, regions),
            .headless => |*w| try w.present(pixels, stride, regions),
        }
    }

    /// Reads the platform clipboard into `buf`, returning the used slice.
    pub fn clipboardRead(self: *Window, buf: []u8) []const u8 {
        return switch (self.backend) {
            .x11 => |*w| backendClipboardRead(w, buf),
            .wayland => |*w| backendClipboardRead(w, buf),
            .win32 => |*w| backendClipboardRead(w, buf),
            .headless => |*w| w.clipboardRead(buf),
        };
    }

    /// Publishes `text` to the platform clipboard.
    pub fn clipboardWrite(self: *Window, text: []const u8) void {
        switch (self.backend) {
            .x11 => |*w| backendClipboardWrite(w, text),
            .wayland => |*w| backendClipboardWrite(w, text),
            .win32 => |*w| backendClipboardWrite(w, text),
            .headless => |*w| w.clipboardWrite(text),
        }
    }

    pub fn isHeadless(self: *const Window) bool {
        return std.meta.activeTag(self.backend) == .headless;
    }
};

// Backends that do not exist on the current target are `void` in the union.
// The switch arms still have to type-check, so these helpers compile the call
// away entirely when there is no backend value.

fn backendDeinit(w: anytype) void {
    if (comptime @TypeOf(w.*) == void) return;
    w.deinit();
}

fn backendSize(w: anytype) geometry.Size {
    if (comptime @TypeOf(w.*) == void) unreachable;
    return w.size();
}

fn backendNextEvent(w: anytype, timeout_ms: i32) ?Event {
    if (comptime @TypeOf(w.*) == void) unreachable;
    return w.nextEventTimeout(timeout_ms);
}

fn backendPollEvent(w: anytype) ?Event {
    if (comptime @TypeOf(w.*) == void) unreachable;
    return w.pollEvent();
}

fn backendPresent(w: anytype, pixels: []const u32, stride: u32, regions: []const PixelRect) !void {
    if (comptime @TypeOf(w.*) == void) return;
    try w.present(pixels, stride, regions);
}

fn backendClipboardRead(w: anytype, buf: []u8) []const u8 {
    if (comptime @TypeOf(w.*) == void) return "";
    return w.clipboardRead(buf);
}

fn backendClipboardWrite(w: anytype, text: []const u8) void {
    if (comptime @TypeOf(w.*) == void) return;
    w.clipboardWrite(text);
}
