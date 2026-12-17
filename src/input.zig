//! Platform-neutral input events and the per-frame input snapshot.

const geometry = @import("geometry.zig");
const platform_event = @import("platform/event.zig");

pub const Vec2 = geometry.Vec2;
pub const Event = platform_event.Event;
pub const MouseButton = platform_event.MouseButton;
pub const Key = platform_event.Key;
pub const Modifiers = platform_event.Modifiers;
pub const KeyEvent = platform_event.KeyEvent;
pub const Preedit = platform_event.Preedit;

/// Input state visible to widgets during a frame.
///
/// `pressed`/`released`/`key_pressed` are edge flags: they are set by events
/// and cleared once the frame has been built. `mouse_down` is the level state.
pub const InputState = struct {
    mouse: Vec2 = .{ .x = -1, .y = -1 },
    mouse_down: bool = false,
    mouse_button: MouseButton = .left,
    pressed: bool = false,
    released: bool = false,
    /// Wheel movement accumulated for this frame, in notches.
    scroll: Vec2 = .{},
    key_pressed: ?KeyEvent = null,
    /// Every key-down edge in this event batch, in order. Text fields consume
    /// the whole queue; simple widgets can keep using `key_pressed`.
    key_queue: [32]KeyEvent = undefined,
    key_len: usize = 0,
    /// IME composition text. Level state: it stays until the platform sends a
    /// new (possibly empty) pre-edit event, and is never committed directly.
    preedit: Preedit = .{},

    pub fn apply(self: *InputState, ev: Event) void {
        switch (ev) {
            .mouse_move => |p| self.mouse = p,
            .mouse_leave => self.mouse = .{ .x = -1e6, .y = -1e6 },
            .mouse_down => |m| {
                self.mouse = m.pos;
                self.mouse_down = true;
                self.mouse_button = m.button;
                self.pressed = true;
            },
            .mouse_up => |m| {
                self.mouse = m.pos;
                self.mouse_down = false;
                self.mouse_button = m.button;
                self.released = true;
            },
            .scroll => |d| self.scroll = self.scroll.add(d),
            .key_down => |k| {
                self.key_pressed = k;
                if (self.key_len < self.key_queue.len) {
                    self.key_queue[self.key_len] = k;
                    self.key_len += 1;
                }
            },
            .preedit => |p| self.preedit = p,
            .key_up, .resize, .expose, .close => {},
        }
    }

    /// Clears one-shot edges. Called once the frame has been built.
    pub fn endFrame(self: *InputState) void {
        self.pressed = false;
        self.released = false;
        self.scroll = .{};
        self.key_pressed = null;
        self.key_len = 0;
    }

    pub fn keys(self: *const InputState) []const KeyEvent {
        return self.key_queue[0..self.key_len];
    }

    pub fn keyWasPressed(self: InputState, key: Key) bool {
        const k = self.key_pressed orelse return false;
        return std.meta.eql(k.key, key);
    }
};

const std = @import("std");

test "input edges and levels" {
    var in: InputState = .{};
    in.apply(.{ .mouse_down = .{ .pos = .{ .x = 10, .y = 20 }, .button = .left } });
    try std.testing.expect(in.mouse_down);
    try std.testing.expect(in.pressed);
    try std.testing.expectEqual(Vec2{ .x = 10, .y = 20 }, in.mouse);
    in.endFrame();
    try std.testing.expect(in.mouse_down);
    try std.testing.expect(!in.pressed);
    in.apply(.{ .mouse_up = .{ .pos = .{ .x = 11, .y = 21 }, .button = .left } });
    try std.testing.expect(!in.mouse_down);
    try std.testing.expect(in.released);
}
