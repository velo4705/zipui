//! Platform-neutral clipboard hook.
//!
//! `Context` holds an optional `Clipboard`; the `App` wires it to the active
//! window backend (X11 CLIPBOARD selection today, a no-op in headless mode).
//! Widgets only see `read`/`write`, so they stay testable without a display.

pub const Clipboard = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Copies the current clipboard text into `buf`, returning the used
        /// slice. Empty when the clipboard is unavailable or has no text.
        read: *const fn (ptr: *anyopaque, buf: []u8) []const u8,
        /// Publishes `text` as the current clipboard contents.
        write: *const fn (ptr: *anyopaque, text: []const u8) void,
    };

    pub fn read(self: Clipboard, buf: []u8) []const u8 {
        return self.vtable.read(self.ptr, buf);
    }

    pub fn write(self: Clipboard, text: []const u8) void {
        self.vtable.write(self.ptr, text);
    }
};
