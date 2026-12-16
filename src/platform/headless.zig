//! Offscreen window backend. Useful for CI, tests, and machines without a
//! display: it scripts exactly one Expose and then a Close, so an app can
//! render a frame and exit deterministically.

const geometry = @import("../geometry.zig");
const event_mod = @import("event.zig");

pub const Event = event_mod.Event;

pub const Options = struct {
    width: u32 = 800,
    height: u32 = 600,
};

pub const Window = struct {
    width: u32,
    height: u32,
    stage: enum { initial, exposed, done } = .initial,

    pub fn init(opts: Options) Window {
        return .{ .width = @max(1, opts.width), .height = @max(1, opts.height) };
    }

    pub fn deinit(_: *Window) void {}

    pub fn size(self: *const Window) geometry.Size {
        return .{ .width = self.width, .height = self.height };
    }

    pub fn nextEvent(self: *Window) ?Event {
        switch (self.stage) {
            .initial => {
                self.stage = .exposed;
                return .{ .expose = .{ .x = 0, .y = 0, .w = @intCast(self.width), .h = @intCast(self.height) } };
            },
            .exposed => {
                self.stage = .done;
                return .close;
            },
            .done => return .close,
        }
    }

    pub fn pollEvent(_: *Window) ?Event {
        return null;
    }

    pub fn present(_: *Window, _: []const u32, _: u32, _: []const geometry.PixelRect) !void {}

    /// The headless backend has no clipboard; paste reads as empty and copy
    /// is a no-op, which keeps widgets testable without a display.
    pub fn clipboardRead(_: *Window, _: []u8) []const u8 {
        return "";
    }

    pub fn clipboardWrite(_: *Window, _: []const u8) void {}
};
