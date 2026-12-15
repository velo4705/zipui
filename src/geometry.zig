//! Fundamental geometry types shared by layout, widgets and the rasterizer.
//!
//! Layout math is done in single-precision floating point. Conversion to the
//! integer pixel grid happens once, at the rasterizer boundary, via
//! `PixelRect.fromRect`.

const std = @import("std");

pub const Vec2 = struct {
    x: f32 = 0,
    y: f32 = 0,

    pub const zero: Vec2 = .{};

    pub fn init(x: f32, y: f32) Vec2 {
        return .{ .x = x, .y = y };
    }

    pub fn splat(v: f32) Vec2 {
        return .{ .x = v, .y = v };
    }

    pub fn add(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }

    pub fn sub(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }

    pub fn eql(a: Vec2, b: Vec2) bool {
        return a.x == b.x and a.y == b.y;
    }
};

/// A rectangle in layout space. `x`/`y` is the top-left corner; `w`/`h` are
/// extents. Rectangles with non-positive extents are empty.
pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub const zero: Rect = .{};

    pub fn init(x: f32, y: f32, w: f32, h: f32) Rect {
        return .{ .x = x, .y = y, .w = w, .h = h };
    }

    pub fn fromSize(w: f32, h: f32) Rect {
        return .{ .w = w, .h = h };
    }

    pub fn right(self: Rect) f32 {
        return self.x + self.w;
    }

    pub fn bottom(self: Rect) f32 {
        return self.y + self.h;
    }

    pub fn center(self: Rect) Vec2 {
        return .{ .x = self.x + self.w / 2, .y = self.y + self.h / 2 };
    }

    pub fn isEmpty(self: Rect) bool {
        return self.w <= 0 or self.h <= 0;
    }

    pub fn contains(self: Rect, p: Vec2) bool {
        return p.x >= self.x and p.y >= self.y and p.x < self.right() and p.y < self.bottom();
    }

    pub fn intersects(self: Rect, other: Rect) bool {
        return !self.isEmpty() and !other.isEmpty() and
            self.x < other.right() and other.x < self.right() and
            self.y < other.bottom() and other.y < self.bottom();
    }

    pub fn intersect(self: Rect, other: Rect) Rect {
        const x0 = @max(self.x, other.x);
        const y0 = @max(self.y, other.y);
        const x1 = @min(self.right(), other.right());
        const y1 = @min(self.bottom(), other.bottom());
        if (x1 <= x0 or y1 <= y0) return .{ .x = x0, .y = y0 };
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    pub fn unionWith(self: Rect, other: Rect) Rect {
        if (self.isEmpty()) return other;
        if (other.isEmpty()) return self;
        const x0 = @min(self.x, other.x);
        const y0 = @min(self.y, other.y);
        const x1 = @max(self.right(), other.right());
        const y1 = @max(self.bottom(), other.bottom());
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    pub fn inset(self: Rect, edges: Edges) Rect {
        return .{
            .x = self.x + edges.left,
            .y = self.y + edges.top,
            .w = @max(0, self.w - edges.left - edges.right),
            .h = @max(0, self.h - edges.top - edges.bottom),
        };
    }

    pub fn outset(self: Rect, edges: Edges) Rect {
        return .{
            .x = self.x - edges.left,
            .y = self.y - edges.top,
            .w = self.w + edges.left + edges.right,
            .h = self.h + edges.top + edges.bottom,
        };
    }

    pub fn offset(self: Rect, dx: f32, dy: f32) Rect {
        return .{ .x = self.x + dx, .y = self.y + dy, .w = self.w, .h = self.h };
    }

    pub fn eql(a: Rect, b: Rect) bool {
        return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h;
    }
};

/// Per-edge spacing, used for padding and margins.
pub const Edges = struct {
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,
    left: f32 = 0,

    pub const zero: Edges = .{};

    pub fn all(v: f32) Edges {
        return .{ .top = v, .right = v, .bottom = v, .left = v };
    }

    pub fn symmetric(x: f32, y: f32) Edges {
        return .{ .top = y, .right = x, .bottom = y, .left = x };
    }

    pub fn horizontal(self: Edges) f32 {
        return self.left + self.right;
    }

    pub fn vertical(self: Edges) f32 {
        return self.top + self.bottom;
    }

    /// Accepts either a scalar (`padding(8)`), an `Edges`, or an anonymous
    /// struct with `top`/`right`/`bottom`/`left` fields.
    pub fn from(value: anytype) Edges {
        return switch (@typeInfo(@TypeOf(value))) {
            .int, .comptime_int => .all(@floatFromInt(value)),
            .float, .comptime_float => .all(@floatCast(value)),
            .@"struct" => |info| blk: {
                const T = @TypeOf(value);
                if (T == Edges) break :blk value;
                var edges: Edges = .{};
                inline for (info.field_names) |name| {
                    if (comptime std.mem.eql(u8, name, "top")) edges.top = @field(value, name);
                    if (comptime std.mem.eql(u8, name, "right")) edges.right = @field(value, name);
                    if (comptime std.mem.eql(u8, name, "bottom")) edges.bottom = @field(value, name);
                    if (comptime std.mem.eql(u8, name, "left")) edges.left = @field(value, name);
                }
                break :blk edges;
            },
            else => @compileError("expected a number or Edges, got " ++ @typeName(@TypeOf(value))),
        };
    }
};

/// Integer rectangle on the pixel grid. This is the unit of damage tracking
/// and of the rasterizer's clipping.
pub const PixelRect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub const zero: PixelRect = .{};

    pub fn init(x: i32, y: i32, w: i32, h: i32) PixelRect {
        return .{ .x = x, .y = y, .w = w, .h = h };
    }

    /// Converts a layout rectangle to whole pixels, rounding outward so that
    /// fractional edges are never under-covered.
    pub fn fromRect(r: Rect) PixelRect {
        if (r.isEmpty()) return .{};
        const x0: i32 = @intFromFloat(@floor(r.x));
        const y0: i32 = @intFromFloat(@floor(r.y));
        const x1: i32 = @intFromFloat(@ceil(r.right()));
        const y1: i32 = @intFromFloat(@ceil(r.bottom()));
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }

    pub fn right(self: PixelRect) i32 {
        return self.x + self.w;
    }

    pub fn bottom(self: PixelRect) i32 {
        return self.y + self.h;
    }

    pub fn isEmpty(self: PixelRect) bool {
        return self.w <= 0 or self.h <= 0;
    }

    pub fn area(self: PixelRect) u64 {
        if (self.isEmpty()) return 0;
        return @as(u64, @intCast(self.w)) * @as(u64, @intCast(self.h));
    }

    pub fn intersect(self: PixelRect, other: PixelRect) PixelRect {
        const x0 = @max(self.x, other.x);
        const y0 = @max(self.y, other.y);
        const x1 = @min(self.right(), other.right());
        const y1 = @min(self.bottom(), other.bottom());
        if (x1 <= x0 or y1 <= y0) return .{ .x = x0, .y = y0 };
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    pub fn unionWith(self: PixelRect, other: PixelRect) PixelRect {
        if (self.isEmpty()) return other;
        if (other.isEmpty()) return self;
        const x0 = @min(self.x, other.x);
        const y0 = @min(self.y, other.y);
        const x1 = @max(self.right(), other.right());
        const y1 = @max(self.bottom(), other.bottom());
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    /// True when the rectangles overlap or share an edge. Used by damage
    /// merging to keep the number of presented regions small.
    pub fn touches(self: PixelRect, other: PixelRect) bool {
        if (self.isEmpty() or other.isEmpty()) return false;
        return self.x <= other.right() and other.x <= self.right() and
            self.y <= other.bottom() and other.y <= self.bottom();
    }

    pub fn eql(a: PixelRect, b: PixelRect) bool {
        return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h;
    }
};

/// Window dimensions in physical pixels.
pub const Size = struct {
    width: u32 = 0,
    height: u32 = 0,

    pub fn eql(a: Size, b: Size) bool {
        return a.width == b.width and a.height == b.height;
    }
};

test "Rect intersect and union" {
    const a = Rect.init(0, 0, 100, 100);
    const b = Rect.init(50, 50, 100, 100);
    const i = a.intersect(b);
    try std.testing.expectEqual(Rect.init(50, 50, 50, 50), i);
    const u = a.unionWith(b);
    try std.testing.expectEqual(Rect.init(0, 0, 150, 150), u);
    try std.testing.expect(a.contains(.{ .x = 0, .y = 0 }));
    try std.testing.expect(!a.contains(.{ .x = 100, .y = 0 }));
}

test "PixelRect rounds outward" {
    const r = Rect.init(1.2, 2.7, 10.1, 5.5);
    try std.testing.expectEqual(PixelRect.init(1, 2, 11, 7), PixelRect.fromRect(r));
    try std.testing.expectEqual(@as(u64, 77), PixelRect.fromRect(r).area());
}

test "Edges.from accepts scalars and structs" {
    try std.testing.expectEqual(Edges.all(4), Edges.from(4));
    try std.testing.expectEqual(Edges{ .top = 1, .right = 2, .bottom = 3, .left = 4 }, Edges.from(.{ .top = 1, .right = 2, .bottom = 3, .left = 4 }));
}
