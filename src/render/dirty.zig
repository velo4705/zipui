//! Dirty-rectangle tracking.
//!
//! The renderer only touches pixels that changed. A `DirtyRectTracker`
//! collects damaged regions, clips them to the drawable, and coalesces
//! overlapping or touching rectangles so a frame is presented as a handful
//! of `PutImage`-style blits instead of one per widget.
//!
//! A tracker is bounded: it never allocates and keeps at most `max_rects`
//! regions. When full, the two regions whose union wastes the least area are
//! merged. `full` short-circuits everything to the whole drawable.

const std = @import("std");
const geometry = @import("../geometry.zig");

pub const PixelRect = geometry.PixelRect;

pub const max_rects = 16;

pub const DirtyRectTracker = struct {
    bounds: PixelRect = .{},
    rects: [max_rects]PixelRect = undefined,
    len: usize = 0,
    full: bool = false,

    pub fn init(bounds: PixelRect) DirtyRectTracker {
        var self: DirtyRectTracker = .{ .bounds = bounds };
        self.markFull();
        return self;
    }

    /// Rebind to a new drawable size. Existing damage is discarded and the
    /// whole new drawable is marked dirty (a resize invalidates everything).
    pub fn setBounds(self: *DirtyRectTracker, bounds: PixelRect) void {
        self.bounds = bounds;
        self.markFull();
    }

    pub fn reset(self: *DirtyRectTracker) void {
        self.len = 0;
        self.full = false;
    }

    pub fn markFull(self: *DirtyRectTracker) void {
        self.full = true;
        self.len = 1;
        self.rects[0] = self.bounds;
    }

    pub fn isEmpty(self: *const DirtyRectTracker) bool {
        return !self.full and self.len == 0;
    }

    /// Adds a damaged region, clipped to the drawable.
    pub fn mark(self: *DirtyRectTracker, rect: PixelRect) void {
        const r = rect.intersect(self.bounds);
        if (r.isEmpty() or self.full) return;

        // Merge with every existing region that overlaps or touches it.
        // Restarting after a merge handles chains (A~B, B~C).
        var merged = r;
        var i: usize = 0;
        while (i < self.len) {
            if (merged.touches(self.rects[i])) {
                merged = merged.unionWith(self.rects[i]);
                self.len -= 1;
                self.rects[i] = self.rects[self.len];
                i = 0;
            } else {
                i += 1;
            }
        }

        if (self.len < max_rects) {
            self.rects[self.len] = merged;
            self.len += 1;
            return;
        }

        // Full: merge into whichever region grows the least.
        var best: usize = 0;
        var best_cost: u64 = std.math.maxInt(u64);
        for (self.rects[0..self.len], 0..) |other, idx| {
            const u = merged.unionWith(other);
            const cost = u.area() - other.area();
            if (cost < best_cost) {
                best_cost = cost;
                best = idx;
            }
        }
        self.rects[best] = merged.unionWith(self.rects[best]);
    }

    pub fn items(self: *const DirtyRectTracker) []const PixelRect {
        return self.rects[0..self.len];
    }

    /// Total rasterized area if the tracker is rendered naively (regions are
    /// not guaranteed disjoint). Useful for diagnostics and tests.
    pub fn coveredArea(self: *const DirtyRectTracker) u64 {
        var total: u64 = 0;
        for (self.rects[0..self.len]) |r| total += r.area();
        return total;
    }
};

test "overlapping damage merges into one region" {
    var d = DirtyRectTracker.init(.{ .x = 0, .y = 0, .w = 100, .h = 100 });
    d.reset();
    d.mark(.{ .x = 0, .y = 0, .w = 20, .h = 20 });
    d.mark(.{ .x = 10, .y = 10, .w = 20, .h = 20 });
    try std.testing.expectEqual(@as(usize, 1), d.items().len);
    try std.testing.expectEqual(PixelRect{ .x = 0, .y = 0, .w = 30, .h = 30 }, d.items()[0]);
}

test "touching damage merges, disjoint damage does not" {
    var d = DirtyRectTracker.init(.{ .x = 0, .y = 0, .w = 100, .h = 100 });
    d.reset();
    d.mark(.{ .x = 0, .y = 0, .w = 10, .h = 10 });
    d.mark(.{ .x = 10, .y = 0, .w = 10, .h = 10 }); // shares an edge
    d.mark(.{ .x = 60, .y = 60, .w = 10, .h = 10 }); // far away
    try std.testing.expectEqual(@as(usize, 2), d.items().len);
    try std.testing.expectEqual(@as(u64, 20 * 10 + 100), d.coveredArea());
}

test "damage is clipped to bounds" {
    var d = DirtyRectTracker.init(.{ .x = 0, .y = 0, .w = 50, .h = 40 });
    d.reset();
    d.mark(.{ .x = -10, .y = -10, .w = 30, .h = 30 });
    try std.testing.expectEqual(@as(usize, 1), d.items().len);
    try std.testing.expectEqual(PixelRect{ .x = 0, .y = 0, .w = 20, .h = 20 }, d.items()[0]);
    d.mark(.{ .x = 100, .y = 100, .w = 5, .h = 5 });
    try std.testing.expectEqual(@as(usize, 1), d.items().len);
}

test "full damage short-circuits and survives marks" {
    var d = DirtyRectTracker.init(.{ .x = 0, .y = 0, .w = 80, .h = 60 });
    try std.testing.expect(d.full);
    try std.testing.expect(!d.isEmpty());
    d.mark(.{ .x = 1, .y = 1, .w = 2, .h = 2 });
    try std.testing.expectEqual(@as(usize, 1), d.items().len);
    try std.testing.expectEqual(PixelRect{ .x = 0, .y = 0, .w = 80, .h = 60 }, d.items()[0]);
    d.reset();
    try std.testing.expect(d.isEmpty());
    try std.testing.expect(!d.full);
}

test "tracker stays bounded and coalesces when full" {
    var d = DirtyRectTracker.init(.{ .x = 0, .y = 0, .w = 1000, .h = 1000 });
    d.reset();
    // 40 isolated 10x10 tiles: more than max_rects.
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        const x: i32 = @intCast((i % 8) * 100);
        const y: i32 = @intCast((i / 8) * 100);
        d.mark(.{ .x = x, .y = y, .w = 10, .h = 10 });
        try std.testing.expect(d.items().len <= max_rects);
    }
    // All 4000 damaged pixels are still covered by some region.
    var covered: u64 = 0;
    for (d.items()) |r| covered += r.area();
    try std.testing.expect(covered >= 4000);
}
