//! Randomized input fuzzing for the widget loop.
//!
//! Feeds a fixed-seed stream of mouse moves, clicks, wheel scrolls, resizes and
//! raw byte "keystrokes" through a representative frame (layout, text input,
//! buttons, clip stack, damage tracking, rasterization). The test passes if the
//! process survives and the invariants below hold; a panic or out-of-bounds
//! access fails the build.

const std = @import("std");
const context_mod = @import("context.zig");
const input_mod = @import("input.zig");
const color = @import("color.zig");
const rasterizer = @import("render/rasterizer.zig");

const Context = context_mod.Context;
const Event = input_mod.Event;
const Theme = color.Theme;

fn randomKey(rand: std.Random) input_mod.Key {
    return switch (rand.uintLessThan(u8, 14)) {
        0 => .escape,
        1 => .enter,
        2 => .space,
        3 => .tab,
        4 => .backspace,
        5 => .left,
        6 => .right,
        7 => .up,
        8 => .down,
        9, 10, 11 => .{ .char = rand.int(u8) },
        else => .{ .unknown = rand.int(u32) },
    };
}

fn randomEvent(rand: std.Random, width: u32, height: u32) Event {
    const pos = context_mod.Vec2{
        .x = @floatFromInt(rand.intRangeAtMost(i32, -40, @intCast(width + 40))),
        .y = @floatFromInt(rand.intRangeAtMost(i32, -40, @intCast(height + 40))),
    };
    const button: input_mod.MouseButton = switch (rand.uintLessThan(u8, 3)) {
        0 => .left,
        1 => .middle,
        else => .right,
    };
    return switch (rand.uintLessThan(u8, 9)) {
        0, 1 => .{ .mouse_move = pos },
        2 => .{ .mouse_down = .{ .pos = pos, .button = button } },
        3 => .{ .mouse_up = .{ .pos = pos, .button = button } },
        4 => .{ .mouse_leave = {} },
        5 => .{ .scroll = .{
            .x = @floatFromInt(rand.intRangeAtMost(i32, -3, 3)),
            .y = @floatFromInt(rand.intRangeAtMost(i32, -3, 3)),
        } },
        6, 7 => .{ .key_down = .{
            .key = randomKey(rand),
            .mods = .{
                .shift = rand.boolean(),
                .ctrl = rand.boolean(),
                .alt = rand.boolean(),
            },
        } },
        else => .{ .key_up = .{ .key = randomKey(rand) } },
    };
}

test "50k randomized events never escape the widget loop" {
    var prng = std.Random.DefaultPrng.init(0x5eed_1234);
    const rand = prng.random();

    const max_w: u32 = 200;
    const max_h: u32 = 140;
    var ctx = Context.init(std.testing.allocator, .{ .width = max_w, .height = max_h }, Theme.dark);
    defer ctx.deinit();

    var pixels: [max_w * max_h]u32 = undefined;
    @memset(&pixels, 0xff101010);
    const surface = rasterizer.Surface.init(&pixels, max_w, max_h);

    var buf: [128]u8 = undefined;
    var len: usize = 0;
    var frames: usize = 0;
    while (frames < 50_000) : (frames += 1) {
        if (rand.uintLessThan(u8, 23) == 0) {
            ctx.setViewport(.{
                .width = rand.intRangeAtMost(u32, 1, max_w),
                .height = rand.intRangeAtMost(u32, 1, max_h),
            });
        }
        for (0..rand.intRangeAtMost(u8, 1, 3)) |_| {
            ctx.input.apply(randomEvent(rand, max_w, max_h));
        }

        ctx.beginFrame();
        {
            const col = ctx.column(.{ .padding = .all(4), .gap = 2 });
            defer col.end();
            _ = ctx.text("fuzz", .{ .color = ctx.theme.text, .id = 1 });
            _ = ctx.button("go", .{ .id = 2 });
            _ = ctx.textInput(.{ .id = 3, .buffer = &buf, .length = &len, .width = 100 });
            ctx.pushClip(.{ .x = 2, .y = 2, .w = 80, .h = 60 });
            _ = ctx.badge("tag", .{ .id = 4 });
            ctx.popClip();
            _ = ctx.textFmt("len {d}", .{len}, .{ .color = ctx.theme.text_muted, .id = 5 });
        }

        const commands = try ctx.endFrame();
        for (ctx.dirty.items()) |region| {
            rasterizer.renderRegion(surface, commands, region);
        }
        ctx.finishFrame();

        try std.testing.expect(len <= buf.len);
        for (ctx.dirty.items()) |region| {
            try std.testing.expect(region.w >= 0 and region.h >= 0);
        }
    }
}
