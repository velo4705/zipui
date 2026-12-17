//! Golden-image tests: canonical scenes rendered through the real widget and
//! rasterizer path, asserted against exact pixel hashes.
//!
//! A hash catches any layout, clipping or blending change - intentional ones
//! are updated by rerunning the test and copying the reported value. Each
//! scene also asserts that it actually painted something (a hash alone would
//! happily lock in an all-background frame).

const std = @import("std");
const context_mod = @import("context.zig");
const color = @import("color.zig");
const geometry = @import("geometry.zig");
const rasterizer = @import("render/rasterizer.zig");

const Context = context_mod.Context;
const Color = color.Color;
const Theme = color.Theme;

const Scene = struct {
    name: []const u8,
    width: u32,
    height: u32,
    theme: Theme,
    build: *const fn (*Context) void,
    hash: u64,
    /// Minimum fraction of pixels that must differ from the clear color.
    min_coverage: f32 = 0.05,
};

fn renderScene(scene: Scene) !u64 {
    var ctx = Context.init(std.testing.allocator, .{ .width = scene.width, .height = scene.height }, scene.theme);
    defer ctx.deinit();
    ctx.beginFrame();
    scene.build(&ctx);
    const commands = try ctx.endFrame();

    const pixels = try std.testing.allocator.alloc(u32, scene.width * scene.height);
    defer std.testing.allocator.free(pixels);
    @memset(pixels, scene.theme.background.toU32());
    const surface = rasterizer.Surface.init(pixels, scene.width, scene.height);
    rasterizer.render(surface, commands);
    ctx.finishFrame();

    var painted: usize = 0;
    for (pixels) |p| {
        if (p != scene.theme.background.toU32()) painted += 1;
    }
    const coverage = @as(f32, @floatFromInt(painted)) / @as(f32, @floatFromInt(pixels.len));
    if (coverage < scene.min_coverage) {
        std.debug.print("golden scene '{s}' only painted {d:.1}% of the canvas\n", .{ scene.name, coverage * 100 });
        return error.SceneTooEmpty;
    }
    return std.hash.Wyhash.hash(0x901d, std.mem.sliceAsBytes(pixels));
}

fn sceneButtons(ui: *Context) void {
    const t = ui.theme;
    const col = ui.column(.{ .padding = .all(14), .gap = 8, .width = 220 });
    defer col.end();
    _ = ui.text("Buttons", .{ .scale = 2, .color = t.text, .id = 1 });
    _ = ui.button("Primary", .{ .id = 2 });
    _ = ui.button("Secondary", .{ .id = 3, .variant = .secondary });
    _ = ui.button("Ghost", .{ .id = 4, .variant = .ghost });
    _ = ui.button("Danger", .{ .id = 5, .variant = .danger });
    _ = ui.badge("badge", .{ .id = 6 });
}

fn sceneSelection(ui: *Context) void {
    const t = ui.theme;
    const col = ui.column(.{ .padding = .all(14), .gap = 8 });
    defer col.end();
    _ = ui.text("Text selection", .{ .scale = 2, .color = t.text, .id = 10 });
    var buf: [32]u8 = undefined;
    @memcpy(buf[0..12], "hello world!");
    var len: usize = 12;
    // Focus at the end, then extend a selection over "world".
    ui.input.apply(.{ .mouse_down = .{ .pos = .{ .x = 160, .y = 60 }, .button = .left } });
    for (0..5) |_| {
        ui.input.apply(.{ .key_down = .{ .key = .left, .mods = .{ .shift = true } } });
    }
    _ = ui.textInput(.{ .id = 11, .buffer = &buf, .length = &len, .width = 240 });
}

fn sceneClips(ui: *Context) void {
    const t = ui.theme;
    const outer = ui.allocate(260, 140);
    ui.roundedRect(outer, 10, t.surface, .{ .width = 1, .color = t.border });
    ui.pushClip(.{ .x = outer.x + 10, .y = outer.y + 10, .w = outer.w - 20, .h = outer.h - 20 });
    ui.pushClip(.{ .x = outer.x + 30, .y = outer.y + 30, .w = 120, .h = 44 });
    ui.fill(outer, t.accent.withAlpha(80));
    ui.textAt(.{ .x = outer.x + 20, .y = outer.y + 38 }, "text clipped by two nested pushClip scopes", .{ .color = t.text });
    ui.roundedRect(.{ .x = outer.x + 40, .y = outer.y + 50, .w = 180, .h = 60 }, 12, t.danger, null);
    ui.popClip();
    ui.popClip();
}

fn sceneTheme(ui: *Context) void {
    const t = ui.theme;
    const card = ui.card(.{ .width = 300, .height = 170, .padding = .all(18), .gap = 8 });
    defer card.end();
    _ = ui.text("Custom theme", .{ .scale = 2, .color = t.text, .id = 20 });
    _ = ui.text("Nord palette through the same widgets.", .{ .color = t.text_muted, .id = 21 });
    _ = ui.badge("accent", .{ .id = 22, .fill = t.accent.withAlpha(40), .text_color = t.accent });
    _ = ui.button("Action", .{ .id = 23 });
    _ = ui.separator();
    _ = ui.text("shadow, radius, border", .{ .color = t.text_muted, .id = 24 });
}

fn sceneModal(ui: *Context) void {
    const t = ui.theme;
    const vp = ui.viewport();
    // Background content.
    const col = ui.column(.{ .padding = .all(16), .gap = 6 });
    defer col.end();
    for (0..8) |i| {
        _ = ui.textFmt("background row {d} - under the modal", .{i}, .{ .color = t.text_muted, .id = 30 + i });
    }
    // Scrim + dialog, drawn after the content.
    ui.fill(vp, Color.rgba(0, 0, 0, 130));
    const dialog = geometry.Rect{ .x = (vp.w - 320) / 2, .y = (vp.h - 170) / 2, .w = 320, .h = 170 };
    ui.shadowRect(dialog, 14, .{ .offset = .{ .x = 0, .y = 12 }, .blur = 28, .color = t.shadow });
    ui.roundedRect(dialog, 14, t.surface, .{ .width = 1, .color = t.border });
    ui.textAt(.{ .x = dialog.x + 18, .y = dialog.y + 16 }, "Confirm", .{ .scale = 2, .color = t.text });
    ui.textAt(.{ .x = dialog.x + 18, .y = dialog.y + 54 }, "This overlay must sit above the list.", .{ .color = t.text_muted });
    _ = ui.textFmt("modal at {d}x{d}", .{ @as(u32, @intFromFloat(vp.w)), @as(u32, @intFromFloat(vp.h)) }, .{
        .color = t.text_muted,
        .id = 40,
    });
}

fn sceneWrappedScroll(ui: *Context) void {
    const t = ui.theme;
    const col = ui.column(.{ .padding = .all(12), .gap = 8, .width = 280 });
    defer col.end();
    _ = ui.text("Wrapped text", .{ .scale = 2, .color = t.text, .id = 50 });
    _ = ui.textWrapped(
        "The quick brown fox jumps over the lazy dog while the rasterizer clips every line to the available width.",
        .{ .color = t.text_muted, .id = 51 },
    );
    // Scroll a short viewport so the golden frame shows the offset and the bar.
    ui.input.apply(.{ .scroll = .{ .y = 2 } });
    ui.input.mouse = .{ .x = 20, .y = 120 };
    const area = ui.beginScroll(.{ .id = 52, .height = 70 });
    defer area.end();
    for (0..10) |i| {
        _ = ui.textFmt("scrollable row {d}", .{i}, .{ .color = t.text, .id = 60 + i });
    }
}

const scenes = [_]Scene{
    .{ .name = "buttons", .width = 260, .height = 210, .theme = Theme.dark, .build = sceneButtons, .hash = 0x20439737a6de64d1 },
    .{ .name = "selection", .width = 300, .height = 100, .theme = Theme.dark, .build = sceneSelection, .hash = 0x8160e18686f21ed4, .min_coverage = 0.02 },
    .{ .name = "nested-clips", .width = 300, .height = 180, .theme = Theme.dark, .build = sceneClips, .hash = 0x55f93247ef2135f2 },
    .{ .name = "custom-theme", .width = 360, .height = 220, .theme = Theme.nord, .build = sceneTheme, .hash = 0x3f50430a8acc27a3 },
    .{ .name = "modal", .width = 420, .height = 260, .theme = Theme.dark, .build = sceneModal, .hash = 0x1fc961b1ae0b8986 },
    .{ .name = "wrapped-scroll", .width = 320, .height = 300, .theme = Theme.dark, .build = sceneWrappedScroll, .hash = 0x3e06da14d3c6e670 },
};

test "golden scenes match their pixel hashes" {
    for (scenes) |scene| {
        const got = try renderScene(scene);
        std.testing.expectEqual(scene.hash, got) catch |err| {
            std.debug.print("golden '{s}': expected 0x{x}, found 0x{x}\n", .{ scene.name, scene.hash, got });
            return err;
        };
    }
}
