//! Backend-neutral window events.
//!
//! Every platform backend translates its native event stream into this small
//! union. The rest of the framework (input state, app loop) never sees X11
//! keycodes, Wayland seats, or Win32 messages.

const geometry = @import("../geometry.zig");

pub const Vec2 = geometry.Vec2;
pub const PixelRect = geometry.PixelRect;
pub const Size = geometry.Size;

pub const MouseButton = enum(u8) {
    left = 1,
    middle = 2,
    right = 3,
};

pub const Key = union(enum) {
    escape,
    enter,
    space,
    tab,
    backspace,
    left,
    right,
    up,
    down,
    /// Printable ASCII character produced by the key.
    char: u8,
    /// Anything we do not translate yet, kept as the native keysym.
    unknown: u32,
};

/// Modifier state at the moment a key event was produced.
pub const Modifiers = struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
};

/// A key edge plus the modifiers held during it. Widgets use `mods` for
/// selection (shift) and the standard editing shortcuts (ctrl).
pub const KeyEvent = struct {
    key: Key,
    mods: Modifiers = .{},
};

pub const Event = union(enum) {
    /// Part (or all) of the window needs repainting.
    expose: PixelRect,
    /// The drawable size changed; the framebuffer must be reallocated.
    resize: Size,
    /// New pointer position, in window pixels.
    mouse_move: Vec2,
    /// Pointer left the window; hover states should clear.
    mouse_leave,
    mouse_down: struct { pos: Vec2, button: MouseButton },
    mouse_up: struct { pos: Vec2, button: MouseButton },
    /// Wheel movement in notches; positive y scrolls down.
    scroll: Vec2,
    key_down: KeyEvent,
    key_up: KeyEvent,
    /// The window is going away (close button, WM_DELETE_WINDOW, ...).
    close,
};
