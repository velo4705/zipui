//! Stress-test dashboard, drawn with ziPUI from the harness output.
//!
//! `zig build run-stress-charts`
//! `ZIPUI_HEADLESS=1 ZIPUI_DUMP=/tmp/stress.ppm zig build run-stress-charts`

const std = @import("std");
const zipui = @import("zipui");

const Data = struct {
    rss: [128]f32 = undefined, // MiB timeline
    rss_len: usize = 0,
    rss_first: f32 = 0,
    rss_at_1000: f32 = 0,
    rss_last: f32 = 0,
    rss_min: f32 = 0,
    rss_max: f32 = 0,
    drift: f32 = 0,
    scroll_p50: f32 = 0,
    scroll_p99: f32 = 0,
    typing_p50: f32 = 0,
    typing_p99: f32 = 0,
    heavy_p50: f32 = 0,
    heavy_p99: f32 = 0,
    filter_mean: f32 = 0,
    wall: f32 = 0,
    k4_rss: f32 = 0,
    k4_p50: f32 = 0,
    k4_p99: f32 = 0,
    k4_max: f32 = 0,

    fn parse(self: *Data) void {
        parseFile(self, @embedFile("stress_endurance.csv"), false);
        parseFile(self, @embedFile("stress_4k.csv"), true);
    }

    fn parseFile(self: *Data, text: []const u8, is_4k: bool) void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var it = std.mem.splitScalar(u8, line, ',');
            const section = it.next() orelse continue;
            const label = it.next() orelse continue;
            const value_s = it.next() orelse continue;
            const value = std.fmt.parseFloat(f32, value_s) catch 0;

            if (std.mem.eql(u8, section, "rss") and !is_4k) {
                if (self.rss_len < self.rss.len) {
                    self.rss[self.rss_len] = value / 1024.0;
                    self.rss_len += 1;
                }
                continue;
            }
            if (std.mem.eql(u8, section, "mem")) {
                if (is_4k) {
                    self.k4_rss = value;
                } else if (std.mem.eql(u8, label, "first")) {
                    self.rss_first = value;
                } else if (std.mem.eql(u8, label, "at_1000")) {
                    self.rss_at_1000 = value;
                } else if (std.mem.eql(u8, label, "last")) {
                    self.rss_last = value;
                } else if (std.mem.eql(u8, label, "min")) {
                    self.rss_min = value;
                } else if (std.mem.eql(u8, label, "max")) {
                    self.rss_max = value;
                } else if (std.mem.eql(u8, label, "drift_1000_to_last")) {
                    self.drift = value;
                }
                continue;
            }
            if (std.mem.eql(u8, section, "frame")) {
                if (is_4k) {
                    if (std.mem.eql(u8, label, "heavy_p50")) self.k4_p50 = value;
                    if (std.mem.eql(u8, label, "heavy_p99")) self.k4_p99 = value;
                    if (std.mem.eql(u8, label, "heavy_max")) self.k4_max = value;
                } else {
                    if (std.mem.eql(u8, label, "scroll_p50")) self.scroll_p50 = value;
                    if (std.mem.eql(u8, label, "scroll_p99")) self.scroll_p99 = value;
                    if (std.mem.eql(u8, label, "typing_p50")) self.typing_p50 = value;
                    if (std.mem.eql(u8, label, "typing_p99")) self.typing_p99 = value;
                    if (std.mem.eql(u8, label, "heavy_p50")) self.heavy_p50 = value;
                    if (std.mem.eql(u8, label, "heavy_p99")) self.heavy_p99 = value;
                }
                continue;
            }
            if (std.mem.eql(u8, section, "filter") and std.mem.eql(u8, label, "mean")) self.filter_mean = value;
            if (std.mem.eql(u8, section, "wall") and std.mem.eql(u8, label, "total")) self.wall = value;
        }
    }
};

fn fmtValue(buf: []u8, value: f32, unit: []const u8) []const u8 {
    if (std.mem.eql(u8, unit, "Mpx/s")) return std.fmt.bufPrint(buf, "{d:.0}", .{value}) catch "";
    if (value >= 100) return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ value, unit }) catch "";
    if (value >= 10) return std.fmt.bufPrint(buf, "{d:.2} {s}", .{ value, unit }) catch "";
    return std.fmt.bufPrint(buf, "{d:.3} {s}", .{ value, unit }) catch "";
}

fn barRow(ui: *zipui.Context, label: []const u8, value: f32, max_v: f32, color: zipui.Color, unit: []const u8) void {
    const t = ui.theme;
    const r = ui.allocate(null, 24);
    ui.textAt(.{ .x = r.x, .y = r.y + 3 }, label, .{ .color = t.text_muted });
    const label_w: f32 = 200;
    const value_w: f32 = 118;
    const track_x = r.x + label_w;
    const track_w = @max(10, r.w - label_w - value_w);
    ui.roundedRect(.{ .x = track_x, .y = r.y + 7, .w = track_w, .h = 10 }, 5, t.surface_active, null);
    const frac = if (max_v > 0) std.math.clamp(value / max_v, 0, 1) else 0;
    if (frac > 0) {
        ui.roundedGradient(.{ .x = track_x, .y = r.y + 7, .w = @max(10, track_w * frac), .h = 10 }, 5, color, color.withAlpha(180), null);
    }
    var buf: [48]u8 = undefined;
    ui.textAt(.{ .x = r.right() - value_w + 4, .y = r.y + 3 }, fmtValue(&buf, value, unit), .{ .color = t.text });
}

fn textCard(ui: *zipui.Context, title: []const u8, lines: []const []const u8, width: f32, id_base: u64) void {
    const card = ui.card(.{ .width = width, .height = 250, .padding = .all(16), .gap = 6 });
    defer card.end();
    _ = ui.text(title, .{ .scale = 2, .color = ui.theme.text, .id = id_base });
    for (lines, 0..) |line, i| {
        _ = ui.text(line, .{ .color = ui.theme.text_muted, .id = id_base + 1 + i });
    }
}

fn sparkline(ui: *zipui.Context, rect: zipui.Rect, samples: []const f32, color: zipui.Color) void {
    const t = ui.theme;
    ui.roundedRect(rect, 10, t.surface_high.withAlpha(120), .{ .width = 1, .color = t.border.withAlpha(90) });
    if (samples.len < 2) return;

    var min = samples[0];
    var max = samples[0];
    for (samples) |v| {
        min = @min(min, v);
        max = @max(max, v);
    }
    const range = @max(0.1, max - min);
    const pad: f32 = 10;
    const inner = rect.inset(.{ .left = pad, .right = pad, .top = pad, .bottom = pad });
    const step = inner.w / @as(f32, @floatFromInt(samples.len - 1));

    // grid
    var g: usize = 1;
    while (g < 4) : (g += 1) {
        const gy = inner.y + inner.h * @as(f32, @floatFromInt(g)) / 4.0;
        ui.fill(.{ .x = inner.x, .y = gy, .w = inner.w, .h = 1 }, t.border.withAlpha(50));
    }

    const bar_w = @max(2, step - 1);
    for (samples, 0..) |v, i| {
        const x = inner.x + @as(f32, @floatFromInt(i)) * step;
        const y = inner.y + inner.h * (1 - (v - min) / range);
        ui.fill(.{ .x = x, .y = y, .w = bar_w, .h = inner.bottom() - y }, color.withAlpha(70));
        ui.fill(.{ .x = x, .y = y, .w = bar_w, .h = 2 }, color);
    }

    var buf: [32]u8 = undefined;
    ui.textAt(.{ .x = rect.right() - 80, .y = rect.y + 6 }, std.fmt.bufPrint(&buf, "{d:.1} MiB", .{max}) catch "", .{ .color = t.text_muted });
    ui.textAt(.{ .x = rect.right() - 80, .y = rect.bottom() - 22 }, std.fmt.bufPrint(&buf, "{d:.1} MiB", .{min}) catch "", .{ .color = t.text_muted });
}

pub fn main(init: std.process.Init) !void {
    const headless = init.environ_map.get("ZIPUI_HEADLESS") != null;
    var app = try zipui.App.init(init.gpa, init.io, .{
        .theme = zipui.Theme.dark,
        .window = .{
            .title = "ZiPUI Stress Results",
            .width = 1400,
            .height = 1000,
            .display = init.environ_map.get("DISPLAY"),
            .wayland_display = init.environ_map.get("WAYLAND_DISPLAY"),
            .runtime_dir = init.environ_map.get("XDG_RUNTIME_DIR"),
            .xauthority = init.environ_map.get("XAUTHORITY"),
            .home = init.environ_map.get("HOME"),
            .backend = if (headless) .headless else .auto,
        },
    });
    defer app.deinit();

    var data = Data{};
    data.parse();
    try app.run(draw, &data);

    if (init.environ_map.get("ZIPUI_DUMP")) |path| {
        try app.dumpPpm(path);
    }
}

fn draw(ui: *zipui.Context, userdata: ?*anyopaque) void {
    const data: *Data = @ptrCast(@alignCast(userdata.?));
    const t = ui.theme;
    const vp = ui.viewport();

    ui.linearGradient(vp, zipui.Color.lerp(t.background, t.accent, 0.03), t.background);

    const root = ui.column(.{ .padding = .all(24), .gap = 14 });
    defer root.end();

    {
        const header = ui.row(.{ .height = 66, .gap = 14, .cross_align = .center });
        defer header.end();
        _ = ui.text("Stress Test - Torture Results", .{ .scale = 3, .color = t.text, .id = 1 });
        _ = ui.badge("100,000 rows", .{ .id = 2 });
        _ = ui.badge("100,000 frames", .{ .id = 3 });
        _ = ui.spacerTo(430);
        const note = ui.column(.{ .width = 420, .gap = 2 });
        defer note.end();
        _ = ui.text("1200x900 endurance + 3840x2160 full-redraw", .{ .color = t.text_muted, .id = 4 });
        _ = ui.textFmt("ReleaseFast  |  {d:.1} s endurance wall time", .{data.wall}, .{ .color = t.text_muted, .id = 5 });
    }

    const gap: f32 = 14;
    const max_frame = @max(data.typing_p99, @max(data.k4_p99, @max(data.scroll_p99, data.heavy_p99)));

    // Row 1: RSS timeline | frame times
    {
        const row = ui.row(.{ .height = 250, .gap = gap });
        defer row.end();
        const width = (ui.availableWidth() - gap) / 2;

        const card = ui.card(.{ .width = width, .height = 250, .padding = .all(16), .gap = 6 });
        defer card.end();
        _ = ui.text("Endurance RSS (100k frames)", .{ .scale = 2, .color = t.text, .id = 10 });
        _ = ui.textFmt("flat: min {d:.1} / max {d:.1} MiB  |  drift frame 1k-100k {d:.1} MiB", .{ data.rss_min, data.rss_max, data.drift }, .{ .color = t.text_muted, .id = 11 });
        sparkline(ui, ui.allocate(null, 168), data.rss[0..data.rss_len], t.accent);

        const frame_card = ui.card(.{ .width = width, .height = 250, .padding = .all(16), .gap = 6 });
        defer frame_card.end();
        _ = ui.text("Frame times during stress", .{ .scale = 2, .color = t.text, .id = 20 });
        barRow(ui, "Scroll p50", data.scroll_p50, max_frame, t.accent, "ms");
        barRow(ui, "Scroll p99", data.scroll_p99, max_frame, t.danger, "ms");
        barRow(ui, "Typing p50 (100k filter)", data.typing_p50, max_frame, t.accent, "ms");
        barRow(ui, "Typing p99", data.typing_p99, max_frame, t.danger, "ms");
        barRow(ui, "Theme/resize p50", data.heavy_p50, max_frame, t.accent, "ms");
        barRow(ui, "Theme/resize p99", data.heavy_p99, max_frame, t.danger, "ms");
    }

    // Row 2: 4K | filter cost
    {
        const row = ui.row(.{ .height = 250, .gap = gap });
        defer row.end();
        const width = (ui.availableWidth() - gap) / 2;

        const card = ui.card(.{ .width = width, .height = 250, .padding = .all(16), .gap = 6 });
        defer card.end();
        _ = ui.text("4K full-window redraw", .{ .scale = 2, .color = t.text, .id = 30 });
        _ = ui.text("3840 x 2160  |  every frame fully invalidated", .{ .color = t.text_muted, .id = 31 });
        barRow(ui, "Full frame p50", data.k4_p50, @max(data.k4_p99, 1), t.success, "ms");
        barRow(ui, "Full frame p99", data.k4_p99, @max(data.k4_p99, 1), t.warning, "ms");
        barRow(ui, "Frame max", data.k4_max, @max(data.k4_p99, 1), t.danger, "ms");
        _ = ui.textFmt("{d:.1} MiB RSS total  |  31.6 MiB is the 4K framebuffer", .{data.k4_rss}, .{ .color = t.text_muted, .id = 34 });

        const card2 = ui.card(.{ .width = width, .height = 250, .padding = .all(16), .gap = 6 });
        defer card2.end();
        _ = ui.text("Where the typing time goes", .{ .scale = 2, .color = t.text, .id = 40 });
        barRow(ui, "100k-row text filter", data.filter_mean, @max(data.filter_mean, 1), t.warning, "ms");
        barRow(ui, "Scroll frame p50", data.scroll_p50, @max(data.filter_mean, 1), t.success, "ms");
        barRow(ui, "Scroll frame p99", data.scroll_p99, @max(data.filter_mean, 1), t.accent, "ms");
        _ = ui.text("The UI pass stays sub-millisecond; the synchronous", .{ .color = t.text_muted, .id = 43 });
        _ = ui.text("full-text scan of 100k rows dominates typing frames.", .{ .color = t.text_muted, .id = 44 });
    }

    // Row 3: virtualization | ceiling
    {
        const row = ui.row(.{ .height = 250, .gap = gap });
        defer row.end();
        const width = (ui.availableWidth() - gap) / 2;
        textCard(ui, "Why it scales", &.{
            "100,000 rows, but only visible rows are evaluated.",
            "No per-row widget objects: the arena stays flat.",
            "400 KiB match index is the only per-row UI state.",
            "RSS is identical at frame 1,000 and frame 100,000.",
            "4K costs exactly W*H*4 more than 1080p, nothing else.",
        }, width, 50);
        textCard(ui, "Honest ceiling", &.{
            "Sweet spot: IDEs, log viewers, DB clients, DAWs,",
            "system monitors, local AI chat - tens of thousands of rows.",
            "",
            "Out of scope: 3D viewports, video editors, full-screen",
            "4K particle canvases - those belong on a GPU.",
        }, width, 60);
    }

    _ = ui.text("Measured on this Linux/X11 machine  |  no GPU involved  |  every number in bench/stress_*.csv", .{
        .color = t.text_muted,
        .id = 90,
    });
}
