//! "ZiPUI Studio" - a multi-theme dashboard built entirely from ziPUI
//! commands: gradient background and glows, SDF cards with shadows, a
//! navigation rail, stat meters, a hoverable component list, a type specimen
//! and a live theme switcher.
//!
//! `zig build run-gallery`
//! `ZIPUI_HEADLESS=1 ZIPUI_DUMP=/tmp/gallery.ppm zig build run-gallery`
//! `ZIPUI_THEME=Nord zig build run-gallery` (or ZIPUI_LIGHT=1)

const std = @import("std");
const zipui = @import("zipui");

const ThemeChoice = struct { name: []const u8, theme: zipui.Theme };

const theme_choices = [_]ThemeChoice{
    .{ .name = "Midnight", .theme = zipui.Theme.dark },
    .{ .name = "Daylight", .theme = zipui.Theme.light },
    .{ .name = "Nord", .theme = zipui.Theme.nord },
    .{ .name = "Rose", .theme = zipui.Theme.rose_pine },
    .{ .name = "Solar", .theme = zipui.Theme.solarized },
    .{ .name = "Mocha", .theme = zipui.Theme.catppuccin },
    .{ .name = "Paper", .theme = zipui.Theme.paper },
};

const Demo = struct {
    theme_index: usize = 0,
    applied_theme: usize = 0,
    active_nav: usize = 0,
    selected_component: usize = 0,
    selected_swatch: usize = 0,
    project: [48]u8 = undefined,
    project_len: usize = 0,
    search: [32]u8 = undefined,
    search_len: usize = 0,
};

const nav_labels = [_][]const u8{ "Overview", "Components", "Typography", "Color", "Layout", "Motion" };
const system_labels = [_][]const u8{ "Settings", "About" };

const components = [_]struct { name: []const u8, desc: []const u8, tag: []const u8, mark: []const u8 }{
    .{ .name = "Button", .desc = "4 variants, hover + press states", .tag = "core", .mark = "B" },
    .{ .name = "Card", .desc = "Auto-height container with SDF border", .tag = "core", .mark = "C" },
    .{ .name = "Gradient", .desc = "Linear + radial fills, SIMD spans", .tag = "new", .mark = "G" },
    .{ .name = "Text", .desc = "multi-resolution atlas, native scale", .tag = "core", .mark = "T" },
    .{ .name = "Badge", .desc = "Pill label with tracked content", .tag = "core", .mark = "P" },
};

pub fn main(init: std.process.Init) !void {
    const headless = init.environ_map.get("ZIPUI_HEADLESS") != null;
    var app = try zipui.App.init(init.gpa, init.io, .{
        .theme = zipui.Theme.dark,
        .window = .{
            .title = "ZiPUI Studio",
            .width = 1200,
            .height = 900,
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
    if (init.environ_map.get("ZIPUI_THEME")) |name| {
        var matched = false;
        for (theme_choices, 0..) |choice, i| {
            if (std.ascii.eqlIgnoreCase(choice.name, name)) {
                demo.theme_index = i;
                matched = true;
            }
        }
        if (!matched) {
            if (std.fmt.parseInt(usize, name, 10)) |i| {
                if (i < theme_choices.len) demo.theme_index = i;
            } else |_| {}
        }
    } else if (init.environ_map.get("ZIPUI_LIGHT") != null) {
        demo.theme_index = 1;
    }
    demo.applied_theme = demo.theme_index;

    const project_name = "ZiPUI Studio";
    @memcpy(demo.project[0..project_name.len], project_name);
    demo.project_len = project_name.len;
    if (init.environ_map.get("ZIPUI_SEARCH")) |q| {
        const n = @min(q.len, demo.search.len);
        @memcpy(demo.search[0..n], q[0..n]);
        demo.search_len = n;
    }
    try app.run(draw, &demo);

    if (init.environ_map.get("ZIPUI_DUMP")) |path| {
        try app.dumpPpm(path);
    }
}

// ---------------------------------------------------------------------------
// Reusable visual pieces
// ---------------------------------------------------------------------------

fn iconTile(ui: *zipui.Context, rect: zipui.Rect, mark: []const u8, color: zipui.Color) void {
    ui.roundedRect(rect, 8, color.withAlpha(38), .{ .width = 1, .color = color.withAlpha(70) });
    ui.textCentered(rect, mark, .{ .color = color });
}

fn navItem(ui: *zipui.Context, label: []const u8, active: bool, id: u64) bool {
    const t = ui.theme;
    const rect = ui.allocate(null, 36);
    const hovered = rect.contains(ui.input.mouse);
    const hover_t = ui.animate(id *% 0x9e37, if (hovered) 1 else 0, 120);
    ui.trackRect(id, rect, @as(u64, @intFromBool(hovered)) | (@as(u64, @intFromBool(active)) << 1) | (@as(u64, @intFromFloat(hover_t * 255)) << 2));

    if (active) {
        ui.roundedGradient(rect, 8, t.accent.withAlpha(40), t.accent.withAlpha(12), null);
        ui.roundedRect(.{ .x = rect.x, .y = rect.y + 8, .w = 3, .h = rect.h - 16 }, 1.5, t.accent, null);
    } else if (hover_t > 0.01) {
        ui.roundedRect(rect, 8, t.surface_hover.withAlpha(@intFromFloat(hover_t * 255)), null);
    }
    ui.textAt(
        .{ .x = rect.x + 14, .y = rect.y + (rect.h - 20) / 2 },
        label,
        .{ .color = if (active) t.text else zipui.Color.lerp(t.text_muted, t.text, hover_t) },
    );
    return hovered and ui.input.pressed and ui.input.mouse_button == .left;
}

fn themeChip(ui: *zipui.Context, rect: zipui.Rect, choice: ThemeChoice, active: bool, id: u64) bool {
    const t = ui.theme;
    const hovered = rect.contains(ui.input.mouse);
    const hover_t = ui.animate(id *% 0x9e37, if (hovered) 1 else 0, 120);
    ui.trackRect(id, rect, @as(u64, @intFromBool(hovered)) | (@as(u64, @intFromBool(active)) << 1) | (@as(u64, @intFromFloat(hover_t * 255)) << 2));

    if (active) {
        ui.roundedRect(rect, 8, choice.theme.accent.withAlpha(36), .{ .width = 1, .color = choice.theme.accent.withAlpha(90) });
    } else {
        ui.roundedRect(rect, 8, zipui.Color.lerp(t.surface.withAlpha(140), t.surface_hover, hover_t), null);
    }
    ui.roundedRect(.{ .x = rect.x + 8, .y = rect.y + rect.h / 2 - 4, .w = 8, .h = 8 }, 4, choice.theme.accent, null);
    ui.textAt(.{ .x = rect.x + 22, .y = rect.y + (rect.h - 20) / 2 }, choice.name, .{
        .color = if (active) t.text else zipui.Color.lerp(t.text_muted, t.text, hover_t),
    });
    return hovered and ui.input.pressed and ui.input.mouse_button == .left;
}

fn pillButton(ui: *zipui.Context, rect: zipui.Rect, label: []const u8, primary: bool, id: u64) bool {
    const t = ui.theme;
    const hovered = ui.hover(id, rect);
    const bg = if (primary)
        (if (hovered) t.accent_hover else t.accent)
    else if (hovered)
        t.surface_hover
    else
        zipui.Color.transparent;
    ui.roundedRect(rect, 10, bg, if (primary) null else .{
        .width = 1,
        .color = if (hovered) t.accent else t.border,
    });
    ui.textCentered(rect, label, .{ .color = if (primary) t.background else t.text });
    return hovered and ui.input.pressed and ui.input.mouse_button == .left;
}

fn statCard(ui: *zipui.Context, width: f32, label: []const u8, value: []const u8, fraction: f32, color: zipui.Color, id: u64) void {
    const t = ui.theme;
    const card = ui.card(.{ .width = width, .height = 112, .padding = .all(14), .gap = 4 });
    defer card.end();
    _ = ui.text(label, .{ .color = t.text_muted, .id = id });
    _ = ui.text(value, .{ .scale = 2, .color = t.text, .id = id + 1 });
    const track = ui.allocate(null, 8);
    ui.roundedRect(track, 4, t.surface_active, null);
    if (fraction > 0) {
        ui.roundedGradient(.{
            .x = track.x,
            .y = track.y,
            .w = track.w * std.math.clamp(fraction, 0, 1),
            .h = track.h,
        }, 4, color, color.withAlpha(190), null);
    }
}

fn componentRow(ui: *zipui.Context, item: @TypeOf(components[0]), selected: bool, id: u64) bool {
    const t = ui.theme;
    const rect = ui.allocate(null, 52);
    const hovered = rect.contains(ui.input.mouse);
    const hover_t = ui.animate(id *% 0x9e37, if (hovered) 1 else 0, 120);
    ui.trackRect(id, rect, @as(u64, @intFromBool(hovered)) | (@as(u64, @intFromBool(selected)) << 1) | (@as(u64, @intFromFloat(hover_t * 255)) << 2));

    if (selected) {
        ui.roundedRect(rect, 10, t.accent.withAlpha(24), .{ .width = 1, .color = t.accent.withAlpha(70) });
    } else if (hover_t > 0.01) {
        ui.roundedRect(rect, 10, t.surface_hover.withAlpha(@intFromFloat(hover_t * 255)), null);
    }

    iconTile(ui, .{ .x = rect.x + 8, .y = rect.y + 11, .w = 30, .h = 30 }, item.mark, if (selected) t.accent else t.text_muted);
    ui.textAt(.{ .x = rect.x + 50, .y = rect.y + 4 }, item.name, .{ .color = t.text });
    ui.textAt(.{ .x = rect.x + 50, .y = rect.y + 24 }, item.desc, .{ .color = t.text_muted });

    const tag_rect = zipui.Rect{ .x = rect.right() - 100, .y = rect.y + 14, .w = 50, .h = 24 };
    ui.roundedRect(tag_rect, 10, if (std.mem.eql(u8, item.tag, "new")) t.success.withAlpha(34) else t.surface_active, null);
    ui.textCentered(tag_rect, item.tag, .{ .color = if (std.mem.eql(u8, item.tag, "new")) t.success else t.text_muted });
    ui.textAt(.{ .x = rect.right() - 28, .y = rect.y + 14 }, ">", .{ .color = t.text_muted });

    return hovered and ui.input.pressed and ui.input.mouse_button == .left;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn swatch(ui: *zipui.Context, color: zipui.Color, round: bool, active: bool, id: u64) bool {
    const t = ui.theme;
    const rect = ui.allocate(26, 26);
    const hovered = rect.contains(ui.input.mouse);
    ui.trackRect(id, rect, @as(u64, @intFromBool(hovered)) | (@as(u64, @intFromBool(active)) << 1));

    if (active) {
        ui.roundedRect(.{ .x = rect.x - 3, .y = rect.y - 3, .w = rect.w + 6, .h = rect.h + 6 }, if (round) (rect.w + 6) / 2 else 10, .transparent, .{ .width = 1.5, .color = t.accent });
    }
    ui.roundedRect(rect, if (round) rect.w / 2 else 7, color, .{ .width = 1, .color = if (hovered) t.accent else t.border });
    return hovered and ui.input.pressed and ui.input.mouse_button == .left;
}

// ---------------------------------------------------------------------------
// Frame
// ---------------------------------------------------------------------------

fn draw(ui: *zipui.Context, userdata: ?*anyopaque) void {
    const demo: *Demo = @ptrCast(@alignCast(userdata.?));

    if (demo.applied_theme != demo.theme_index) {
        demo.applied_theme = demo.theme_index;
        ui.invalidateAll();
    }
    ui.theme = theme_choices[demo.theme_index].theme;
    const t = ui.theme;
    const vp = ui.viewport();

    // Layered background: a soft vertical gradient plus two radial glows,
    // rasterized once per theme/size and blitted as a single cached image.
    {
        var bg_sig = std.hash.Wyhash.init(0xb6);
        bg_sig.update(std.mem.asBytes(&demo.theme_index));
        bg_sig.update(std.mem.asBytes(&vp));
        const bg = ui.beginLayer(900, vp, bg_sig.final());
        defer bg.end();
        ui.linearGradient(vp, zipui.Color.lerp(t.background, t.accent, 0.04), t.background);
        ui.radialGradient(
            .{ .x = vp.w - 760, .y = -320, .w = 1200, .h = 1200 },
            .{ .x = vp.w - 140, .y = 220 },
            640,
            t.accent.withAlpha(26),
            t.accent.withAlpha(0),
        );
        ui.radialGradient(
            .{ .x = -360, .y = vp.h - 620, .w = 1000, .h = 1000 },
            .{ .x = 120, .y = vp.h - 120 },
            500,
            t.success.withAlpha(12),
            t.success.withAlpha(0),
        );
    }

    const shell = ui.row(.{ .width = vp.w, .height = vp.h, .gap = 0 });
    defer shell.end();

    // ---- navigation rail ---------------------------------------------
    {
        ui.pushClip(.{ .x = 0, .y = 0, .w = 236, .h = vp.h });
        const side = ui.column(.{
            .width = 236,
            .height = vp.h,
            .padding = .all(20),
            .gap = 6,
            .background = t.sidebar.withAlpha(248),
        });

        {
            const brand = ui.row(.{ .height = 46, .gap = 10, .cross_align = .center });
            defer brand.end();
            const logo = ui.allocate(32, 32);
            ui.roundedGradient(logo, 9, t.accent, t.accent_hover, null);
            ui.textCentered(logo, "Z", .{ .color = t.background });
            _ = ui.text("ZiPUI", .{ .scale = 2, .color = t.text, .id = 2 });
            _ = ui.badge("STUDIO", .{ .id = 3, .fill = t.surface_active, .text_color = t.text_muted });
        }

        _ = ui.text("PROJECT", .{ .color = t.text_muted, .id = 4 });
        _ = ui.textInput(.{
            .id = 5,
            .buffer = &demo.project,
            .length = &demo.project_len,
            .placeholder = "Project name",
        });

        _ = ui.text("WORKSPACE", .{ .color = t.text_muted, .id = 1 });
        for (nav_labels, 0..) |label, i| {
            if (navItem(ui, label, demo.active_nav == i, 10 + i)) demo.active_nav = i;
        }

        _ = ui.text("SYSTEM", .{ .color = t.text_muted, .id = 30 });
        for (system_labels, 0..) |label, i| {
            _ = navItem(ui, label, false, 40 + i);
        }

        _ = ui.text("APPEARANCE", .{ .color = t.text_muted, .id = 70 });
        {
            const grid = ui.column(.{ .gap = 6 });
            defer grid.end();
            var i: usize = 0;
            while (i < theme_choices.len) : (i += 2) {
                const row = ui.row(.{ .height = 28, .gap = 8 });
                defer row.end();
                const w = (ui.availableWidth() - 8) / 2;
                if (themeChip(ui, ui.allocate(w, 28), theme_choices[i], demo.theme_index == i, 200 + i)) {
                    demo.theme_index = i;
                    ui.requestRedraw();
                }
                if (i + 1 < theme_choices.len) {
                    if (themeChip(ui, ui.allocate(w, 28), theme_choices[i + 1], demo.theme_index == i + 1, 201 + i)) {
                        demo.theme_index = i + 1;
                        ui.requestRedraw();
                    }
                } else {
                    _ = ui.allocate(w, 28);
                }
            }
        }

        _ = ui.spacerTo(68 + 6);
        const status = ui.column(.{
            .width = ui.availableWidth(),
            .padding = .all(12),
            .gap = 4,
            .background = t.surface,
            .radius = 12,
            .border = .{ .width = 1, .color = t.border },
        });
        {
            const line = ui.row(.{ .height = 20, .gap = 8, .cross_align = .center });
            defer line.end();
            const dot = ui.allocate(10, 10);
            ui.roundedRect(dot, 5, t.success, null);
            _ = ui.text("Renderer online", .{ .color = t.text, .id = 50 });
        }
        _ = ui.text("0% idle CPU - poll()", .{ .color = t.text_muted, .id = 51 });
        status.end();
        side.end();
        ui.popClip();
    }

    ui.fill(.{ .x = 236, .y = 0, .w = 1, .h = vp.h }, t.border.withAlpha(150));

    // ---- main content --------------------------------------------------
    {
        const page = ui.column(.{
            .width = ui.availableWidth(),
            .height = vp.h,
            .padding = .all(22),
            .gap = 14,
        });
        defer page.end();

        // Top bar.
        {
            const bar = ui.row(.{ .height = 44, .gap = 10, .cross_align = .center });
            defer bar.end();
            _ = ui.text("Workspace", .{ .color = t.text_muted, .id = 60 });
            _ = ui.text("/", .{ .color = t.border, .id = 61 });
            _ = ui.text(nav_labels[demo.active_nav], .{ .color = t.text, .id = 62 });

            _ = ui.spacerTo(240 + 10 + 100 + 10 + 64 + 10);
            const search = ui.textInput(.{
                .id = 65,
                .buffer = &demo.search,
                .length = &demo.search_len,
                .placeholder = "Search",
                .width = 240,
                .height = 32,
                .left_pad = 28,
                .right_pad = 52,
            });
            // Magnifier mark and shortcut hint drawn over the field.
            ui.roundedRect(.{ .x = search.rect.x + 9, .y = search.rect.y + 10, .w = 12, .h = 12 }, 6, .transparent, .{ .width = 1.5, .color = t.text_muted });
            ui.roundedRect(.{ .x = search.rect.x + 20, .y = search.rect.y + 21, .w = 3, .h = 3 }, 1.5, t.text_muted, null);
            ui.roundedRect(.{ .x = search.rect.x + 22, .y = search.rect.y + 23, .w = 3, .h = 3 }, 1.5, t.text_muted, null);
            {
                const hint = zipui.Rect{ .x = search.rect.right() - 46, .y = search.rect.y + 6, .w = 38, .h = 20 };
                ui.roundedRect(hint, 6, t.surface_active, null);
                ui.textCentered(hint, "Ctrl K", .{ .color = t.text_muted });
            }

            if (ui.button(theme_choices[demo.theme_index].name, .{
                .id = 63,
                .variant = .secondary,
                .min_width = 100,
                .padding = .symmetric(14, 6),
            }).clicked) {
                demo.theme_index = (demo.theme_index + 1) % theme_choices.len;
                ui.requestRedraw();
            }
            _ = ui.button("New", .{ .id = 64, .variant = .primary, .min_width = 64, .padding = .symmetric(14, 6) });
        }

        // Hero.
        {
            const hero = ui.allocate(null, 186);
            ui.shadowRect(hero, 20, .{ .offset = .{ .x = 0, .y = 14 }, .blur = 30, .color = t.shadow });
            ui.roundedGradient(
                hero,
                20,
                zipui.Color.lerp(t.surface_high, t.accent, 0.30),
                zipui.Color.lerp(t.surface, t.accent, 0.03),
                .{ .width = 1, .color = t.accent.withAlpha(55) },
            );

            ui.pushClip(hero.inset(.all(18)));
            ui.radialGradient(
                hero,
                .{ .x = hero.right() - 130, .y = hero.y + 96 },
                340,
                t.accent.withAlpha(44),
                t.accent.withAlpha(0),
            );
            var i: u32 = 0;
            while (i < 5) : (i += 1) {
                const d: f32 = 320 - @as(f32, @floatFromInt(i)) * 38;
                ui.roundedRect(.{
                    .x = hero.right() - d / 2 - 60,
                    .y = hero.y + 96 - d / 2,
                    .w = d,
                    .h = d,
                }, d / 2, t.accent.withAlpha(6), null);
            }
            ui.roundedRect(.{ .x = hero.right() - 250, .y = hero.y - 30, .w = 280, .h = 280 }, 140, .transparent, .{ .width = 1, .color = t.accent.withAlpha(30) });
            ui.roundedRect(.{ .x = hero.right() - 200, .y = hero.y + 30, .w = 180, .h = 180 }, 90, .transparent, .{ .width = 1, .color = t.accent.withAlpha(22) });
            ui.popClip();

            ui.textAt(.{ .x = hero.x + 28, .y = hero.y + 22 }, "PHASE 1  |  DESIGN SYSTEM", .{ .color = t.accent });
            ui.textAt(.{ .x = hero.x + 28, .y = hero.y + 46 }, "Design UIs that feel instant.", .{
                .scale = 3,
                .color = t.text,
            });
            ui.textAt(.{ .x = hero.x + 28, .y = hero.y + 112 }, "Pure CPU rendering, native windows, zero GPU drivers.", .{
                .color = t.text_muted,
            });
            _ = pillButton(ui, .{ .x = hero.x + 28, .y = hero.bottom() - 48, .w = 142, .h = 34 }, "Start building", true, 70);
            _ = pillButton(ui, .{ .x = hero.x + 180, .y = hero.bottom() - 48, .w = 158, .h = 34 }, "View components", false, 71);
        }

        // Stats with meters.
        {
            const row = ui.row(.{ .height = 112, .gap = 14 });
            defer row.end();
            const w = (ui.availableWidth() - 28) / 3;
            statCard(ui, w, "Frame time", "0.8 ms", 0.42, t.warning, 80);
            statCard(ui, w, "Draw calls", "24", 0.24, t.success, 83);
            statCard(ui, w, "Memory", "3.5 MB", 0.62, t.accent, 86);
        }

        // Lower content.
        {
            const row = ui.row(.{ .height = 420, .gap = 14 });
            defer row.end();
            const left_w = ui.availableWidth() * 0.56;
            const right_w = ui.availableWidth() - left_w - 14;

            {
                const card = ui.card(.{ .width = left_w, .padding = .all(18), .gap = 8 });
                defer card.end();
                const needle = demo.search[0..demo.search_len];
                var match_count: usize = 0;
                for (components) |item| {
                    if (containsIgnoreCase(item.name, needle) or containsIgnoreCase(item.desc, needle)) match_count += 1;
                }
                {
                    const title = ui.row(.{ .height = 44, .gap = 10, .cross_align = .center });
                    defer title.end();
                    _ = ui.text("Component library", .{ .scale = 2, .color = t.text, .id = 90 });
                    var count_buf: [8]u8 = undefined;
                    const count_label = std.fmt.bufPrint(&count_buf, "{d}", .{match_count}) catch "?";
                    _ = ui.badge(count_label, .{ .id = 91 });
                }
                for (components, 0..) |item, i| {
                    if (!(containsIgnoreCase(item.name, needle) or containsIgnoreCase(item.desc, needle))) continue;
                    if (componentRow(ui, item, demo.selected_component == i, 100 + i)) demo.selected_component = i;
                }
                if (match_count == 0) {
                    _ = ui.text("No matching components", .{ .color = t.text_muted, .id = 96 });
                }
                _ = ui.spacerTo(21 + 6);
                _ = ui.text("All components are built from 5 draw commands", .{ .color = t.text_muted, .id = 95 });
            }

            {
                const card = ui.card(.{ .width = right_w, .padding = .all(18), .gap = 8 });
                defer card.end();
                _ = ui.text("Type & color", .{ .scale = 2, .color = t.text, .id = 110 });

                {
                    const specimen = ui.row(.{ .height = 80, .gap = 16, .cross_align = .center });
                    defer specimen.end();
                    _ = ui.text("Aa", .{ .scale = 4, .color = t.accent, .id = 111 });
                    const info = ui.column(.{ .width = 180, .gap = 2 });
                    defer info.end();
                    _ = ui.text(zipui.font_family, .{ .color = t.text, .id = 112 });
                    _ = ui.text("16/32/48 px, native scale", .{ .color = t.text_muted, .id = 113 });
                }

                _ = ui.separator();
                _ = ui.text("Display", .{ .scale = 3, .color = t.text, .id = 114 });
                _ = ui.text("Heading", .{ .scale = 2, .color = t.text, .id = 115 });
                _ = ui.text("Body copy stays crisp at 16 px.", .{ .color = t.text_muted, .id = 116 });

                _ = ui.separator();
                _ = ui.text("Current palette", .{ .color = t.text_muted, .id = 117 });
                {
                    const palette = ui.row(.{ .height = 32, .gap = 6, .cross_align = .center });
                    defer palette.end();
                    const colors = [_]zipui.Color{
                        t.accent, t.accent_hover, t.success,        t.warning,
                        t.danger, t.text_muted,   t.surface_active, t.border,
                    };
                    for (colors, 0..) |c, i| {
                        if (swatch(ui, c, i % 2 == 0, demo.selected_swatch == i, 130 + i)) demo.selected_swatch = i;
                    }
                }
            }
        }

        _ = ui.text("Phase 1 | X11 wire protocol | SIMD SDF rasterizer | dirty rects", .{
            .color = t.text_muted,
            .id = 120,
        });
    }
}
