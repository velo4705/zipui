//! Benchmark dashboard, drawn with ziPUI itself from bench/results.csv.
//!
//! `zig build run-bench-charts`
//! `ZIPUI_HEADLESS=1 ZIPUI_DUMP=/tmp/bench.ppm zig build run-bench-charts`

const std = @import("std");
const zipui = @import("zipui");

const Entry = struct {
    section: []const u8,
    label: []const u8,
    value: f32,
    unit: []const u8,
};

const Data = struct {
    entries: [64]Entry = undefined,
    len: usize = 0,

    fn slice(self: *const Data) []const Entry {
        return self.entries[0..self.len];
    }

    fn maxOf(self: *const Data, section: []const u8) f32 {
        var m: f32 = 0;
        for (self.slice()) |e| {
            if (std.mem.eql(u8, e.section, section)) m = @max(m, e.value);
        }
        return m;
    }
};

fn parseData(buf: []const u8) Data {
    var d: Data = .{};
    var lines = std.mem.splitScalar(u8, buf, '\n');
    _ = lines.next(); // header
    while (lines.next()) |line| {
        if (line.len == 0 or d.len == d.entries.len) continue;
        var it = std.mem.splitScalar(u8, line, ',');
        const section = it.next() orelse continue;
        const label = it.next() orelse continue;
        const value_s = it.next() orelse continue;
        const unit = it.next() orelse continue;
        const value = std.fmt.parseFloat(f32, value_s) catch continue;
        d.entries[d.len] = .{ .section = section, .label = label, .value = value, .unit = unit };
        d.len += 1;
    }
    return d;
}

fn formatValue(buf: []u8, e: Entry) []const u8 {
    if (std.mem.eql(u8, e.unit, "Mpx/s")) return std.fmt.bufPrint(buf, "{d:.0} {s}", .{ e.value, e.unit }) catch "";
    if (std.mem.eql(u8, e.unit, "ms")) {
        if (e.value < 0.01) return std.fmt.bufPrint(buf, "{d:.4} {s}", .{ e.value, e.unit }) catch "";
        return std.fmt.bufPrint(buf, "{d:.2} {s}", .{ e.value, e.unit }) catch "";
    }
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ e.value, e.unit }) catch "";
}

fn barRow(ui: *zipui.Context, e: Entry, max_v: f32, color: zipui.Color, id: u64) void {
    _ = id;
    const t = ui.theme;
    const r = ui.allocate(null, 24);
    ui.textAt(.{ .x = r.x, .y = r.y + 3 }, e.label, .{ .color = t.text_muted });

    const label_w: f32 = 200;
    const value_w: f32 = 112;
    const track_x = r.x + label_w;
    const track_w = @max(10, r.w - label_w - value_w);
    ui.roundedRect(.{ .x = track_x, .y = r.y + 7, .w = track_w, .h = 10 }, 5, t.surface_active, null);
    const frac = if (max_v > 0) std.math.clamp(e.value / max_v, 0, 1) else 0;
    if (frac > 0) {
        ui.roundedGradient(.{
            .x = track_x,
            .y = r.y + 7,
            .w = @max(10, track_w * frac),
            .h = 10,
        }, 5, color, color.withAlpha(180), null);
    }

    var buf: [48]u8 = undefined;
    const value_text = formatValue(&buf, e);
    ui.textAt(.{ .x = r.right() - value_w + 4, .y = r.y + 3 }, value_text, .{ .color = t.text });
}

fn panel(ui: *zipui.Context, data: *const Data, section: []const u8, title: []const u8, color: zipui.Color, width: f32, id_base: u64) void {
    const card = ui.card(.{ .width = width, .height = 250, .padding = .all(16), .gap = 6 });
    defer card.end();
    _ = ui.text(title, .{ .scale = 2, .color = ui.theme.text, .id = id_base });

    const max_v = data.maxOf(section);
    var row_id = id_base + 1;
    for (data.slice()) |e| {
        if (!std.mem.eql(u8, e.section, section)) continue;
        barRow(ui, e, max_v, color, row_id);
        row_id += 1;
    }
}

const PanelSpec = struct {
    section: []const u8,
    title: []const u8,
    color: zipui.Color,
};

pub fn main(init: std.process.Init) !void {
    const headless = init.environ_map.get("ZIPUI_HEADLESS") != null;
    var app = try zipui.App.init(init.gpa, init.io, .{
        .theme = zipui.Theme.dark,
        .window = .{
            .title = "ZiPUI Benchmarks",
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

    var data = parseData(@embedFile("results.csv"));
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
        _ = ui.text("ZiPUI Benchmarks", .{ .scale = 3, .color = t.text, .id = 1 });
        _ = ui.badge("CPU only", .{ .id = 2 });
        _ = ui.spacerTo(430);
        const note = ui.column(.{ .width = 420, .gap = 2 });
        defer note.end();
        _ = ui.text("Raster in ReleaseFast - demos in ReleaseSmall", .{ .color = t.text_muted, .id = 3 });
        _ = ui.textFmt("Font: {s}  |  47 tests pass", .{zipui.font_family}, .{ .color = t.text_muted, .id = 4 });
    }

    const specs = [_]PanelSpec{
        .{ .section = "raster", .title = "Rasterizer throughput", .color = t.accent },
        .{ .section = "scaling", .title = "Fill time by resolution", .color = t.success },
        .{ .section = "binary", .title = "Binary size", .color = t.warning },
        .{ .section = "rss", .title = "Resident memory", .color = t.danger },
        .{ .section = "startup", .title = "Cold start + first frame", .color = t.accent_hover },
        .{ .section = "text", .title = "Text and damage", .color = t.success },
    };

    const gap: f32 = 14;
    var i: usize = 0;
    while (i < specs.len) : (i += 2) {
        const row = ui.row(.{ .height = 250, .gap = gap });
        defer row.end();
        const width = (ui.availableWidth() - gap) / 2;
        panel(ui, data, specs[i].section, specs[i].title, specs[i].color, width, 100 + i * 10);
        panel(ui, data, specs[i + 1].section, specs[i + 1].title, specs[i + 1].color, width, 101 + i * 10);
    }

    _ = ui.text("Measured on this Linux/X11 machine  |  idle CPU: 0 ticks  |  4K solid fill is memory-bandwidth bound  |  no GPU involved", .{
        .color = t.text_muted,
        .id = 90,
    });
}
