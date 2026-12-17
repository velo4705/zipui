//! Application driver: owns the window, the framebuffer, the UI context and
//! the event loop.
//!
//! The loop is strictly event driven. With no input or animation it blocks in
//! `Window.nextEvent`, so an idle window uses zero CPU. After any event batch
//! the immediate-mode UI is rebuilt; if the widgets report no damage, nothing
//! is rasterized or presented.

const std = @import("std");
const Io = std.Io;
const geometry = @import("geometry.zig");
const color_mod = @import("color.zig");
const context_mod = @import("context.zig");
const input_mod = @import("input.zig");
const rasterizer = @import("render/rasterizer.zig");
const platform = @import("platform/window.zig");

pub const Context = context_mod.Context;
pub const Theme = color_mod.Theme;
pub const Size = geometry.Size;

pub const Options = struct {
    window: platform.Options = .{},
    theme: Theme = .dark,
};

/// User frame callback. `userdata` is whatever pointer was passed to `run`.
pub const FrameFn = *const fn (ui: *Context, userdata: ?*anyopaque) void;

pub const App = struct {
    gpa: std.mem.Allocator,
    io: Io,
    window: platform.Window,
    ctx: Context,
    pixels: []u32,
    width: u32,
    height: u32,

    pub fn init(gpa: std.mem.Allocator, io: Io, opts: Options) !App {
        var window = try platform.Window.init(gpa, io, opts.window);
        errdefer window.deinit();
        const window_size = window.size();
        const w = @max(1, window_size.width);
        const h = @max(1, window_size.height);
        const pixels = try gpa.alloc(u32, @as(usize, w) * h);
        @memset(pixels, opts.theme.background.toU32());
        return .{
            .gpa = gpa,
            .io = io,
            .window = window,
            .ctx = Context.init(gpa, .{ .width = w, .height = h }, opts.theme),
            .pixels = pixels,
            .width = w,
            .height = h,
        };
    }

    pub fn deinit(self: *App) void {
        self.ctx.deinit();
        self.window.deinit();
        self.gpa.free(self.pixels);
        self.* = undefined;
    }

    pub fn run(self: *App, frame_fn: FrameFn, userdata: ?*anyopaque) !void {
        // Widgets reach the platform clipboard through the context; the
        // pointer is only stable while `run` is on the stack.
        self.ctx.clipboard = .{ .ptr = self, .vtable = &clipboard_vtable };
        self.ctx.invalidateAll();
        var timeout_ms: i32 = -1;
        while (true) {
            if (self.window.nextEventTimeout(timeout_ms)) |first| {
                if (!self.handleEvent(first)) break;
                while (self.window.pollEvent()) |ev| {
                    if (!self.handleEvent(ev)) return;
                }
            } else if (timeout_ms < 0) {
                // A blocking wait failed; stop rather than spin.
                break;
            } else if (!self.ctx.animationsActive()) {
                // Spurious timeout with nothing to animate: block again.
                timeout_ms = -1;
                continue;
            }

            const now = std.Io.Timestamp.now(self.io, .awake);
            self.ctx.frame_time_ms = @as(f64, @floatFromInt(now.nanoseconds)) / std.time.ns_per_ms;

            // A frame may ask for one more pass (theme switches, future
            // animations). Edges are cleared between passes, so a click is
            // consumed exactly once. The cap prevents a runaway callback.
            var rebuilds: usize = 0;
            while (true) {
                self.ctx.beginFrame();
                frame_fn(&self.ctx, userdata);
                const commands = try self.ctx.endFrame();

                if (!self.ctx.dirty.isEmpty()) {
                    const surface = rasterizer.Surface.init(self.pixels, self.width, self.height);
                    rasterizer.renderRegions(surface, commands, self.ctx.dirty.items(), 0);
                    try self.window.present(self.pixels, self.width, self.ctx.dirty.items());
                }

                const wants_more = self.ctx.takeRedrawRequest() and rebuilds < 8;
                self.ctx.finishFrame();
                if (!wants_more) break;
                rebuilds += 1;
            }

            // Keep ticking at ~120 Hz while a hover/focus transition runs.
            timeout_ms = if (self.ctx.animationsActive()) 8 else -1;
        }
    }

    /// Returns false when the app should stop.
    fn handleEvent(self: *App, ev: input_mod.Event) bool {
        switch (ev) {
            .close => return false,
            .resize => |new_size| {
                self.resize(new_size) catch |err| {
                    std.debug.print("zipui: resize failed: {t}\n", .{err});
                    return false;
                };
            },
            .expose => |rect| self.ctx.invalidate(rect),
            .key_down => |kev| {
                self.ctx.input.apply(ev);
                // Escape is a universal "leave" affordance in the demo app.
                if (std.meta.activeTag(kev.key) == .escape) return false;
            },
            // Input edges are consumed by the next frame build.
            .mouse_move, .mouse_leave, .mouse_down, .mouse_up, .scroll, .key_up, .preedit => self.ctx.input.apply(ev),
        }
        return true;
    }

    fn resize(self: *App, new_size: Size) !void {
        const w = @max(1, new_size.width);
        const h = @max(1, new_size.height);
        if (w == self.width and h == self.height) return;
        self.pixels = try self.gpa.realloc(self.pixels, @as(usize, w) * h);
        @memset(self.pixels, self.ctx.theme.background.toU32());
        self.width = w;
        self.height = h;
        self.ctx.setViewport(.{ .width = w, .height = h });
    }

    pub fn size(self: *const App) Size {
        return .{ .width = self.width, .height = self.height };
    }

    /// Writes the current framebuffer as a binary PPM (P6). Handy for CI
    /// screenshots and for eyeballing the renderer without a display.
    pub fn dumpPpm(self: *App, path: []const u8) !void {
        var file = try Io.Dir.cwd().createFile(self.io, path, .{});
        defer file.close(self.io);

        var header_buf: [64]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buf, "P6\n{d} {d}\n255\n", .{ self.width, self.height });
        try file.writeStreamingAll(self.io, header);

        const row = try self.gpa.alloc(u8, @as(usize, self.width) * 3);
        defer self.gpa.free(row);
        var y: usize = 0;
        while (y < self.height) : (y += 1) {
            var x: usize = 0;
            while (x < self.width) : (x += 1) {
                const p = self.pixels[y * self.width + x];
                row[x * 3 + 0] = @intCast((p >> 16) & 0xff);
                row[x * 3 + 1] = @intCast((p >> 8) & 0xff);
                row[x * 3 + 2] = @intCast(p & 0xff);
            }
            try file.writeStreamingAll(self.io, row);
        }
    }
};

const clipboard_vtable = context_mod.Clipboard.VTable{
    .read = clipboardRead,
    .write = clipboardWrite,
};

fn clipboardRead(ptr: *anyopaque, buf: []u8) []const u8 {
    const self: *App = @ptrCast(@alignCast(ptr));
    return self.window.clipboardRead(buf);
}

fn clipboardWrite(ptr: *anyopaque, text: []const u8) void {
    const self: *App = @ptrCast(@alignCast(ptr));
    self.window.clipboardWrite(text);
}

const RedrawProbe = struct {
    calls: usize = 0,
    fn frame(ui: *Context, userdata: ?*anyopaque) void {
        const self: *RedrawProbe = @ptrCast(@alignCast(userdata.?));
        self.calls += 1;
        if (self.calls == 1) ui.requestRedraw();
        _ = ui.text("frame", .{ .id = 1 });
    }
};

test "redraw request rebuilds immediately instead of waiting for an event" {
    var probe: RedrawProbe = .{};
    var app = try App.init(std.testing.allocator, std.testing.io, .{
        .window = .{ .width = 96, .height = 64, .backend = .headless },
    });
    defer app.deinit();
    try app.run(RedrawProbe.frame, &probe);
    // One pass for the expose, one immediately requested pass, then close.
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
}
