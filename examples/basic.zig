//! Phase 1 demo: a styled card with a hover-reactive button and a click
//! counter. Run with `zig build run`; set ZIPUI_HEADLESS=1 on machines without
//! a display, and ZIPUI_DUMP=/tmp/frame.ppm to save the last frame.

const std = @import("std");
const zipui = @import("zipui");

const Demo = struct {
    clicks: u32 = 0,
};

pub fn main(init: std.process.Init) !void {
    const headless = init.environ_map.get("ZIPUI_HEADLESS") != null;
    var app = try zipui.App.init(init.gpa, init.io, .{
        .theme = zipui.Theme.dark,
        .window = .{
            .title = "ZiPUI - Phase 1",
            .width = 720,
            .height = 480,
            .display = init.environ_map.get("DISPLAY"),
            .wayland_display = init.environ_map.get("WAYLAND_DISPLAY"),
            .runtime_dir = init.environ_map.get("XDG_RUNTIME_DIR"),
            .xauthority = init.environ_map.get("XAUTHORITY"),
            .home = init.environ_map.get("HOME"),
            .backend = if (headless) .headless else .auto,
        },
    });
    defer app.deinit();

    var demo: Demo = .{};
    try app.run(draw, &demo);

    if (init.environ_map.get("ZIPUI_DUMP")) |path| {
        try app.dumpPpm(path);
    }
}

fn draw(ui: *zipui.Context, userdata: ?*anyopaque) void {
    const demo: *Demo = @ptrCast(@alignCast(userdata.?));
    const theme = ui.theme;
    const vp = ui.viewport();

    // Full-window background: always the first command, so every dirty region
    // is fully repainted when the display list is replayed for that region.
    ui.fill(vp, theme.background);

    // A faint accent bar at the top gives the window some depth without
    // needing a shadow pass.
    ui.fill(.{ .x = 0, .y = 0, .w = vp.w, .h = 2 }, theme.accent.withAlpha(180));

    const root = ui.column(.{
        .padding = .all(40),
        .gap = 14,
        .cross_align = .center,
    });
    defer root.end();

    _ = ui.text("ZiPUI", .{ .scale = 3, .color = theme.text, .id = 1 });
    _ = ui.text("zero-GPU, CPU-rendered native UI in Zig", .{ .color = theme.text_muted, .id = 2 });

    const card = ui.card(.{
        .width = 420,
        .padding = .all(26),
        .gap = 14,
    });
    defer card.end();

    _ = ui.text("Phase 1 - first pixel", .{ .scale = 2, .color = theme.accent, .id = 3 });
    _ = ui.text("X11 wire protocol  |  SIMD SDF rasterizer  |  dirty rects", .{
        .color = theme.text_muted,
        .id = 4,
    });
    _ = ui.separator();

    const button = ui.button("Click me", .{ .id = 5, .min_width = 140 });
    if (button.clicked) demo.clicks += 1;

    _ = ui.textFmt("Clicks: {d}", .{demo.clicks}, .{ .id = 6, .color = theme.text });

    // Hover feedback goes through the damage tracker: only this line and the
    // button repaint when the pointer enters or leaves.
    _ = ui.text(if (button.hovered) "pointer: inside button" else "pointer: outside", .{
        .id = 7,
        .color = if (button.hovered) theme.accent else theme.text_muted,
    });

    _ = ui.text("0% idle CPU - the event loop blocks in poll()", .{
        .color = theme.text_muted,
        .id = 8,
    });
}
