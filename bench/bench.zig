//! Microbenchmarks for the ziPUI CPU rasterizer and damage tracker.
//!
//! Run in an optimized mode:
//!   zig build bench -Doptimize=ReleaseFast
//!
//! Output is CSV: `case,unit,value` with units `ms`, `mpx_s` or `kchar_s`.
//! `bench/collect.py` wraps this and adds binary size, RSS and startup numbers.

const std = @import("std");
const zipui = @import("zipui");
const Io = std.Io;

const Color = zipui.Color;
const Rect = zipui.Rect;
const DrawCommand = zipui.DrawCommand;
const Surface = zipui.Surface;
const rasterizer = zipui.rasterizer;

const screen_w = 3840;
const screen_h = 2160;

/// Keeps the renderer's writes observable.
var sink: u64 = 0;

const Case = struct {
    surface: Surface,
    commands: []const DrawCommand,

    fn run(self: Case) void {
        rasterizer.render(self.surface, self.commands);
        sink ^= self.surface.pixels[0] ^ self.surface.pixels[self.surface.pixels.len / 2];
    }
};

const DamageCase = struct {
    tracker: zipui.DirtyRectTracker,

    fn run(self: *DamageCase) void {
        self.tracker.reset();
        var i: i32 = 0;
        while (i < 100) : (i += 1) {
            self.tracker.mark(.{ .x = @mod(i * 37, 1800), .y = @mod(i * 53, 1000), .w = 40, .h = 30 });
        }
        sink ^= self.tracker.items().len;
    }
};

fn measure(io: Io, iters: usize, comptime func: anytype, args: anytype) !f64 {
    @call(.auto, func, args); // warm up caches and branch predictors
    const t0 = Io.Timestamp.now(io, .awake);
    for (0..iters) |_| {
        @call(.auto, func, args);
    }
    const t1 = Io.Timestamp.now(io, .awake);
    const ns: f64 = @floatFromInt(t1.nanoseconds - t0.nanoseconds);
    return ns / @as(f64, @floatFromInt(iters));
}

fn emit(out: *Io.Writer, name: []const u8, ns: f64, pixels: u64) !void {
    const ms = ns / std.time.ns_per_ms;
    try out.print("{s},ms,{d:.4}\n", .{ name, ms });
    if (pixels > 0) {
        try out.print("{s},mpx_s,{d:.1}\n", .{ name, @as(f64, @floatFromInt(pixels)) / ms / 1000.0 });
    }
}

fn emitText(out: *Io.Writer, name: []const u8, ns: f64, chars: usize) !void {
    const ms = ns / std.time.ns_per_ms;
    try out.print("{s},ms,{d:.4}\n", .{ name, ms });
    // chars per ms == kchars per second
    try out.print("{s},kchar_s,{d:.1}\n", .{ name, @as(f64, @floatFromInt(chars)) / ms });
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var out_buf: [8192]u8 = undefined;
    var fw = Io.File.Writer.init(.stdout(), io, &out_buf);
    const out = &fw.interface;

    const pixels = try gpa.alloc(u32, screen_w * screen_h);
    defer gpa.free(pixels);
    @memset(pixels, 0xff000000);

    const layer = try gpa.alloc(u32, 1920 * 1080);
    defer gpa.free(layer);
    @memset(layer, 0xff203040);

    const s720 = Surface.initStrided(pixels, 1280, 720, screen_w);
    const s1080 = Surface.initStrided(pixels, 1920, 1080, screen_w);
    const s1440 = Surface.initStrided(pixels, 2560, 1440, screen_w);
    const s2160 = Surface.init(pixels, screen_w, screen_h);
    const s700 = Surface.initStrided(pixels, 700, 700, screen_w);

    // -- opaque fill, by resolution ---------------------------------------
    const cmd720 = [_]DrawCommand{.{ .rect = .{ .rect = Rect.init(0, 0, 1280, 720), .color = Color.hex(0x336699) } }};
    const cmd1080 = [_]DrawCommand{.{ .rect = .{ .rect = Rect.init(0, 0, 1920, 1080), .color = Color.hex(0x336699) } }};
    const cmd1440 = [_]DrawCommand{.{ .rect = .{ .rect = Rect.init(0, 0, 2560, 1440), .color = Color.hex(0x336699) } }};
    const cmd2160 = [_]DrawCommand{.{ .rect = .{ .rect = Rect.init(0, 0, screen_w, screen_h), .color = Color.hex(0x336699) } }};

    try emit(out, "fill_720p", try measure(io, 40, Case.run, .{Case{ .surface = s720, .commands = &cmd720 }}), 1280 * 720);
    try emit(out, "fill_1080p", try measure(io, 40, Case.run, .{Case{ .surface = s1080, .commands = &cmd1080 }}), 1920 * 1080);
    try emit(out, "fill_1440p", try measure(io, 30, Case.run, .{Case{ .surface = s1440, .commands = &cmd1440 }}), 2560 * 1440);
    try emit(out, "fill_4k", try measure(io, 20, Case.run, .{Case{ .surface = s2160, .commands = &cmd2160 }}), screen_w * screen_h);

    // -- alpha blend -----------------------------------------------------
    const cmd_alpha = [_]DrawCommand{.{ .rect = .{
        .rect = Rect.init(0, 0, 1920, 1080),
        .color = Color.rgba(0x40, 0xc0, 0xff, 128),
    } }};
    try emit(out, "alpha_1080p", try measure(io, 40, Case.run, .{Case{ .surface = s1080, .commands = &cmd_alpha }}), 1920 * 1080);

    // -- SDF card --------------------------------------------------------
    const card_base: zipui.rasterizer.DrawCommand = .{ .rounded_rect_sdf = .{
        .rect = Rect.init(40, 40, 512, 512),
        .radius = 24,
        .fill = Color.hex(0x151b25),
        .gradient = .{ .top = Color.hex(0x1c2330), .bottom = Color.hex(0x11151e) },
        .border = .{ .width = 1, .color = Color.hex(0x28303e).withAlpha(110) },
        .shadow = .{ .offset = .{ .x = 0, .y = 10 }, .blur = 26, .color = Color.rgba(0, 0, 0, 110) },
        .rim = Color.rgba(255, 255, 255, 22),
    } };
    const cmd_card = [_]DrawCommand{card_base};
    try emit(out, "sdf_card_shadow", try measure(io, 40, Case.run, .{Case{ .surface = s700, .commands = &cmd_card }}), 512 * 512);

    var card_flat = card_base;
    card_flat.rounded_rect_sdf.shadow = null;
    const cmd_card_flat = [_]DrawCommand{card_flat};
    try emit(out, "sdf_card_flat", try measure(io, 40, Case.run, .{Case{ .surface = s700, .commands = &cmd_card_flat }}), 512 * 512);

    // -- gradients -------------------------------------------------------
    const cmd_grad = [_]DrawCommand{.{ .linear_gradient = .{
        .rect = Rect.init(0, 0, 1920, 1080),
        .from = Color.hex(0x0a0c10),
        .to = Color.hex(0x2a3350),
    } }};
    try emit(out, "gradient_linear_1080p", try measure(io, 30, Case.run, .{Case{ .surface = s1080, .commands = &cmd_grad }}), 1920 * 1080);

    const cmd_radial = [_]DrawCommand{.{ .radial_gradient = .{
        .rect = Rect.init(0, 0, 1920, 1080),
        .center = .{ .x = 960, .y = 540 },
        .radius = 700,
        .inner = Color.rgba(0x7c, 0x8c, 0xf8, 26),
        .outer = Color.rgba(0x7c, 0x8c, 0xf8, 0),
    } }};
    try emit(out, "gradient_radial_1080p", try measure(io, 20, Case.run, .{Case{ .surface = s1080, .commands = &cmd_radial }}), 1920 * 1080);

    // -- text ------------------------------------------------------------
    const body = "The quick brown fox jumps over the lazy dog. Pack my box with five dozen liquor jugs. 0123456789 Sphinx of black quartz, judge my vow.";
    const cmd_body = [_]DrawCommand{.{ .text = .{
        .pos = .{ .x = 20, .y = 20 },
        .text = body,
        .color = Color.white,
        .scale = 1,
    } }};
    try emitText(out, "text_body_128ch", try measure(io, 400, Case.run, .{Case{ .surface = s1080, .commands = &cmd_body }}), body.len);

    const heading = "Design UIs that feel instant.";
    const cmd_heading = [_]DrawCommand{.{ .text = .{
        .pos = .{ .x = 40, .y = 80 },
        .text = heading,
        .color = Color.white,
        .scale = 3,
    } }};
    try emitText(out, "text_heading_x3", try measure(io, 400, Case.run, .{Case{ .surface = s1080, .commands = &cmd_heading }}), heading.len);

    // -- cached layer blit -----------------------------------------------
    const cmd_image = [_]DrawCommand{.{ .image = .{
        .rect = Rect.init(0, 0, 1920, 1080),
        .pixels = layer,
        .stride = 1920,
    } }};
    try emit(out, "layer_blit_1080p", try measure(io, 50, Case.run, .{Case{ .surface = s1080, .commands = &cmd_image }}), 1920 * 1080);

    // -- damage tracking -------------------------------------------------
    var damage = DamageCase{ .tracker = zipui.DirtyRectTracker.init(.{ .x = 0, .y = 0, .w = 1920, .h = 1080 }) };
    damage.tracker.reset();
    const damage_ns = try measure(io, 2000, DamageCase.run, .{&damage});
    try out.print("dirty_100_rects,ms,{d:.6}\n", .{damage_ns / std.time.ns_per_ms});

    // -- static sizes ----------------------------------------------------
    try out.print("font_atlas,kib,{d:.1}\n", .{@as(f64, @floatFromInt(zipui.font_atlas_bytes)) / 1024.0});
    try out.print("draw_command,bytes,{d}\n", .{@sizeOf(zipui.DrawCommand)});
    try out.print("surface,bytes,{d}\n", .{@sizeOf(zipui.Surface)});
    try out.print("context,kib,{d:.1}\n", .{@as(f64, @floatFromInt(@sizeOf(zipui.Context))) / 1024.0});

    try out.flush();
    // Keep the sink alive across the whole run.
    std.mem.doNotOptimizeAway(sink);
}
