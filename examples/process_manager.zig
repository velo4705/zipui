//! Dogfood product: a Process & Port Manager.
//!
//! This is intentionally not a widget gallery. It is a stateful, multi-screen
//! desktop app that forces the pieces to interact: tab order and focus,
//! keyboard shortcuts, a selectable table, a draggable split pane, a
//! collapsible sidebar, a dropdown, a right-click context menu and a modal
//! dialog drawn above everything else - with input gating so clicks never
//! leak through a popup.
//!
//! Run:         zig build run-procs
//! Screenshot:  ZIPUI_HEADLESS=1 ZIPUI_DUMP=/tmp/procs.ppm zig build run-procs
//! Small window: resize interactively, or dump at 640x480 with ZIPUI_SIZE=640x480

const std = @import("std");
const zipui = @import("zipui");

const search_id: u64 = 0x5ea4c4;

const ProcState = enum { running, sleeping, zombie };

const Proc = struct {
    pid: u32,
    name: []const u8,
    user: []const u8,
    cpu: u32,
    mem_mb: u32,
    port: u16,
    state: ProcState,
    alive: bool = true,
};

const names = [_][]const u8{
    "postgres", "nginx",  "redis-server", "sshd",    "containerd",
    "zig",      "bun",    "node",         "python3", "ollama",
    "pipewire", "waybar", "Xorg",         "dbus",    "systemd",
};
const users = [_][]const u8{ "root", "nix", "postgres", "www-data", "redis" };

const theme_names = [_][]const u8{ "Midnight", "Daylight", "Nord", "Rose Pine", "Solarized", "Catppuccin", "Paper" };
const themes = [_]zipui.Theme{
    zipui.Theme.dark,
    zipui.Theme.light,
    zipui.Theme.nord,
    zipui.Theme.rose_pine,
    zipui.Theme.solarized,
    zipui.Theme.catppuccin,
    zipui.Theme.paper,
};

const Nav = enum { overview, processes, ports, settings };
const Popup = enum { none, themes, context };
const Modal = enum { none, about, kill };

const max_rows = 64;

const State = struct {
    gpa: std.mem.Allocator,
    procs: []Proc = &.{},
    filtered: []u32 = &.{},
    filtered_len: usize = 0,
    search: [64]u8 = undefined,
    search_len: usize = 0,
    selected: usize = 0,
    scroll: f32 = 0,
    nav: Nav = .processes,
    sidebar_open: bool = true,
    detail_w: f32 = 320,
    dragging: bool = false,
    popup: Popup = .none,
    popup_pos: zipui.Vec2 = .{},
    context_idx: usize = 0,
    modal: Modal = .none,
    kill_idx: usize = 0,
    theme_index: usize = 0,
    /// Per-visible-row text storage: draw commands outlive this function, so
    /// formatted row strings must live in the app state, not on the stack.
    row_bufs: [max_rows][160]u8 = undefined,
    copy_buf: [160]u8 = undefined,

    fn init(self: *State, gpa: std.mem.Allocator) !void {
        self.gpa = gpa;
        self.procs = try gpa.alloc(Proc, 420);
        self.filtered = try gpa.alloc(u32, self.procs.len);
        for (self.procs, 0..) |*p, i| {
            p.* = .{
                .pid = @intCast(1000 + (i * 37) % 60000),
                .name = names[i % names.len],
                .user = users[(i / 3) % users.len],
                .cpu = @intCast((i * 13) % 100),
                .mem_mb = @intCast(16 + (i * 53) % 800),
                .port = if (i % 5 == 4) 0 else @intCast(3000 + (i * 17) % 5000),
                .state = switch (i % 11) {
                    0 => .zombie,
                    1, 2, 3, 4 => .running,
                    else => .sleeping,
                },
            };
        }
        self.refilter();
    }

    fn deinit(self: *State) void {
        self.gpa.free(self.procs);
        self.gpa.free(self.filtered);
    }

    fn refilter(self: *State) void {
        const needle = self.search[0..self.search_len];
        var n: usize = 0;
        for (self.procs, 0..) |p, i| {
            if (!p.alive) continue;
            if (matches(p, needle)) {
                self.filtered[n] = @intCast(i);
                n += 1;
            }
        }
        self.filtered_len = n;
        if (self.filtered_len == 0) {
            self.selected = 0;
        } else {
            self.selected = @min(self.selected, self.filtered_len - 1);
        }
    }

    fn selectedProc(self: *const State) ?Proc {
        if (self.filtered_len == 0) return null;
        return self.procs[self.filtered[@min(self.selected, self.filtered_len - 1)]];
    }
};

fn matches(p: Proc, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (containsIgnoreCase(p.name, needle)) return true;
    if (containsIgnoreCase(p.user, needle)) return true;
    var buf: [16]u8 = undefined;
    const pid = std.fmt.bufPrint(&buf, "{d}", .{p.pid}) catch return false;
    return containsIgnoreCase(pid, needle);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn stateColor(t: zipui.Theme, state: ProcState) zipui.Color {
    return switch (state) {
        .running => t.success,
        .sleeping => t.text_muted,
        .zombie => t.warning,
    };
}

// ---------------------------------------------------------------------------
// Drawing
// ---------------------------------------------------------------------------

fn draw(ui: *zipui.Context, state: *State) void {
    ui.theme = themes[state.theme_index];
    const t = ui.theme;
    const vp = ui.viewport();
    ui.linearGradient(vp, zipui.Color.lerp(t.background, t.accent, 0.04), t.background);

    handleShortcuts(ui, state);

    // Top bar ---------------------------------------------------------------
    const top_h: f32 = 54;
    const status_h: f32 = 24;
    const sb_visible = state.sidebar_open and vp.w >= 800;
    const details_visible = vp.w >= 720;

    const show_badge = vp.w >= 800;
    const right_w: f32 = 240 + 10 + 110 + 10 + 32 + 10 + 56;
    {
        const bar = ui.row(.{ .height = top_h, .padding = .symmetric(16, 12), .gap = 10, .cross_align = .center });
        defer bar.end();
        _ = ui.text(if (vp.w >= 900) "Proc & Port Manager" else "ZiPUI", .{ .color = t.text, .id = 1 });
        if (show_badge) _ = ui.badge(ui.format("{d} processes", .{state.filtered_len}), .{ .id = 2 });
        _ = ui.spacerTo(right_w);
        const search = ui.textInput(.{
            .id = search_id,
            .buffer = &state.search,
            .length = &state.search_len,
            .placeholder = "Filter name, user, pid",
            .width = 240,
            .height = 30,
        });
        if (search.changed) {
            state.refilter();
            state.scroll = 0;
        }
        if (ui.button(theme_names[state.theme_index], .{
            .id = 3,
            .variant = .secondary,
            .min_width = 110,
            .padding = .symmetric(10, 6),
        }).clicked) {
            state.popup = if (state.popup == .themes) .none else .themes;
        }
        if (ui.button("?", .{ .id = 4, .variant = .ghost, .min_width = 32 }).clicked) state.modal = .about;
        if (ui.button(if (state.sidebar_open) "Hide" else "Show", .{
            .id = 5,
            .variant = .ghost,
            .min_width = 56,
        }).clicked) state.sidebar_open = !state.sidebar_open;
    }

    // Body ------------------------------------------------------------------
    const body_h = vp.h - top_h - status_h;
    {
        const body = ui.row(.{ .height = body_h, .padding = .symmetric(10, 0), .gap = 0 });
        defer body.end();

        if (sb_visible) drawSidebar(ui, state, 190, body_h);

        if (state.nav == .processes) {
            const chrome_w: f32 = if (sb_visible) 190 else 0;
            const max_detail = @max(@as(f32, 220), vp.w - chrome_w - 360);
            const detail_w: f32 = if (details_visible)
                std.math.clamp(state.detail_w, 220, max_detail)
            else
                0;
            const splitter_w: f32 = if (details_visible) 8 else 0;
            const table_w = ui.availableWidth() - detail_w - splitter_w;
            const table = ui.allocate(table_w, body_h);
            drawProcTable(ui, state, table);
            if (details_visible) {
                const split = ui.allocate(8, body_h);
                drawSplitter(ui, state, split);
                drawDetails(ui, state, detail_w, body_h);
            }
        } else if (state.nav == .ports) {
            const table = ui.allocate(null, body_h);
            drawPortTable(ui, state, table);
        } else if (state.nav == .overview) {
            drawOverview(ui, state, body_h);
        } else {
            drawSettings(ui, state);
        }
    }

    // Status bar ------------------------------------------------------------
    {
        const bar = ui.row(.{ .height = status_h, .padding = .symmetric(16, 0), .gap = 12, .cross_align = .center });
        defer bar.end();
        _ = ui.textFmt(
            "{d} rows  |  selected {d}/{d}  |  Tab focus  Ctrl+F search  Ctrl+C/V copy/paste  Esc closes",
            .{ state.filtered_len, if (state.filtered_len == 0) 0 else state.selected + 1, state.filtered_len },
            .{ .color = t.text_muted, .id = 90 },
        );
    }

    // Overlays last: they own input while open. -----------------------------
    if (state.popup != .none) drawPopup(ui, state);
    if (state.modal != .none) drawModal(ui, state);
}

fn handleShortcuts(ui: *zipui.Context, state: *State) void {
    const overlay_open = state.modal != .none or state.popup != .none;
    for (ui.input.keys()) |kev| {
        if (kev.mods.ctrl) {
            switch (kev.key) {
                .char => |c| if (c == 'f' and !overlay_open) {
                    state.nav = .processes;
                    ui.focused_id = search_id;
                    continue;
                },
                else => {},
            }
        }
        switch (kev.key) {
            .escape => {
                if (state.modal != .none) {
                    state.modal = .none;
                } else if (state.popup != .none) {
                    state.popup = .none;
                } else if (ui.focused_id != null) {
                    ui.focused_id = null;
                }
            },
            .tab => {
                if (overlay_open) continue;
                if (ui.focused_id == search_id) {
                    ui.focused_id = null;
                } else {
                    state.nav = .processes;
                    ui.focused_id = search_id;
                }
            },
            .down => if (state.modal == .none and state.popup == .none) {
                if (state.filtered_len > 0) state.selected = @min(state.selected + 1, state.filtered_len - 1);
            },
            .up => if (state.modal == .none and state.popup == .none) {
                state.selected -|= 1;
            },
            else => {},
        }
    }
}

fn drawSidebar(ui: *zipui.Context, state: *State, width: f32, height: f32) void {
    const t = ui.theme;
    const col = ui.column(.{ .width = width, .height = height, .padding = .all(10), .gap = 4 });
    defer col.end();

    _ = ui.text("WORKSPACE", .{ .color = t.text_muted, .id = 10 });
    const items = [_]struct { label: []const u8, nav: Nav }{
        .{ .label = "Overview", .nav = .overview },
        .{ .label = "Processes", .nav = .processes },
        .{ .label = "Listening ports", .nav = .ports },
        .{ .label = "Settings", .nav = .settings },
    };
    for (items, 0..) |item, i| {
        const active = state.nav == item.nav;
        if (ui.button(item.label, .{
            .id = 20 + i,
            .variant = if (active) .primary else .ghost,
            .padding = .symmetric(10, 7),
        }).clicked) {
            state.nav = item.nav;
            state.popup = .none;
        }
    }
    _ = ui.spacer(null, 12);
    _ = ui.separator();
    _ = ui.spacer(null, 8);
    _ = ui.text("ZORDER NOTES", .{ .color = t.text_muted, .id = 30 });
    _ = ui.text("Popups lock the", .{ .color = t.text_muted, .id = 31 });
    _ = ui.text("background before", .{ .color = t.text_muted, .id = 32 });
    _ = ui.text("they are drawn.", .{ .color = t.text_muted, .id = 33 });
}

fn drawProcTable(ui: *zipui.Context, state: *State, rect: zipui.Rect) void {
    const t = ui.theme;
    ui.roundedRect(rect, 12, t.surface, .{ .width = 1, .color = t.border.withAlpha(110) });
    const header_h: f32 = 28;
    ui.fill(.{ .x = rect.x, .y = rect.y, .w = rect.w, .h = header_h }, t.surface_high);
    ui.textAt(.{ .x = rect.x + 22, .y = rect.y + 7 }, "   PID  NAME            USER      CPU   MEM   PORT  STATE", .{ .color = t.text_muted });

    const body = zipui.Rect{ .x = rect.x, .y = rect.y + header_h, .w = rect.w, .h = rect.h - header_h };
    drawScrollbarAndRows(ui, state, body, .processes);
}

fn drawPortTable(ui: *zipui.Context, state: *State, rect: zipui.Rect) void {
    const t = ui.theme;
    ui.roundedRect(rect, 12, t.surface, .{ .width = 1, .color = t.border.withAlpha(110) });
    const header_h: f32 = 28;
    ui.fill(.{ .x = rect.x, .y = rect.y, .w = rect.w, .h = header_h }, t.surface_high);
    ui.textAt(.{ .x = rect.x + 22, .y = rect.y + 7 }, " PORT   PROCESS         USER      PID      STATE", .{ .color = t.text_muted });
    const body = zipui.Rect{ .x = rect.x, .y = rect.y + header_h, .w = rect.w, .h = rect.h - header_h };
    drawScrollbarAndRows(ui, state, body, .ports);
}

const TableMode = enum { processes, ports };

fn drawScrollbarAndRows(ui: *zipui.Context, state: *State, body: zipui.Rect, mode: TableMode) void {
    const t = ui.theme;
    const row_h: f32 = 26;
    const count = state.filtered_len;

    const max_scroll = @max(0, @as(f32, @floatFromInt(count)) * row_h - body.h);
    if (!ui.input_locked and body.contains(ui.input.mouse) and ui.input.scroll.y != 0) {
        state.scroll = std.math.clamp(state.scroll - ui.input.scroll.y * row_h * 3, 0, max_scroll);
    }
    // Keep the keyboard selection on screen.
    if (count > 0) {
        const sel_y = @as(f32, @floatFromInt(state.selected)) * row_h;
        if (sel_y < state.scroll) state.scroll = sel_y;
        if (sel_y + row_h > state.scroll + body.h) state.scroll = sel_y + row_h - body.h;
    }
    state.scroll = std.math.clamp(state.scroll, 0, max_scroll);

    ui.pushClip(body);
    defer ui.popClip();

    if (count == 0) {
        ui.textAt(.{ .x = body.x + 16, .y = body.y + 16 }, "Nothing matches the filter.", .{ .color = t.text_muted });
        return;
    }

    const first: usize = @intFromFloat(@floor(state.scroll / row_h));
    const shift = @mod(state.scroll, row_h);
    const visible: usize = @min(max_rows, @as(usize, @intFromFloat(@ceil(body.h / row_h))) + 1);
    var drawn: usize = 0;
    while (drawn < visible and first + drawn < count) : (drawn += 1) {
        const idx = first + drawn;
        const p = state.procs[state.filtered[idx]];
        const row = zipui.Rect{
            .x = body.x,
            .y = body.y + @as(f32, @floatFromInt(drawn)) * row_h - shift,
            .w = body.w - 10,
            .h = row_h,
        };
        const hovered = !ui.input_locked and row.contains(ui.input.mouse);
        if (hovered and ui.input.pressed and ui.claimClick()) {
            state.selected = idx;
            if (ui.input.mouse_button == .right) {
                state.popup = .context;
                state.popup_pos = ui.input.mouse;
                state.context_idx = idx;
            }
        }

        if (idx == state.selected) {
            ui.fill(row, t.accent.withAlpha(38));
            ui.fill(.{ .x = row.x, .y = row.y, .w = 2, .h = row.h }, t.accent);
        } else if (drawn % 2 == 0) {
            ui.fill(row, t.surface_high.withAlpha(30));
        } else if (hovered) {
            ui.fill(row, t.surface_hover.withAlpha(120));
        }

        ui.fill(.{ .x = row.x + 10, .y = row.y + row_h / 2 - 3, .w = 6, .h = 6 }, stateColor(t, p.state));

        const line = switch (mode) {
            .processes => std.fmt.bufPrint(
                &state.row_bufs[drawn],
                "{d:>6}  {s:<14}  {s:<8}  {d:>3}%  {d:>3}M  :{d:<5} {s}",
                .{ p.pid, p.name, p.user, p.cpu, p.mem_mb, p.port, @tagName(p.state) },
            ) catch "",
            .ports => std.fmt.bufPrint(
                &state.row_bufs[drawn],
                ":{d:<5} {s:<14}  {s:<8}  {d:<7}  {s}",
                .{ p.port, p.name, p.user, p.pid, @tagName(p.state) },
            ) catch "",
        };
        ui.textAt(.{ .x = row.x + 22, .y = row.y + 5 }, line, .{
            .color = if (idx == state.selected) t.text else t.text_muted,
        });
    }

    if (max_scroll > 0) {
        const sb = zipui.Rect{ .x = body.right() - 8, .y = body.y + 4, .w = 4, .h = body.h - 8 };
        ui.roundedRect(sb, 2, t.surface_active, null);
        const content_h = @as(f32, @floatFromInt(count)) * row_h;
        const thumb_h = @max(20, sb.h * (body.h / content_h));
        const thumb_y = sb.y + (state.scroll / max_scroll) * (sb.h - thumb_h);
        ui.roundedRect(.{ .x = sb.x, .y = thumb_y, .w = sb.w, .h = thumb_h }, 2, t.accent, null);
    }
}

fn drawSplitter(ui: *zipui.Context, state: *State, rect: zipui.Rect) void {
    const hovered = !ui.input_locked and rect.contains(ui.input.mouse);
    if (hovered and ui.input.pressed and ui.claimClick()) state.dragging = true;
    if (!ui.input.mouse_down) state.dragging = false;
    if (state.dragging and !ui.input_locked) {
        state.detail_w = ui.viewport().right() - ui.input.mouse.x;
    }
    ui.fill(.{
        .x = rect.x + rect.w / 2 - 1,
        .y = rect.y + 16,
        .w = 2,
        .h = rect.h - 32,
    }, if (hovered or state.dragging) ui.theme.accent else ui.theme.border);
}

fn drawDetails(ui: *zipui.Context, state: *State, width: f32, height: f32) void {
    const t = ui.theme;
    // The pane scrolls when the window is too short for all the details.
    const area = ui.beginScroll(.{ .id = 0xde7a11, .width = width, .height = height });
    defer area.end();
    const col = ui.column(.{ .width = ui.availableWidth(), .padding = .all(14), .gap = 8 });
    defer col.end();

    const p = state.selectedProc() orelse {
        _ = ui.text("No process selected", .{ .color = t.text_muted, .id = 40 });
        return;
    };

    _ = ui.text(p.name, .{ .scale = 2, .color = t.text, .id = 41 });
    _ = ui.badge(@tagName(p.state), .{ .id = 42, .fill = stateColor(t, p.state).withAlpha(30), .text_color = stateColor(t, p.state) });
    _ = ui.spacer(null, 4);
    _ = ui.textFmt("PID {d}", .{p.pid}, .{ .color = t.text_muted, .id = 43 });
    _ = ui.textFmt("User {s}", .{p.user}, .{ .color = t.text_muted, .id = 44 });
    _ = ui.textFmt("CPU {d}%   MEM {d} MiB", .{ p.cpu, p.mem_mb }, .{ .color = t.text_muted, .id = 45 });
    _ = ui.textFmt("Port :{d}", .{p.port}, .{ .color = t.text_muted, .id = 46 });
    _ = ui.spacer(null, 6);
    _ = ui.text("CPU", .{ .color = t.text_muted, .id = 47 });
    const cpu_track = ui.allocate(null, 10);
    ui.roundedRect(cpu_track, 5, t.surface_active, null);
    ui.roundedRect(.{ .x = cpu_track.x, .y = cpu_track.y, .w = @max(10, cpu_track.w * @as(f32, @floatFromInt(p.cpu)) / 100.0), .h = 10 }, 5, t.accent, null);
    _ = ui.spacer(null, 8);
    if (ui.button("Copy details", .{ .id = 48, .variant = .secondary, .padding = .symmetric(10, 6) }).clicked) {
        const line = std.fmt.bufPrint(&state.copy_buf, "{s} pid={d} user={s} cpu={d}% mem={d}M port={d} state={s}", .{
            p.name, p.pid, p.user, p.cpu, p.mem_mb, p.port, @tagName(p.state),
        }) catch "";
        ui.clipboardWrite(line);
    }
    if (ui.button("Kill process", .{ .id = 49, .variant = .danger, .padding = .symmetric(10, 6) }).clicked) {
        state.kill_idx = state.selected;
        state.modal = .kill;
    }
}

fn drawOverview(ui: *zipui.Context, state: *State, height: f32) void {
    const t = ui.theme;
    const col = ui.column(.{ .width = ui.availableWidth(), .height = height, .padding = .all(20), .gap = 8 });
    defer col.end();
    const w = ui.availableWidth();
    var running: u32 = 0;
    var listening: u32 = 0;
    var mem: u64 = 0;
    for (state.procs) |p| {
        if (!p.alive) continue;
        if (p.state == .running) running += 1;
        if (p.port != 0) listening += 1;
        mem += p.mem_mb;
    }

    const row = ui.row(.{ .height = 130, .gap = 12 });
    defer row.end();
    const card_w = (w - 24) / 3;
    const stats = [_]struct { title: []const u8, value: []const u8, color: zipui.Color }{
        .{ .title = "Processes", .value = ui.format("{d}", .{state.filtered_len}), .color = t.accent },
        .{ .title = "Running", .value = ui.format("{d}", .{running}), .color = t.success },
        .{ .title = "Listening ports", .value = ui.format("{d}", .{listening}), .color = t.warning },
    };
    for (stats, 0..) |s, i| {
        const card = ui.card(.{ .width = card_w, .height = 130, .padding = .all(16), .gap = 6, .radius = 14 });
        defer card.end();
        _ = ui.text(s.title, .{ .color = t.text_muted, .id = 60 + i * 2 });
        _ = ui.text(s.value, .{ .scale = 3, .color = s.color, .id = 61 + i * 2 });
    }
    _ = ui.spacer(null, 10);
    _ = ui.text("Total resident memory across processes", .{ .color = t.text_muted, .id = 70 });
    _ = ui.textFmt("{d} MiB", .{mem}, .{ .scale = 2, .color = t.text, .id = 71 });
    _ = ui.spacer(null, 10);
    _ = ui.text("Busiest processes", .{ .scale = 2, .color = t.text, .id = 72 });
    var shown: usize = 0;
    for (state.procs) |p| {
        if (!p.alive or shown == 5) continue;
        _ = ui.textFmt("{s:<14} cpu {d:>3}%  mem {d:>3} MiB", .{ p.name, p.cpu, p.mem_mb }, .{ .color = t.text_muted, .id = 80 + shown });
        shown += 1;
    }
}

fn drawSettings(ui: *zipui.Context, state: *State) void {
    const t = ui.theme;
    const col = ui.column(.{ .padding = .all(20), .gap = 10, .width = @min(560, ui.availableWidth()) });
    defer col.end();
    _ = ui.text("Settings", .{ .scale = 2, .color = t.text, .id = 100 });
    _ = ui.text("Theme", .{ .color = t.text_muted, .id = 101 });
    for (0..2) |line| {
        const row = ui.row(.{ .height = 34, .gap = 8 });
        defer row.end();
        const start = line * 4;
        const end = @min(start + 4, theme_names.len);
        if (start >= end) continue;
        for (theme_names[start..end], start..) |name, i| {
            if (ui.button(name, .{
                .id = 110 + i,
                .variant = if (state.theme_index == i) .primary else .ghost,
                .padding = .symmetric(8, 5),
            }).clicked) {
                state.theme_index = i;
                ui.invalidateAll();
            }
        }
    }
    _ = ui.spacer(null, 8);
    _ = ui.separator();
    _ = ui.spacer(null, 8);
    _ = ui.text("Sidebar", .{ .color = t.text_muted, .id = 130 });
    if (ui.button(if (state.sidebar_open) "Collapse sidebar" else "Expand sidebar", .{ .id = 131, .variant = .secondary }).clicked) {
        state.sidebar_open = !state.sidebar_open;
    }
    _ = ui.spacer(null, 8);
    _ = ui.text("About", .{ .color = t.text_muted, .id = 132 });
    _ = ui.text("ZiPUI - pure CPU immediate-mode UI in Zig.", .{ .color = t.text, .id = 133 });
    _ = ui.textFmt("Font: {s}  |  atlas {d} KiB", .{ zipui.font_family, zipui.font_atlas_bytes / 1024 }, .{ .color = t.text_muted, .id = 134 });
}

// ---------------------------------------------------------------------------
// Overlays
// ---------------------------------------------------------------------------

fn drawPopup(ui: *zipui.Context, state: *State) void {
    const t = ui.theme;
    const vp = ui.viewport();
    switch (state.popup) {
        .themes => {
            const w: f32 = 180;
            const h: f32 = 12 + @as(f32, @floatFromInt(theme_names.len)) * 28;
            const x = vp.right() - w - 20;
            const y = 50;
            const rect = zipui.Rect{ .x = x, .y = y, .w = w, .h = h };
            ui.shadowRect(rect, 10, .{ .offset = .{ .x = 0, .y = 8 }, .blur = 20, .color = t.shadow });
            ui.roundedRect(rect, 10, t.surface_high, .{ .width = 1, .color = t.border });
            var y2 = rect.y + 6;
            for (theme_names, 0..) |name, i| {
                const item = zipui.Rect{ .x = rect.x + 6, .y = y2, .w = rect.w - 12, .h = 28 };
                const hovered = item.contains(ui.input.mouse);
                if (hovered) ui.fill(item, t.surface_hover);
                ui.textAt(.{ .x = item.x + 8, .y = item.y + 6 }, name, .{
                    .color = if (i == state.theme_index) t.accent else t.text,
                });
                if (hovered and ui.input.pressed and ui.claimClick()) {
                    state.theme_index = i;
                    state.popup = .none;
                    ui.invalidateAll();
                }
                y2 += 28;
            }
            if (ui.input.pressed and !rect.contains(ui.input.mouse)) state.popup = .none;
        },
        .context => {
            const items = [_][]const u8{ "Copy row", "Filter by name", "Kill process" };
            const w: f32 = 190;
            const h: f32 = 12 + @as(f32, @floatFromInt(items.len)) * 30;
            const pos = zipui.Vec2{
                .x = @min(state.popup_pos.x, vp.right() - w - 8),
                .y = @min(state.popup_pos.y, vp.bottom() - h - 8),
            };
            const rect = zipui.Rect{ .x = pos.x, .y = pos.y, .w = w, .h = h };
            ui.shadowRect(rect, 10, .{ .offset = .{ .x = 0, .y = 8 }, .blur = 20, .color = t.shadow });
            ui.roundedRect(rect, 10, t.surface_high, .{ .width = 1, .color = t.border });
            var y2 = rect.y + 6;
            for (items, 0..) |label, i| {
                const item = zipui.Rect{ .x = rect.x + 6, .y = y2, .w = rect.w - 12, .h = 30 };
                const hovered = item.contains(ui.input.mouse);
                if (hovered) ui.fill(item, t.surface_hover);
                ui.textAt(.{ .x = item.x + 8, .y = item.y + 7 }, label, .{
                    .color = if (i == 2) t.danger else t.text,
                });
                if (hovered and ui.input.pressed and ui.claimClick()) {
                    const p = state.procs[state.filtered[state.context_idx]];
                    switch (i) {
                        0 => {
                            const line = std.fmt.bufPrint(&state.copy_buf, "{s} pid={d} user={s} port={d}", .{ p.name, p.pid, p.user, p.port }) catch "";
                            ui.clipboardWrite(line);
                        },
                        1 => {
                            state.search_len = @min(p.name.len, state.search.len);
                            @memcpy(state.search[0..state.search_len], p.name[0..state.search_len]);
                            state.refilter();
                            state.nav = .processes;
                        },
                        else => {
                            state.kill_idx = state.context_idx;
                            state.modal = .kill;
                        },
                    }
                    state.popup = .none;
                }
                y2 += 30;
            }
            if (ui.input.pressed and !rect.contains(ui.input.mouse)) state.popup = .none;
        },
        .none => {},
    }
}

fn drawModal(ui: *zipui.Context, state: *State) void {
    const t = ui.theme;
    const vp = ui.viewport();
    ui.fill(vp, zipui.Color.rgba(0, 0, 0, 130));

    const w: f32 = @min(440, vp.w - 40);
    const h: f32 = 200;
    const rect = zipui.Rect{ .x = (vp.w - w) / 2, .y = (vp.h - h) / 2, .w = w, .h = h };

    // An overlay is an out-of-flow layout scope anchored at an absolute rect,
    // so it can use ordinary widgets without disturbing the page layout.
    const card = ui.frameAt(rect, .column, .{
        .padding = .all(20),
        .gap = 10,
        .background = t.surface,
        .radius = 14,
        .border = .{ .width = 1, .color = t.border },
        .shadow = .{ .offset = .{ .x = 0, .y = 12 }, .blur = 28, .color = t.shadow },
    });
    defer card.end();

    const title: []const u8 = switch (state.modal) {
        .about => "About ZiPUI",
        .kill => "Terminate process?",
        .none => "",
    };
    _ = ui.text(title, .{ .scale = 2, .color = t.text, .id = 200 });

    if (state.modal == .about) {
        _ = ui.text("Pure CPU immediate-mode UI in Zig.", .{ .color = t.text_muted, .id = 201 });
        _ = ui.text("No GPU, no SDL, no GLFW: the X11 wire protocol", .{ .color = t.text_muted, .id = 202 });
        _ = ui.text("over the Unix socket is the whole platform layer.", .{ .color = t.text_muted, .id = 203 });
        _ = ui.spacer(null, 4);
        _ = ui.text("Tab focus  |  Esc close  |  Ctrl+F search", .{ .color = t.text_muted, .id = 204 });
        _ = ui.text("Ctrl+A/C/X/V select and clipboard", .{ .color = t.text_muted, .id = 205 });
    } else {
        const p = if (state.filtered_len > 0) state.procs[state.filtered[@min(state.kill_idx, state.filtered_len - 1)]] else state.procs[0];
        _ = ui.textWrapped(
            ui.format("This stops {s} (pid {d}) and removes it from the list.", .{ p.name, p.pid }),
            .{ .color = t.text_muted, .id = 206 },
        );
    }

    _ = ui.spacerTo(176);
    {
        const row = ui.row(.{ .height = 32, .gap = 8 });
        defer row.end();
        if (ui.button("Cancel", .{ .id = 210, .variant = .secondary, .min_width = 84 }).clicked) state.modal = .none;
        if (state.modal == .kill) {
            if (ui.button("Kill", .{ .id = 211, .variant = .danger, .min_width = 84 }).clicked) {
                if (state.filtered_len > 0) state.procs[state.filtered[@min(state.kill_idx, state.filtered_len - 1)]].alive = false;
                state.modal = .none;
                state.refilter();
            }
        } else {
            if (ui.button("Close", .{ .id = 211, .variant = .primary, .min_width = 84 }).clicked) state.modal = .none;
        }
    }
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

pub fn main(init: std.process.Init) !void {
    const headless = init.environ_map.get("ZIPUI_HEADLESS") != null;
    var width: u32 = 1200;
    var height: u32 = 800;
    if (init.environ_map.get("ZIPUI_SIZE")) |size| {
        var it = std.mem.splitScalar(u8, size, 'x');
        width = std.fmt.parseInt(u32, it.next() orelse "1200", 10) catch 1200;
        height = std.fmt.parseInt(u32, it.next() orelse "800", 10) catch 800;
    }

    var app = try zipui.App.init(init.gpa, init.io, .{
        .theme = zipui.Theme.dark,
        .window = .{
            .title = "ZiPUI Process Manager",
            .width = width,
            .height = height,
            .display = init.environ_map.get("DISPLAY"),
            .wayland_display = init.environ_map.get("WAYLAND_DISPLAY"),
            .runtime_dir = init.environ_map.get("XDG_RUNTIME_DIR"),
            .xauthority = init.environ_map.get("XAUTHORITY"),
            .home = init.environ_map.get("HOME"),
            .backend = if (headless) .headless else .auto,
        },
    });
    defer app.deinit();

    var state = State{ .gpa = init.gpa };
    try state.init(init.gpa);
    defer state.deinit();
    // Screenshot helper: ZIPUI_MODAL=about|kill opens the dialog on startup.
    if (init.environ_map.get("ZIPUI_MODAL")) |m| {
        state.modal = if (std.mem.eql(u8, m, "kill")) .kill else .about;
    }

    try app.run(drawCallback, &state);

    if (init.environ_map.get("ZIPUI_DUMP")) |path| {
        try app.dumpPpm(path);
    }
}

fn drawCallback(ui: *zipui.Context, userdata: ?*anyopaque) void {
    const state: *State = @ptrCast(@alignCast(userdata.?));
    draw(ui, state);
}
