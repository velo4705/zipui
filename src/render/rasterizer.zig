//! CPU software rasterizer.
//!
//! Pixels are `u32` in `0xAARRGGBB` order (alpha in the high byte), stored
//! row-major. The rasterizer knows nothing about widgets or layout: it consumes
//! the flat display list from `draw.zig` and writes clipped spans into a
//! `Surface`.
//!
//! Two paths are used:
//!   * solid opaque fills: 8 pixels at a time with `@Vector(8, u32)` stores;
//!   * rounded-rect SDF coverage: 8 pixel centers at a time with
//!     `@Vector(8, f32)` arithmetic, then a scalar alpha blend per lane.
//!
//! Alpha blending assumes an opaque destination, which holds because the app
//! clears each framebuffer to an opaque background before the first frame.

const std = @import("std");
const geometry = @import("../geometry.zig");
const draw = @import("../draw.zig");
const font = @import("font.zig");

pub const Rect = geometry.Rect;
pub const PixelRect = geometry.PixelRect;
pub const DrawCommand = draw.DrawCommand;
pub const Color = draw.Color;

const Vec8u32 = @Vector(8, u32);
const Vec8f32 = @Vector(8, f32);
const lane_offsets: Vec8f32 = .{ 0, 1, 2, 3, 4, 5, 6, 7 };

/// A rectangular view into a pixel buffer. `stride` is measured in pixels and
/// may be larger than `width` (e.g. when presenting a sub-window).
pub const Surface = struct {
    pixels: []u32,
    width: u32,
    height: u32,
    stride: u32,

    pub fn init(pixels: []u32, width: u32, height: u32) Surface {
        return initStrided(pixels, width, height, width);
    }

    pub fn initStrided(pixels: []u32, width: u32, height: u32, stride: u32) Surface {
        std.debug.assert(stride >= width);
        std.debug.assert(pixels.len >= @as(usize, stride) * height);
        return .{ .pixels = pixels, .width = width, .height = height, .stride = stride };
    }

    pub fn bounds(self: Surface) PixelRect {
        return .{ .x = 0, .y = 0, .w = @intCast(self.width), .h = @intCast(self.height) };
    }

    inline fn rowOffset(self: Surface, y: i32) usize {
        return @as(usize, @intCast(y)) * self.stride;
    }
};

/// Runs every command over the whole surface.
pub fn render(surface: Surface, commands: []const DrawCommand) void {
    renderRegion(surface, commands, surface.bounds());
}

/// Replays `commands` clipped to `region`. This is the dirty-rect entry point:
/// rendering N damaged regions means running this N times with the same list.
pub fn renderRegion(surface: Surface, commands: []const DrawCommand, region: PixelRect) void {
    var clip = region.intersect(surface.bounds());
    if (clip.isEmpty()) return;

    var clip_stack: [64]PixelRect = undefined;
    var clip_depth: usize = 0;

    for (commands) |cmd| {
        switch (cmd) {
            .rect => |c| fillRect(surface, c.rect, c.color, clip),
            .rounded_rect_sdf => |c| fillRoundedRectSdf(surface, c, clip),
            .text => |c| drawText(surface, c, clip),
            .linear_gradient => |c| fillGradient(surface, c, clip),
            .radial_gradient => |c| fillRadialGradient(surface, c, clip),
            .image => |c| blitImage(surface, c, clip),
            .push_clip => |r| {
                const cl = PixelRect.fromRect(r).intersect(clip);
                if (clip_depth < clip_stack.len) {
                    clip_stack[clip_depth] = clip;
                    clip_depth += 1;
                    clip = cl;
                }
                // On overflow the clip is left unchanged; the matching
                // pop_clip is still balanced because depth stays put.
            },
            .pop_clip => {
                if (clip_depth > 0) {
                    clip_depth -= 1;
                    clip = clip_stack[clip_depth];
                }
            },
        }
    }
}

/// Below this many damaged pixels, thread startup costs more than the
/// rasterization it would parallelize, so the calling thread renders serially.
/// A 1200x900 full redraw (~1M px) takes ~0.3 ms serially, less than the
/// ~0.6 ms of spawn/join for 8 workers; 4K (~8M px) is memory-bound and wins.
const parallel_min_pixels: usize = 2 * 1024 * 1024;
/// Bands thinner than this rarely pay for themselves: text rows share the
/// same glyph cache, and very thin bands just add scheduling overhead.
const min_band_rows: i32 = 16;
/// Hard cap on bands per call, so an 8K full redraw cannot spawn hundreds of
/// threads. Matches the fixed-size band buffer below.
const max_bands: usize = 64;
/// Default worker cap when `threads == 0`. Rasterization is memory-bound, and
/// past ~8 streams the extra workers mostly add spawn/join cost: on a 14-core
/// machine 8 bands beat 14 by ~25% on a full 4K redraw. Callers that know
/// better can pass an explicit count.
const default_max_threads: usize = 8;

/// The worker count `renderRegions(..., 0)` would use on this machine.
pub fn defaultThreadCount() usize {
    return @min(std.Thread.getCpuCount() catch 1, default_max_threads);
}

const BandWorker = struct {
    surface: Surface,
    commands: []const DrawCommand,
    bands: []const PixelRect,
    next: *std.atomic.Value(usize),

    fn run(self: *const BandWorker) void {
        while (true) {
            const i = self.next.fetchAdd(1, .monotonic);
            if (i >= self.bands.len) return;
            renderRegion(self.surface, self.commands, self.bands[i]);
        }
    }
};

/// Renders several dirty regions, splitting large totals into horizontal
/// bands across up to `threads` OS threads (0 = one per CPU). Bands are
/// disjoint rows, so they write disjoint pixels and need no locking; each
/// band replays the whole command list, exactly like a dirty region.
///
/// Regions must not overlap (the damage tracker merges them); overlapping
/// regions would be a data race here just as they would double-blend in the
/// serial path.
pub fn renderRegions(
    surface: Surface,
    commands: []const DrawCommand,
    regions: []const PixelRect,
    threads: usize,
) void {
    renderRegionsThreshold(surface, commands, regions, threads, parallel_min_pixels);
}

fn renderRegionsThreshold(
    surface: Surface,
    commands: []const DrawCommand,
    regions: []const PixelRect,
    threads: usize,
    min_pixels: usize,
) void {
    if (regions.len == 0) return;

    const bounds = surface.bounds();
    var total_px: usize = 0;
    var total_rows: usize = 0;
    for (regions) |region| {
        const r = region.intersect(bounds);
        if (r.isEmpty()) continue;
        total_px += @as(usize, @intCast(r.w)) * @as(usize, @intCast(r.h));
        total_rows += @intCast(r.h);
    }
    if (total_px == 0) return;

    const requested = if (threads == 0) defaultThreadCount() else threads;
    if (requested <= 1 or total_px < min_pixels) {
        for (regions) |region| renderRegion(surface, commands, region);
        return;
    }

    // Aim for one band per worker, but keep bands at least min_band_rows tall.
    const max_by_rows: usize = @intCast(@max(1, total_rows / @as(usize, @intCast(min_band_rows))));
    const target = @min(@min(requested, max_bands), max_by_rows);
    var bands_buf: [max_bands]PixelRect = undefined;
    var band_count: usize = 0;
    if (target > 1) {
        const band_rows: i32 = @intCast((total_rows + target - 1) / target);
        for (regions) |region| {
            const r = region.intersect(bounds);
            if (r.isEmpty()) continue;
            var y = r.y;
            while (y < r.bottom() and band_count < max_bands) : (y += band_rows) {
                bands_buf[band_count] = .{
                    .x = r.x,
                    .y = y,
                    .w = r.w,
                    .h = @min(band_rows, r.bottom() - y),
                };
                band_count += 1;
            }
        }
    }
    if (band_count <= 1) {
        for (regions) |region| renderRegion(surface, commands, region);
        return;
    }

    var next = std.atomic.Value(usize).init(0);
    const worker = BandWorker{
        .surface = surface,
        .commands = commands,
        .bands = bands_buf[0..band_count],
        .next = &next,
    };

    var spawned: [max_bands]std.Thread = undefined;
    var spawned_count: usize = 0;
    while (spawned_count < band_count - 1) : (spawned_count += 1) {
        spawned[spawned_count] = std.Thread.spawn(.{}, BandWorker.run, .{&worker}) catch break;
    }
    // The calling thread pulls its share instead of idling, and also covers
    // bands left over if spawning failed.
    BandWorker.run(&worker);
    for (spawned[0..spawned_count]) |t| t.join();
}

/// Copies a cached layer into the surface. Layers are opaque, so this is a
/// per-row memcpy (the same shape as a `PutImage`).
fn blitImage(surface: Surface, cmd: draw.ImageCommand, clip: PixelRect) void {
    const area = PixelRect.fromRect(cmd.rect).intersect(clip);
    if (area.isEmpty()) return;
    // Layers are captured in surface coordinates from the origin, so the
    // source index is the absolute pixel coordinate.
    const needed_h: usize = @intCast(@max(0, area.bottom()));
    if (cmd.pixels.len < @as(usize, cmd.stride) * needed_h) return;

    var y = area.y;
    while (y < area.bottom()) : (y += 1) {
        const src = @as(usize, @intCast(y)) * cmd.stride + @as(usize, @intCast(area.x));
        const dst = surface.rowOffset(y) + @as(usize, @intCast(area.x));
        @memcpy(surface.pixels[dst..][0..@intCast(area.w)], cmd.pixels[src..][0..@intCast(area.w)]);
    }
}

/// Source-over blend of `src` onto an opaque `dst`.
inline fn blendOpaque(dst: u32, src: u32) u32 {
    const a: u32 = src >> 24;
    if (a == 0) return dst;
    if (a == 255) return src;
    const inv: u32 = 255 - a;
    // 64-bit lanes prevent carry between the packed 8-bit channels.
    const rb = ((@as(u64, src & 0x00ff00ff) * a + @as(u64, dst & 0x00ff00ff) * inv + 0x00800080) >> 8) & 0x00ff00ff;
    const g = ((@as(u64, src & 0x0000ff00) * a + @as(u64, dst & 0x0000ff00) * inv + 0x00008000) >> 8) & 0x0000ff00;
    return 0xff000000 | @as(u32, @intCast(rb)) | @as(u32, @intCast(g));
}

inline fn blendAlpha(dst: u32, color: Color, alpha: u8) u32 {
    if (alpha == 0) return dst;
    const scaled: @TypeOf(color) = color.withAlpha(alpha);
    return blendOpaque(dst, scaled.toU32());
}

/// Solid rectangle fill, clipped to `clip`.
fn fillRect(surface: Surface, rect: Rect, color: Color, clip: PixelRect) void {
    const area = PixelRect.fromRect(rect).intersect(clip);
    if (area.isEmpty()) return;
    const src = color.toU32();

    if (color.a == 255) {
        const v: Vec8u32 = @splat(src);
        var y = area.y;
        while (y < area.bottom()) : (y += 1) {
            const row = surface.rowOffset(y);
            var x = area.x;
            while (x + 8 <= area.right()) : (x += 8) {
                const dst: *align(4) Vec8u32 = @ptrCast(&surface.pixels[row + @as(usize, @intCast(x))]);
                dst.* = v;
            }
            while (x < area.right()) : (x += 1) {
                surface.pixels[row + @as(usize, @intCast(x))] = src;
            }
        }
    } else {
        var y = area.y;
        while (y < area.bottom()) : (y += 1) {
            const row = surface.rowOffset(y);
            var x = area.x;
            while (x < area.right()) : (x += 1) {
                const idx = row + @as(usize, @intCast(x));
                surface.pixels[idx] = blendOpaque(surface.pixels[idx], src);
            }
        }
    }
}

const bayer4 = [4][4]u8{
    .{ 0, 8, 2, 10 },
    .{ 12, 4, 14, 6 },
    .{ 3, 11, 1, 9 },
    .{ 15, 7, 13, 5 },
};

/// Ordered-dither offset in 8-bit color steps (-0.5 .. +0.4375).
inline fn bayerAt(x: i32, y: i32) f32 {
    const xi: usize = @intCast(@mod(x, 4));
    const yi: usize = @intCast(@mod(y, 4));
    return (@as(f32, @floatFromInt(bayer4[yi][xi])) - 8.0) / 16.0;
}

inline fn ditherChannel(a: u8, b: u8, t: f32, offset: f32) u8 {
    const af: f32 = @floatFromInt(a);
    const bf: f32 = @floatFromInt(b);
    return @intFromFloat(std.math.clamp(@round(af + (bf - af) * t + offset), 0, 255));
}

inline fn offsetColor(c: Color, offset: f32) Color {
    return .{
        .r = @intFromFloat(std.math.clamp(@round(@as(f32, @floatFromInt(c.r)) + offset), 0, 255)),
        .g = @intFromFloat(std.math.clamp(@round(@as(f32, @floatFromInt(c.g)) + offset), 0, 255)),
        .b = @intFromFloat(std.math.clamp(@round(@as(f32, @floatFromInt(c.b)) + offset), 0, 255)),
        .a = c.a,
    };
}

inline fn lerpDither(a: Color, b: Color, t: f32, x: i32, y: i32) Color {
    const tt = std.math.clamp(t, 0, 1);
    const off = bayerAt(x, y);
    return .{
        .r = ditherChannel(a.r, b.r, tt, off),
        .g = ditherChannel(a.g, b.g, tt, off),
        .b = ditherChannel(a.b, b.b, tt, off),
        .a = ditherChannel(a.a, b.a, tt, off),
    };
}

/// Two-stop linear gradient. Vertical uses one SIMD span per row; horizontal
/// falls back to one-column spans (fine for progress bars and small accents).
fn fillGradient(surface: Surface, cmd: draw.GradientCommand, clip: PixelRect) void {
    const area = PixelRect.fromRect(cmd.rect).intersect(clip);
    if (area.isEmpty()) return;
    switch (cmd.axis) {
        .vertical => {
            const h = @max(1, cmd.rect.h);
            var y = area.y;
            while (y < area.bottom()) : (y += 1) {
                const t = std.math.clamp((@as(f32, @floatFromInt(y)) + 0.5 - cmd.rect.y) / h, 0, 1);
                const c = lerpDither(cmd.from, cmd.to, t, 0, y);
                fillRect(surface, Rect.init(@floatFromInt(area.x), @floatFromInt(y), @floatFromInt(area.w), 1), c, area);
            }
        },
        .horizontal => {
            const w = @max(1, cmd.rect.w);
            var x = area.x;
            while (x < area.right()) : (x += 1) {
                const t = std.math.clamp((@as(f32, @floatFromInt(x)) + 0.5 - cmd.rect.x) / w, 0, 1);
                const c = lerpDither(cmd.from, cmd.to, t, x, 0);
                fillRect(surface, Rect.init(@floatFromInt(x), @floatFromInt(area.y), 1, @floatFromInt(area.h)), c, area);
            }
        },
    }
}

/// Radial gradient, 8 pixel centers at a time for the distance field.
fn fillRadialGradient(surface: Surface, cmd: draw.RadialGradientCommand, clip: PixelRect) void {
    const area = PixelRect.fromRect(cmd.rect).intersect(clip);
    if (area.isEmpty()) return;
    const inv_r = 1.0 / @max(1, cmd.radius);
    const cx = cmd.center.x;
    const cy = cmd.center.y;
    var y = area.y;
    while (y < area.bottom()) : (y += 1) {
        const dy = @as(f32, @floatFromInt(y)) + 0.5 - cy;
        const dy2 = dy * dy;
        const row = surface.rowOffset(y);
        var x = area.x;
        while (x + 8 <= area.right()) : (x += 8) {
            const px = @as(Vec8f32, @splat(@as(f32, @floatFromInt(x)) + 0.5)) + lane_offsets;
            const dx = px - @as(Vec8f32, @splat(cx));
            const dist = @sqrt(dx * dx + @as(Vec8f32, @splat(dy2)));
            const tt = @min(@max(dist * @as(Vec8f32, @splat(inv_r)), @as(Vec8f32, @splat(0))), @as(Vec8f32, @splat(1)));
            inline for (0..8) |lane| {
                const c = lerpDither(cmd.inner, cmd.outer, tt[lane], x + @as(i32, lane), y);
                if (c.a != 0) {
                    const idx = row + @as(usize, @intCast(x + @as(i32, lane)));
                    surface.pixels[idx] = blendOpaque(surface.pixels[idx], c.toU32());
                }
            }
        }
        while (x < area.right()) : (x += 1) {
            const dx = @as(f32, @floatFromInt(x)) + 0.5 - cx;
            const dist = @sqrt(dx * dx + dy2);
            const t = std.math.clamp(dist * inv_r, 0, 1);
            const c = lerpDither(cmd.inner, cmd.outer, t, x, y);
            if (c.a == 0) continue;
            const idx = row + @as(usize, @intCast(x));
            surface.pixels[idx] = blendOpaque(surface.pixels[idx], c.toU32());
        }
    }
}

/// Signed distance from pixel center to a rounded box.
inline fn roundedBoxDistance(px: Vec8f32, py: f32, center: geometry.Vec2, half: geometry.Vec2, radius: f32) Vec8f32 {
    const qx = @abs(px - @as(Vec8f32, @splat(center.x))) - @as(Vec8f32, @splat(@max(0, half.x - radius)));
    const qy = @abs(py - center.y) - @max(0, half.y - radius);
    const qy_v: Vec8f32 = @splat(qy);
    const ox = @max(qx, @as(Vec8f32, @splat(0)));
    const oy = @max(qy_v, @as(Vec8f32, @splat(0)));
    return @sqrt(ox * ox + oy * oy) + @min(@max(qx, qy_v), @as(Vec8f32, @splat(0))) - @as(Vec8f32, @splat(radius));
}

inline fn coverage(dist: Vec8f32) Vec8f32 {
    // One pixel wide analytic anti-aliasing band around the edge.
    return @min(@max(@as(Vec8f32, @splat(0.5)) - dist, @as(Vec8f32, @splat(0))), @as(Vec8f32, @splat(1)));
}

inline fn smoothFalloff(dist: f32, blur: f32) f32 {
    const d = std.math.clamp(dist / @max(0.001, blur), 0, 1);
    return 1 - d * d * (3 - 2 * d);
}

/// Anti-aliased rounded rectangle with optional gradient fill, border and
/// soft drop shadow, all via signed distance fields.
fn fillRoundedRectSdf(surface: Surface, cmd: draw.RoundedRectCommand, clip: PixelRect) void {
    const rect = cmd.rect;
    if (rect.isEmpty()) return;

    const radius = std.math.clamp(cmd.radius, 0, @min(rect.w, rect.h) / 2);
    const center = rect.center();
    const half = geometry.Vec2{ .x = rect.w / 2, .y = rect.h / 2 };

    // --- drop shadow -----------------------------------------------------
    if (cmd.shadow) |sh| {
        const shadow_rect = rect.offset(sh.offset.x, sh.offset.y);
        const blur = @max(0.5, sh.blur);
        const padded = Rect.init(
            shadow_rect.x - blur,
            shadow_rect.y - blur,
            shadow_rect.w + blur * 2,
            shadow_rect.h + blur * 2,
        );
        const sarea = PixelRect.fromRect(padded).intersect(clip);
        if (!sarea.isEmpty()) {
            const scenter = shadow_rect.center();
            const shalf = geometry.Vec2{ .x = shadow_rect.w / 2, .y = shadow_rect.h / 2 };
            const sradius = std.math.clamp(radius, 0, @min(shadow_rect.w, shadow_rect.h) / 2);
            const shadow_a: f32 = @floatFromInt(sh.color.a);
            var sy = sarea.y;
            while (sy < sarea.bottom()) : (sy += 1) {
                const py = @as(f32, @floatFromInt(sy)) + 0.5;
                const row = surface.rowOffset(sy);
                var sx = sarea.x;
                while (sx + 8 <= sarea.right()) : (sx += 8) {
                    const px = @as(Vec8f32, @splat(@as(f32, @floatFromInt(sx)) + 0.5)) + lane_offsets;
                    const dist = roundedBoxDistance(px, py, scenter, shalf, sradius);
                    inline for (0..8) |lane| {
                        const dd = dist[lane];
                        const cov = if (dd <= 0) @as(f32, 1) else @max(smoothFalloff(dd, blur), smoothFalloff(dd, blur * 2.4) * 0.35);
                        const a: u8 = @intFromFloat(shadow_a * cov);
                        if (a != 0) {
                            const idx = row + @as(usize, @intCast(sx + @as(i32, lane)));
                            surface.pixels[idx] = blendAlpha(surface.pixels[idx], sh.color, a);
                        }
                    }
                }
                while (sx < sarea.right()) : (sx += 1) {
                    const dx = @as(f32, @floatFromInt(sx)) + 0.5 - scenter.x;
                    const dy = @as(f32, @floatFromInt(sy)) + 0.5 - scenter.y;
                    const qx = @abs(dx) - @max(0, shalf.x - sradius);
                    const qy = @abs(dy) - @max(0, shalf.y - sradius);
                    const ox = @max(qx, 0);
                    const oy = @max(qy, 0);
                    const dist = @sqrt(ox * ox + oy * oy) + @min(@max(qx, qy), 0) - sradius;
                    const cov = if (dist <= 0) @as(f32, 1) else @max(smoothFalloff(dist, blur), smoothFalloff(dist, blur * 2.4) * 0.35);
                    const a: u8 = @intFromFloat(shadow_a * cov);
                    if (a != 0) surface.pixels[row + @as(usize, @intCast(sx))] = blendAlpha(surface.pixels[row + @as(usize, @intCast(sx))], sh.color, a);
                }
            }
        }
    }

    const area = PixelRect.fromRect(rect).intersect(clip);
    if (area.isEmpty()) return;

    const border_width = if (cmd.border) |b| @max(0, b.width) else 0;
    const inner_radius = @max(0, radius - border_width);
    const inner_half = geometry.Vec2{
        .x = @max(0, half.x - border_width),
        .y = @max(0, half.y - border_width),
    };
    const has_border = cmd.border != null and border_width > 0;

    const border_a: f32 = if (cmd.border) |b| @floatFromInt(b.color.a) else 0;
    const border_color = if (cmd.border) |b| b.color else Color.transparent;

    var y = area.y;
    while (y < area.bottom()) : (y += 1) {
        const py = @as(f32, @floatFromInt(y)) + 0.5;
        const row = surface.rowOffset(y);
        const fill_color = if (cmd.gradient) |g|
            Color.lerp(g.top, g.bottom, std.math.clamp((py - rect.y) / @max(1, rect.h), 0, 1))
        else
            cmd.fill;
        const fill_a: f32 = @floatFromInt(fill_color.a);

        // Rows in the straight middle section are fully covered away from the
        // rounded corners; fill those spans with plain SIMD stores instead of
        // evaluating the distance field pixel by pixel.
        const straight_y = py >= rect.y + radius + 1 and py <= rect.bottom() - radius - 1;
        const straight_x0: i32 = @intFromFloat(@ceil(rect.x + radius + 1));
        const straight_x1: i32 = @intFromFloat(@floor(rect.right() - radius - 1));

        var x = area.x;
        while (x < area.right()) : (x += 8) {
            if (straight_y and fill_color.a == 255 and x >= straight_x0 and x + 8 <= straight_x1) {
                const v: Vec8u32 = @splat(fill_color.toU32());
                const dst: *align(4) Vec8u32 = @ptrCast(&surface.pixels[row + @as(usize, @intCast(x))]);
                dst.* = v;
                continue;
            }
            const px = @as(Vec8f32, @splat(@as(f32, @floatFromInt(x)) + 0.5)) + lane_offsets;
            const dist_outer = roundedBoxDistance(px, py, center, half, radius);
            const outer = coverage(dist_outer);
            const inner = if (has_border)
                coverage(roundedBoxDistance(px, py, center, inner_half, inner_radius))
            else
                @as(Vec8f32, @splat(0));

            inline for (0..8) |lane| {
                const pxx: i32 = x + @as(i32, lane);
                if (pxx < area.right()) {
                    const o = std.math.clamp(outer[lane], 0, 1);
                    if (o > 0) {
                        const idx = row + @as(usize, @intCast(pxx));
                        if (has_border) {
                            const i = std.math.clamp(inner[lane], 0, 1);
                            const fa: u8 = @intFromFloat(fill_a * i);
                            const ba: u8 = @intFromFloat(border_a * @max(0, o - i));
                            surface.pixels[idx] = blendAlpha(surface.pixels[idx], fill_color, fa);
                            surface.pixels[idx] = blendAlpha(surface.pixels[idx], border_color, ba);
                        } else {
                            const fa: u8 = @intFromFloat(fill_a * o);
                            const dithered = if (cmd.gradient != null) offsetColor(fill_color, bayerAt(pxx, y)) else fill_color;
                            surface.pixels[idx] = blendAlpha(surface.pixels[idx], dithered, fa);
                        }
                        if (cmd.rim) |rim_color| {
                            if (py < center.y) {
                                const edge = std.math.clamp(1.0 + dist_outer[lane], 0, 1);
                                const ra: u8 = @intFromFloat(@as(f32, @floatFromInt(rim_color.a)) * edge);
                                surface.pixels[idx] = blendAlpha(surface.pixels[idx], rim_color, ra);
                            }
                        }
                    }
                }
            }
        }
    }
}

const Coverage = struct { r: f32 = 0, g: f32 = 0, b: f32 = 0 };

/// Bilinear sample of a glyph's RGB subpixel coverage at source coordinates.
inline fn sampleGlyph(a: *const font.Atlas, g: font.Glyph, sx: f32, sy: f32) Coverage {
    const fx0 = @floor(sx);
    const fy0 = @floor(sy);
    const fx = sx - fx0;
    const fy = sy - fy0;
    const x0: i32 = @intFromFloat(fx0);
    const y0: i32 = @intFromFloat(fy0);

    const c00 = coverageAt(a, g, x0, y0);
    const c10 = coverageAt(a, g, x0 + 1, y0);
    const c01 = coverageAt(a, g, x0, y0 + 1);
    const c11 = coverageAt(a, g, x0 + 1, y0 + 1);
    const w00 = (1 - fx) * (1 - fy);
    const w10 = fx * (1 - fy);
    const w01 = (1 - fx) * fy;
    const w11 = fx * fy;
    return .{
        .r = c00.r * w00 + c10.r * w10 + c01.r * w01 + c11.r * w11,
        .g = c00.g * w00 + c10.g * w10 + c01.g * w01 + c11.g * w11,
        .b = c00.b * w00 + c10.b * w10 + c01.b * w01 + c11.b * w11,
    };
}

inline fn coverageAt(a: *const font.Atlas, g: font.Glyph, x: i32, y: i32) Coverage {
    if (x < 0 or y < 0 or x >= @as(i32, g.width) or y >= @as(i32, g.height)) return .{};
    const c = font.coverage(a, g, @intCast(x), @intCast(y));
    return .{
        .r = @as(f32, @floatFromInt(c[0])) / 255.0,
        .g = @as(f32, @floatFromInt(c[1])) / 255.0,
        .b = @as(f32, @floatFromInt(c[2])) / 255.0,
    };
}

/// Per-channel source-over for LCD subpixel coverage.
inline fn blendSubpixel(dst: u32, color: Color, cr: f32, cg: f32, cb: f32) u32 {
    const dr: f32 = @floatFromInt((dst >> 16) & 0xff);
    const dg: f32 = @floatFromInt((dst >> 8) & 0xff);
    const db: f32 = @floatFromInt(dst & 0xff);
    const nr: u8 = @intFromFloat(std.math.clamp(@round(@as(f32, @floatFromInt(color.r)) * cr + dr * (1 - cr)), 0, 255));
    const ng: u8 = @intFromFloat(std.math.clamp(@round(@as(f32, @floatFromInt(color.g)) * cg + dg * (1 - cg)), 0, 255));
    const nb: u8 = @intFromFloat(std.math.clamp(@round(@as(f32, @floatFromInt(color.b)) * cb + db * (1 - cb)), 0, 255));
    return 0xff000000 | (@as(u32, nr) << 16) | (@as(u32, ng) << 8) | nb;
}

/// Anti-aliased glyph atlas text. At scale 1 the atlas is sampled exactly; at
/// larger scales it is bilinearly magnified so headings stay smooth instead of
/// turning into blocks.
fn drawText(surface: Surface, cmd: draw.TextCommand, clip: PixelRect) void {
    const scale: u32 = @max(1, cmd.scale);
    const sf: f32 = @floatFromInt(scale);
    const scale_i: i32 = @intCast(scale);
    const atlas = font.atlasForScale(cmd.scale);
    const start_x = cmd.pos.x;
    var pen_x = cmd.pos.x;
    var pen_y = cmd.pos.y;
    var prev_ch: ?u8 = null;

    for (cmd.text) |ch| {
        if (ch == '\n') {
            pen_x = start_x;
            pen_y += @floatFromInt(font.line_height * scale);
            prev_ch = null;
            continue;
        }
        if (prev_ch) |p| pen_x += @as(f32, @floatFromInt(font.kern(p, ch))) * sf;
        // Base metrics drive layout; the selected atlas only supplies coverage.
        const g = font.glyph(ch);
        const ag = font.glyphIn(atlas, ch);
        const gx = pen_x + @as(f32, @floatFromInt(@as(i32, g.bearing_x) * scale_i));
        const gy = pen_y + @as(f32, @floatFromInt(@as(i32, font.ascent) - @as(i32, g.bearing_y))) * sf;

        const dw: f32 = @floatFromInt(@as(u32, g.width) * scale);
        const dh: f32 = @floatFromInt(@as(u32, g.height) * scale);
        const area = PixelRect.fromRect(.{ .x = gx, .y = gy, .w = dw, .h = dh }).intersect(clip);

        if (!area.isEmpty() and ag.width > 0 and ag.height > 0) {
            const ca = @as(f32, @floatFromInt(cmd.color.a)) / 255.0;
            const exact = ag.width == @as(u32, g.width) * scale and
                ag.height == @as(u32, g.height) * scale and
                gx == @floor(gx) and gy == @floor(gy);
            if (exact) {
                // One atlas pixel per destination pixel: skip empty pixels
                // and sample the RGB coverage directly.
                const ox: i32 = @intFromFloat(gx);
                const oy: i32 = @intFromFloat(gy);
                var ay: u32 = 0;
                while (ay < ag.height) : (ay += 1) {
                    const yy = oy + @as(i32, @intCast(ay));
                    if (yy < clip.y or yy >= clip.bottom()) continue;
                    const row = surface.rowOffset(yy);
                    var ax: u32 = 0;
                    while (ax < ag.width) : (ax += 1) {
                        const xx = ox + @as(i32, @intCast(ax));
                        if (xx < clip.x or xx >= clip.right()) continue;
                        const c = font.coverage(atlas, ag, ax, ay);
                        if ((c[0] | c[1] | c[2]) == 0) continue;
                        const cr = @as(f32, @floatFromInt(c[0])) / 255.0 * ca;
                        const cg = @as(f32, @floatFromInt(c[1])) / 255.0 * ca;
                        const cb = @as(f32, @floatFromInt(c[2])) / 255.0 * ca;
                        const idx = row + @as(usize, @intCast(xx));
                        surface.pixels[idx] = blendSubpixel(surface.pixels[idx], cmd.color, cr, cg, cb);
                    }
                }
                pen_x += @as(f32, @floatFromInt(g.advance)) * sf;
                prev_ch = ch;
                continue;
            }
            const inv_w = 1.0 / dw;
            const inv_h = 1.0 / dh;
            const src_w: f32 = @floatFromInt(ag.width);
            const src_h: f32 = @floatFromInt(ag.height);
            var y = area.y;
            while (y < area.bottom()) : (y += 1) {
                const v = (@as(f32, @floatFromInt(y)) + 0.5 - gy) * inv_h;
                const sy = v * src_h - 0.5;
                const row = surface.rowOffset(y);
                var x = area.x;
                while (x < area.right()) : (x += 1) {
                    const u = (@as(f32, @floatFromInt(x)) + 0.5 - gx) * inv_w;
                    const sx = u * src_w - 0.5;
                    const cov = sampleGlyph(atlas, ag, sx, sy);
                    const cr = cov.r * ca;
                    const cg = cov.g * ca;
                    const cb = cov.b * ca;
                    if (cr + cg + cb <= 0) continue;
                    const idx = row + @as(usize, @intCast(x));
                    surface.pixels[idx] = blendSubpixel(surface.pixels[idx], cmd.color, cr, cg, cb);
                }
            }
        }
        pen_x += @as(f32, @floatFromInt(g.advance)) * sf;
        prev_ch = ch;
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn testSurface(pixels: []u32, w: u32, h: u32) Surface {
    @memset(pixels, 0xff101010);
    return Surface.init(pixels, w, h);
}

test "opaque fill is clipped and uses the SIMD path for the bulk" {
    var px: [17 * 9]u32 = undefined;
    const s = testSurface(&px, 17, 9);
    render(s, &.{.{ .rect = .{ .rect = Rect.init(-3, -2, 12, 5), .color = Color.hex(0xff0000) } }});
    // Inside part: x in [0,9), y in [0,3).
    try std.testing.expectEqual(@as(u32, 0xffff0000), px[0]);
    try std.testing.expectEqual(@as(u32, 0xffff0000), px[8]);
    try std.testing.expectEqual(@as(u32, 0xff101010), px[9]);
    try std.testing.expectEqual(@as(u32, 0xff101010), px[3 * 17]);
    // Tail of a row (width 9 -> one 8-wide vector + one scalar).
    try std.testing.expectEqual(@as(u32, 0xffff0000), px[2 * 17 + 8]);
}

test "alpha blending moves toward the source" {
    var px: [2 * 2]u32 = undefined;
    const s = testSurface(&px, 2, 2);
    render(s, &.{.{ .rect = .{ .rect = Rect.init(0, 0, 2, 2), .color = Color.rgba(255, 255, 255, 128) } }});
    const c = px[0];
    const r: u8 = @intCast((c >> 16) & 0xff);
    // Halfway between 0x10 and 0xff is ~0x87.
    try std.testing.expect(r >= 0x83 and r <= 0x8a);
    // Repeated blending approaches white.
    render(s, &.{.{ .rect = .{ .rect = Rect.init(0, 0, 2, 2), .color = Color.rgba(255, 255, 255, 128) } }});
    const r2: u8 = @intCast((px[0] >> 16) & 0xff);
    try std.testing.expect(r2 > r);
}

test "rounded rect SDF: solid center, transparent corners, AA edge" {
    var px: [32 * 32]u32 = undefined;
    const s = testSurface(&px, 32, 32);
    render(s, &.{.{ .rounded_rect_sdf = .{
        .rect = Rect.init(2, 2, 28, 28),
        .radius = 10,
        .fill = Color.white,
    } }});
    const center = px[16 * 32 + 16];
    try std.testing.expectEqual(@as(u32, 0xffffffff), center);
    try std.testing.expectEqual(@as(u32, 0xff101010), px[3 * 32 + 3]); // outside corner arc
    try std.testing.expectEqual(@as(u32, 0xffffffff), px[16 * 32 + 3]); // left edge
    // The corner arc must contain at least one partially covered pixel.
    var partial = false;
    var y: usize = 2;
    while (y < 14) : (y += 1) {
        var x: usize = 2;
        while (x < 14) : (x += 1) {
            const channel = (px[y * 32 + x] >> 16) & 0xff;
            if (channel > 0x20 and channel < 0xf0) partial = true;
        }
    }
    try std.testing.expect(partial);
}

test "rounded rect border leaves the fill inside" {
    var px: [40 * 40]u32 = undefined;
    const s = testSurface(&px, 40, 40);
    render(s, &.{.{ .rounded_rect_sdf = .{
        .rect = Rect.init(4, 4, 32, 32),
        .radius = 8,
        .fill = Color.hex(0x00ff00),
        .border = .{ .width = 2, .color = Color.hex(0xff0000) },
    } }});
    // Top edge center is border red; deep center is fill green.
    try std.testing.expectEqual(@as(u32, 0xffff0000), px[4 * 40 + 20]);
    try std.testing.expectEqual(@as(u32, 0xff00ff00), px[20 * 40 + 20]);
}

test "clip stack limits drawing and restores" {
    var px: [10 * 10]u32 = undefined;
    const s = testSurface(&px, 10, 10);
    render(s, &.{
        .{ .push_clip = Rect.init(0, 0, 5, 5) },
        .{ .rect = .{ .rect = Rect.init(0, 0, 10, 10), .color = Color.hex(0xff0000) } },
        .{ .pop_clip = {} },
        .{ .rect = .{ .rect = Rect.init(6, 6, 2, 2), .color = Color.hex(0x00ff00) } },
    });
    try std.testing.expectEqual(@as(u32, 0xffff0000), px[0]);
    try std.testing.expectEqual(@as(u32, 0xff101010), px[6 * 10 + 6 - 1]);
    try std.testing.expectEqual(@as(u32, 0xff00ff00), px[6 * 10 + 6]);
}

test "text produces glyph pixels" {
    var px: [16 * 16]u32 = undefined;
    const s = testSurface(&px, 16, 16);
    render(s, &.{.{ .text = .{
        .pos = .{ .x = 1, .y = 1 },
        .text = "A",
        .color = Color.white,
        .scale = 1,
    } }});
    var lit: usize = 0;
    for (px) |p| {
        if ((p >> 16) & 0xff > 0x80) lit += 1;
    }
    try std.testing.expect(lit > 5);
}

test "vertical gradient interpolates between its stops" {
    var px: [1 * 16]u32 = undefined;
    const s = testSurface(&px, 1, 16);
    render(s, &.{.{ .linear_gradient = .{
        .rect = Rect.init(0, 0, 1, 16),
        .from = Color.hex(0x000000),
        .to = Color.hex(0xffffff),
    } }});
    const first = px[0] & 0xff;
    const last = px[15] & 0xff;
    try std.testing.expect(first < 16);
    try std.testing.expect(last > 239);
    try std.testing.expect(px[8] & 0xff > first);
    try std.testing.expect(px[8] & 0xff < last);
}

test "renderRegion only touches the requested region" {
    var px: [10 * 10]u32 = undefined;
    const s = testSurface(&px, 10, 10);
    renderRegion(s, &.{.{ .rect = .{ .rect = Rect.init(0, 0, 10, 10), .color = Color.hex(0xff0000) } }}, .{ .x = 3, .y = 3, .w = 2, .h = 2 });
    try std.testing.expectEqual(@as(u32, 0xff101010), px[0]);
    try std.testing.expectEqual(@as(u32, 0xffff0000), px[3 * 10 + 3]);
    try std.testing.expectEqual(@as(u32, 0xff101010), px[5 * 10 + 5]);
}

test "horizontal gradient interpolates across the row" {
    var px: [16 * 1]u32 = undefined;
    const s = testSurface(&px, 16, 1);
    render(s, &.{.{ .linear_gradient = .{
        .rect = Rect.init(0, 0, 16, 1),
        .from = Color.hex(0x000000),
        .to = Color.hex(0xffffff),
        .axis = .horizontal,
    } }});
    try std.testing.expect((px[0] & 0xff) < 16);
    try std.testing.expect((px[15] & 0xff) > 239);
    try std.testing.expect((px[8] & 0xff) > (px[0] & 0xff));
}

test "radial gradient is strongest at the center" {
    var px: [32 * 32]u32 = undefined;
    const s = testSurface(&px, 32, 32);
    render(s, &.{.{ .radial_gradient = .{
        .rect = Rect.init(0, 0, 32, 32),
        .center = .{ .x = 16, .y = 16 },
        .radius = 16,
        .inner = Color.hex(0xffffff),
        .outer = Color.hex(0x000000),
    } }});
    const center = px[16 * 32 + 16] & 0xff;
    const corner = px[0] & 0xff;
    try std.testing.expect(center > 220);
    try std.testing.expect(corner < 40);
}

test "rounded rect gradient fill varies vertically" {
    var px: [40 * 40]u32 = undefined;
    const s = testSurface(&px, 40, 40);
    render(s, &.{.{ .rounded_rect_sdf = .{
        .rect = Rect.init(4, 4, 32, 32),
        .radius = 8,
        .fill = Color.hex(0x000000),
        .gradient = .{ .top = Color.hex(0xffffff), .bottom = Color.hex(0x000000) },
    } }});
    const top = px[10 * 40 + 20] & 0xff;
    const bottom = px[30 * 40 + 20] & 0xff;
    try std.testing.expect(top > 200);
    try std.testing.expect(bottom < 60);
}

test "rim light brightens the top edge only" {
    var a: [40 * 40]u32 = undefined;
    var b: [40 * 40]u32 = undefined;
    const sa = testSurface(&a, 40, 40);
    const sb = testSurface(&b, 40, 40);
    const base: draw.RoundedRectCommand = .{
        .rect = Rect.init(4, 4, 32, 32),
        .radius = 8,
        .fill = Color.hex(0x222222),
        .border = .{ .width = 1, .color = Color.hex(0x444444) },
    };
    render(sa, &.{.{ .rounded_rect_sdf = base }});
    var lit = base;
    lit.rim = Color.rgba(255, 255, 255, 60);
    render(sb, &.{.{ .rounded_rect_sdf = lit }});
    const top = 4 * 40 + 20;
    const bottom = 35 * 40 + 20;
    try std.testing.expect((b[top] & 0xff) > (a[top] & 0xff));
    try std.testing.expectEqual(a[bottom], b[bottom]);
}

test "bayer matrix produces the expected ordered pattern" {
    try std.testing.expectEqual(@as(f32, -0.5), bayerAt(0, 0));
    try std.testing.expectEqual(@as(f32, 0), bayerAt(1, 0));
    try std.testing.expectEqual(@as(f32, 0.4375), bayerAt(0, 3));
    try std.testing.expectEqual(bayerAt(0, 0), bayerAt(4, 8));
}

test "rounded rect shadow darkens outside the shape" {
    var px: [48 * 48]u32 = undefined;
    const s = testSurface(&px, 48, 48);
    render(s, &.{.{ .rounded_rect_sdf = .{
        .rect = Rect.init(10, 10, 20, 20),
        .radius = 6,
        .fill = Color.hex(0xff0000),
        .shadow = .{ .offset = .{ .x = 0, .y = 4 }, .blur = 10, .color = Color.rgba(0, 0, 0, 200) },
    } }});
    // Just below the shape (shadow region) is darker than the background.
    try std.testing.expect((px[34 * 48 + 24] & 0xff) < 0x10);
    // Far corner is untouched.
    try std.testing.expectEqual(@as(u32, 0xff101010), px[0]);
}

test "image command copies a cached layer" {
    var layer: [8 * 8]u32 = undefined;
    @memset(&layer, 0xffff0000);
    var px: [8 * 8]u32 = undefined;
    const s = testSurface(&px, 8, 8);
    render(s, &.{.{ .image = .{ .rect = Rect.init(2, 3, 4, 4), .pixels = &layer, .stride = 8 } }});
    try std.testing.expectEqual(@as(u32, 0xffff0000), px[3 * 8 + 2]);
    try std.testing.expectEqual(@as(u32, 0xffff0000), px[6 * 8 + 5]);
    try std.testing.expectEqual(@as(u32, 0xff101010), px[3 * 8 + 6]);
}

test "LCD coverage varies per channel at glyph edges" {
    var px: [16 * 16]u32 = undefined;
    const s = testSurface(&px, 16, 16);
    render(s, &.{.{ .text = .{
        .pos = .{ .x = 1, .y = 1 },
        .text = "A",
        .color = Color.white,
        .scale = 1,
    } }});
    var fringed = false;
    for (px) |p| {
        const ri: i32 = @intCast((p >> 16) & 0xff);
        const gi: i32 = @intCast((p >> 8) & 0xff);
        const bi: i32 = @intCast(p & 0xff);
        if (@max(ri, @max(gi, bi)) - @min(ri, @min(gi, bi)) > 6) fringed = true;
    }
    try std.testing.expect(fringed);
}

test "banded parallel rendering matches the serial result pixel for pixel" {
    var px_serial: [200 * 300]u32 = undefined;
    var px_parallel: [200 * 300]u32 = undefined;
    const a = testSurface(&px_serial, 200, 300);
    const b = testSurface(&px_parallel, 200, 300);
    const commands = [_]DrawCommand{
        .{ .rect = .{ .rect = Rect.init(0, 0, 200, 300), .color = Color.hex(0x203040) } },
        .{ .rounded_rect_sdf = .{
            .rect = Rect.init(10, 10, 120, 80),
            .radius = 12,
            .fill = Color.rgba(200, 40, 40, 90),
            .shadow = .{ .offset = .{ .x = 0, .y = 6 }, .blur = 12, .color = Color.rgba(0, 0, 0, 160) },
        } },
        .{ .text = .{ .pos = .{ .x = 8, .y = 30 }, .text = "parallel bands", .color = Color.white, .scale = 2 } },
        .{ .linear_gradient = .{
            .rect = Rect.init(0, 150, 200, 100),
            .from = Color.hex(0xffffff),
            .to = Color.hex(0x000000),
        } },
    };
    const region = PixelRect{ .x = 0, .y = 0, .w = 200, .h = 300 };
    renderRegion(a, &commands, region);
    // Zero threshold forces the banded path even on this small surface.
    renderRegionsThreshold(b, &commands, &.{region}, 4, 0);
    try std.testing.expectEqualSlices(u32, &px_serial, &px_parallel);
}
