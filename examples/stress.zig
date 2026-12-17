//! Stress-test torture app: a 100,000-row virtualized log viewer with live
//! filtering, plus a headless harness for endurance and 4K measurements.
//!
//! Interactive: `zig build run-stress`
//! Endurance:   `ZIPUI_STRESS=endurance zig build run-stress` (100k frames)
//! 4K memory:   `ZIPUI_STRESS=4k zig build run-stress`
//! Short run:   `ZIPUI_STRESS=endurance ZIPUI_STRESS_FRAMES=5000 zig build run-stress`
//!
//! The harness prints CSV (`key,label,value,unit`) with RSS samples,
//! per-category frame-time percentiles and configuration.

const std = @import("std");
const zipui = @import("zipui");
const Io = std.Io;

const row_count: u32 = 100_000;
const row_height: f32 = 24;
const max_visible_rows = 128;

const themes = [_]zipui.Theme{ zipui.Theme.dark, zipui.Theme.light, zipui.Theme.nord, zipui.Theme.paper };
const theme_names = [_][]const u8{ "Midnight", "Daylight", "Nord", "Paper" };

const Stress = struct {
    /// Indices of rows matching the current filter. App-owned data, not
    /// per-widget objects: 400 KiB for 100k rows no matter how many are visible.
    filtered: []u32 = &.{},
    filtered_len: usize = 0,
    search: [64]u8 = undefined,
    search_len: usize = 0,
    scroll: f32 = 0,
    theme_index: usize = 0,
    dirty_list: bool = true,
    /// Backing storage for the visible rows' formatted text, so a frame does
    /// not allocate for rows that scroll off screen.
    row_bufs: [max_visible_rows][192]u8 = undefined,

    fn init(self: *Stress, gpa: std.mem.Allocator) !void {
        self.filtered = try gpa.alloc(u32, row_count);
        self.refilter();
    }

    fn deinit(self: *Stress, gpa: std.mem.Allocator) void {
        if (self.filtered.len > 0) gpa.free(self.filtered);
    }

    fn refilter(self: *Stress) void {
        const needle = self.search[0..self.search_len];
        if (needle.len == 0) {
            for (0..row_count) |i| self.filtered[i] = @intCast(i);
            self.filtered_len = row_count;
            return;
        }
        var buf: [192]u8 = undefined;
        var n: usize = 0;
        var i: u32 = 0;
        while (i < row_count) : (i += 1) {
            if (containsIgnoreCase(rowText(&buf, i), needle)) {
                self.filtered[n] = i;
                n += 1;
            }
        }
        self.filtered_len = n;
    }
};

fn rowText(buf: []u8, index: u32) []const u8 {
    const level = switch (index % 11) {
        0, 1, 2 => "ERROR",
        3, 4 => "WARN",
        else => "INFO",
    };
    return std.fmt.bufPrint(
        buf,
        "{d:0>6}  2026-12-15 12:{d:0>2}:{d:0>2}  [{s}]  api-{d}  req={x:0>8}  latency={d}ms  status={d}",
        .{
            index,
            (index / 60) % 60,
            index % 60,
            level,
            index % 37,
            index *% 2654435761,
            index % 900,
            200 + (index % 4) * 100,
        },
    ) catch "";
}

fn levelColor(t: zipui.Theme, index: u32) zipui.Color {
    return switch (index % 11) {
        0, 1, 2 => t.danger,
        3, 4 => t.warning,
        else => t.success,
    };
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

// ---------------------------------------------------------------------------
// UI
// ---------------------------------------------------------------------------

fn draw(ui: *zipui.Context, stress: *Stress, interactive: bool) void {
    ui.theme = themes[stress.theme_index];
    const t = ui.theme;
    const vp = ui.viewport();
    ui.linearGradient(vp, zipui.Color.lerp(t.background, t.accent, 0.03), t.background);

    if (interactive) {
        var dy: f32 = ui.input.scroll.y * row_height * 3;
        for (ui.input.keys()) |kev| {
            switch (kev.key) {
                .down => dy += row_height,
                .up => dy -= row_height,
                else => {},
            }
        }
        if (dy != 0) {
            stress.scroll = @max(0, stress.scroll + dy);
            stress.dirty_list = true;
        }
    }

    const root = ui.column(.{ .padding = .all(16), .gap = 10 });
    defer root.end();

    {
        const head = ui.row(.{ .height = 40, .gap = 12, .cross_align = .center });
        defer head.end();
        _ = ui.text("Stress Test", .{ .scale = 2, .color = t.text, .id = 1 });
        _ = ui.badge("100,000 rows", .{ .id = 2 });
        const search = ui.textInput(.{
            .id = 3,
            .buffer = &stress.search,
            .length = &stress.search_len,
            .placeholder = "Filter logs",
            .width = 260,
            .height = 32,
        });
        if (search.changed) {
            stress.refilter();
            stress.scroll = 0;
            stress.dirty_list = true;
        }
        if (ui.button(theme_names[stress.theme_index], .{
            .id = 4,
            .variant = .secondary,
            .min_width = 100,
            .padding = .symmetric(14, 6),
        }).clicked) {
            stress.theme_index = (stress.theme_index + 1) % themes.len;
            ui.invalidateAll();
        }
        _ = ui.textFmt("{d} matches", .{stress.filtered_len}, .{ .color = t.text_muted, .id = 5 });
    }

    const table_h = @max(120, ui.availableHeight() - 26);
    const table = ui.allocate(null, table_h);
    const header_h: f32 = 26;
    const body = zipui.Rect{ .x = table.x, .y = table.y + header_h, .w = table.w, .h = table.h - header_h };
    // Plain rect fills for the big panel: fast spans instead of a full-surface SDF.
    ui.fill(body, t.surface);
    const edge = t.border.withAlpha(110);
    ui.fill(.{ .x = table.x, .y = body.y, .w = 1, .h = body.h }, edge);
    ui.fill(.{ .x = table.right() - 1, .y = body.y, .w = 1, .h = body.h }, edge);
    ui.fill(.{ .x = table.x, .y = table.bottom() - 1, .w = table.w, .h = 1 }, edge);
    ui.roundedRect(.{ .x = table.x, .y = table.y, .w = table.w, .h = header_h }, 12, t.surface_high, null);
    ui.textAt(.{ .x = table.x + 14, .y = table.y + 3 }, "LINE    TIMESTAMP / LEVEL / MESSAGE", .{ .color = t.text_muted });

    const max_scroll = @max(0, @as(f32, @floatFromInt(stress.filtered_len)) * row_height - body.h);
    const clamped = std.math.clamp(stress.scroll, 0, max_scroll);
    if (clamped != stress.scroll) {
        stress.scroll = clamped;
        stress.dirty_list = true;
    }
    if (stress.dirty_list) {
        ui.invalidate(zipui.PixelRect.fromRect(table));
        stress.dirty_list = false;
    }

    ui.pushClip(body);
    const first: usize = @intFromFloat(@floor(stress.scroll / row_height));
    const row_shift = @mod(stress.scroll, row_height);
    const count: usize = @min(
        max_visible_rows,
        @as(usize, @intFromFloat(@ceil(body.h / row_height))) + 1,
    );
    var drawn: usize = 0;
    while (drawn < count and first + drawn < stress.filtered_len) : (drawn += 1) {
        const y = body.y + @as(f32, @floatFromInt(drawn)) * row_height - row_shift;
        const index = stress.filtered[first + drawn];
        const text = rowText(&stress.row_bufs[drawn], index);
        ui.fill(.{ .x = body.x, .y = y, .w = body.w, .h = row_height }, if ((first + drawn) % 2 == 0) t.surface_high.withAlpha(45) else t.surface);
        ui.roundedRect(.{ .x = body.x + 5, .y = y + 5, .w = 3, .h = row_height - 10 }, 1.5, levelColor(t, index), null);
        ui.textAt(.{ .x = body.x + 14, .y = y + 3 }, text, .{ .color = t.text });
    }
    ui.popClip();

    if (max_scroll > 0) {
        const sb = zipui.Rect{ .x = table.right() - 9, .y = body.y + 4, .w = 5, .h = body.h - 8 };
        ui.roundedRect(sb, 2.5, t.surface_active, null);
        const content_h = @as(f32, @floatFromInt(stress.filtered_len)) * row_height;
        const thumb_h = @max(20, sb.h * (body.h / content_h));
        const thumb_y = sb.y + (stress.scroll / max_scroll) * (sb.h - thumb_h);
        ui.roundedRect(.{ .x = sb.x, .y = thumb_y, .w = sb.w, .h = thumb_h }, 2.5, t.accent, null);
    }

    _ = ui.textFmt(
        "rows {d}-{d} of {d}  |  scroll {d:.0} / {d:.0} px  |  viewport {d:.0} x {d:.0}",
        .{
            first + 1,
            @min(stress.filtered_len, first + drawn),
            stress.filtered_len,
            stress.scroll,
            max_scroll,
            vp.w,
            vp.h,
        },
        .{ .color = t.text_muted, .id = 6 },
    );
}

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

const Hist = struct {
    const bucket_us = 10;
    counts: [4096]u32 = std.mem.zeroes([4096]u32),
    total: u64 = 0,
    sum_us: u64 = 0,
    max_us: u64 = 0,

    fn add(self: *Hist, ms: f64) void {
        const us: u64 = @intFromFloat(@max(0, ms) * 1000.0);
        const idx: usize = @min(us / bucket_us, self.counts.len - 1);
        self.counts[idx] += 1;
        self.total += 1;
        self.sum_us += us;
        self.max_us = @max(self.max_us, us);
    }

    fn pct(self: *const Hist, p: u64) f64 {
        if (self.total == 0) return 0;
        const target = (self.total * p) / 100;
        var acc: u64 = 0;
        for (self.counts, 0..) |c, i| {
            acc += c;
            if (acc >= target) return @as(f64, @floatFromInt(i * bucket_us)) / 1000.0;
        }
        return @as(f64, @floatFromInt(self.max_us)) / 1000.0;
    }
};

fn readRssKib(io: Io) u32 {
    // /proc only exists on Linux; the harness still builds elsewhere.
    if (comptime @import("builtin").os.tag != .linux) return 0;
    const file = Io.Dir.cwd().openFile(io, "/proc/self/status", .{}) catch return 0;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    const n = std.posix.read(file.handle, &buf) catch return 0;
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "VmRSS:")) {
            var tok = std.mem.tokenizeAny(u8, line["VmRSS:".len..], " \t");
            const value = tok.next() orelse return 0;
            return std.fmt.parseInt(u32, value, 10) catch 0;
        }
    }
    return 0;
}

fn typeChar(stress: *Stress) void {
    const script = "timeout api-42 status=500 error retry";
    if (stress.search_len >= 14) {
        stress.search_len = 0;
    } else {
        stress.search[stress.search_len] = script[stress.search_len % script.len];
        stress.search_len += 1;
    }
}

fn runHarness(init: std.process.Init, width: u32, height: u32, frames: usize, full_redraw: bool) !void {
    const io = init.io;
    const gpa = init.gpa;

    var stdout_buf: [16384]u8 = undefined;
    var fw = Io.File.Writer.init(.stdout(), io, &stdout_buf);
    const out = &fw.interface;

    var stress = Stress{};
    try stress.init(gpa);
    defer stress.deinit(gpa);

    const pixels = try gpa.alloc(u32, @as(usize, width) * height);
    defer gpa.free(pixels);
    @memset(pixels, 0xff101010);
    const surface = zipui.Surface.init(pixels, width, height);

    var ctx = zipui.Context.init(gpa, .{ .width = width, .height = height }, zipui.Theme.dark);
    defer ctx.deinit();

    try out.print("config,mode,{s},text\n", .{if (full_redraw) "4k-full" else "endurance"});
    try out.print("config,width,{d},px\n", .{width});
    try out.print("config,height,{d},px\n", .{height});
    try out.print("config,frames,{d},frames\n", .{frames});
    // 0 = auto (one band per CPU); ZIPUI_THREADS=1 forces the serial path.
    const threads: usize = if (init.environ_map.get("ZIPUI_THREADS")) |s|
        std.fmt.parseInt(usize, s, 10) catch 0
    else
        0;
    try out.print("config,threads,{d},threads\n", .{if (threads == 0) zipui.rasterizer.defaultThreadCount() else threads});

    var hists = [_]Hist{ .{}, .{}, .{} };
    var filter_ns: u64 = 0;
    var filter_calls: u64 = 0;
    var rss_first: u32 = 0;
    var rss_at_1000: u32 = 0;
    var rss_last: u32 = 0;
    var rss_min: u32 = std.math.maxInt(u32);
    var rss_max: u32 = 0;
    var small_viewport = false;

    const t_start = Io.Timestamp.now(io, .awake);
    for (0..frames) |frame| {
        const t0 = Io.Timestamp.now(io, .awake);
        var category: usize = 0; // 0 scroll, 1 typing, 2 heavy
        if (full_redraw) {
            ctx.invalidateAll();
            category = 2;
        } else if (frame % 5000 == 4999) {
            small_viewport = !small_viewport;
            ctx.setViewport(.{
                .width = width,
                .height = if (small_viewport) height - 140 else height,
            });
            category = 2;
        } else if (frame % 1000 == 999) {
            stress.theme_index = (stress.theme_index + 1) % themes.len;
            ctx.invalidateAll();
            category = 2;
        } else if (frame % 7 == 0) {
            typeChar(&stress);
            const f0 = Io.Timestamp.now(io, .awake);
            stress.refilter();
            const f1 = Io.Timestamp.now(io, .awake);
            filter_ns += @intCast(f1.nanoseconds - f0.nanoseconds);
            filter_calls += 1;
            stress.dirty_list = true;
            category = 1;
        } else {
            stress.scroll += row_height * 3;
            stress.dirty_list = true;
        }

        ctx.frame_time_ms = @as(f64, @floatFromInt(t0.nanoseconds)) / std.time.ns_per_ms;
        ctx.beginFrame();
        draw(&ctx, &stress, false);
        const cmds = try ctx.endFrame();
        zipui.rasterizer.renderRegions(surface, cmds, ctx.dirty.items(), threads);
        ctx.finishFrame();
        const t1 = Io.Timestamp.now(io, .awake);
        const ms = @as(f64, @floatFromInt(t1.nanoseconds - t0.nanoseconds)) / std.time.ns_per_ms;
        hists[category].add(ms);

        if (frame % 1000 == 0) {
            const rss = readRssKib(io);
            if (frame == 0) rss_first = rss;
            if (frame == 1000) rss_at_1000 = rss;
            rss_last = rss;
            rss_min = @min(rss_min, rss);
            rss_max = @max(rss_max, rss);
            try out.print("rss,{d},{d},KiB\n", .{ frame, rss });
        }
    }
    const t_end = Io.Timestamp.now(io, .awake);
    const wall_s = @as(f64, @floatFromInt(t_end.nanoseconds - t_start.nanoseconds)) / std.time.ns_per_s;

    if (rss_at_1000 == 0) rss_at_1000 = rss_first;
    try out.print("mem,first,{d:.1},MiB\n", .{@as(f64, @floatFromInt(rss_first)) / 1024.0});
    try out.print("mem,at_1000,{d:.1},MiB\n", .{@as(f64, @floatFromInt(rss_at_1000)) / 1024.0});
    try out.print("mem,last,{d:.1},MiB\n", .{@as(f64, @floatFromInt(rss_last)) / 1024.0});
    try out.print("mem,min,{d:.1},MiB\n", .{@as(f64, @floatFromInt(rss_min)) / 1024.0});
    try out.print("mem,max,{d:.1},MiB\n", .{@as(f64, @floatFromInt(rss_max)) / 1024.0});
    try out.print("mem,drift_1000_to_last,{d:.1},MiB\n", .{(@as(f64, @floatFromInt(rss_last)) - @as(f64, @floatFromInt(rss_at_1000))) / 1024.0});
    try out.print("wall,total,{d:.2},s\n", .{wall_s});
    try out.print("filter,mean,{d:.3},ms\n", .{if (filter_calls > 0) @as(f64, @floatFromInt(filter_ns)) / @as(f64, @floatFromInt(filter_calls)) / std.time.ns_per_ms else 0});
    try out.print("filter,calls,{d},frames\n", .{filter_calls});
    try out.print("rows,total,{d},rows\n", .{row_count});
    try out.print("rows,index_bytes,{d},KiB\n", .{@as(f64, @floatFromInt(row_count * 4)) / 1024.0});
    try out.print("rows,max_visible,{d},rows\n", .{max_visible_rows});

    const names = [_][]const u8{ "scroll", "typing", "heavy" };
    for (hists, names) |h, name| {
        try out.print("frame,{s}_count,{d},frames\n", .{ name, h.total });
        try out.print("frame,{s}_mean,{d:.3},ms\n", .{ name, if (h.total > 0) @as(f64, @floatFromInt(h.sum_us)) / @as(f64, @floatFromInt(h.total)) / 1000.0 else 0 });
        try out.print("frame,{s}_p50,{d:.3},ms\n", .{ name, h.pct(50) });
        try out.print("frame,{s}_p99,{d:.3},ms\n", .{ name, h.pct(99) });
        try out.print("frame,{s}_max,{d:.3},ms\n", .{ name, @as(f64, @floatFromInt(h.max_us)) / 1000.0 });
    }
    try out.flush();
}

pub fn main(init: std.process.Init) !void {
    if (init.environ_map.get("ZIPUI_STRESS")) |mode| {
        const frames: usize = if (init.environ_map.get("ZIPUI_STRESS_FRAMES")) |f|
            std.fmt.parseInt(usize, f, 10) catch 100_000
        else
            100_000;
        if (std.mem.eql(u8, mode, "4k")) {
            return runHarness(init, 3840, 2160, @min(frames, 120), true);
        }
        return runHarness(init, 1200, 900, frames, false);
    }

    const headless = init.environ_map.get("ZIPUI_HEADLESS") != null;
    var app = try zipui.App.init(init.gpa, init.io, .{
        .theme = zipui.Theme.dark,
        .window = .{
            .title = "ZiPUI Stress Test",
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

    var stress = Stress{};
    try stress.init(init.gpa);
    defer stress.deinit(init.gpa);

    try app.run(drawCallback, &stress);

    if (init.environ_map.get("ZIPUI_DUMP")) |path| {
        try app.dumpPpm(path);
    }
}

fn drawCallback(ui: *zipui.Context, userdata: ?*anyopaque) void {
    const stress: *Stress = @ptrCast(@alignCast(userdata.?));
    draw(ui, stress, true);
}
