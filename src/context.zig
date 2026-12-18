//! Immediate-mode UI context: layout stack, widget helpers, command emission
//! and widget-level damage tracking.
//!
//! ## Frame lifecycle
//!
//! 1. The app feeds window events into `input` and marks damaged regions.
//! 2. `beginFrame` clears the command list and pushes a root column covering
//!    the viewport.
//! 3. The application builds widgets (usually inside a `defer frame.end()`).
//! 4. `endFrame` closes the root and returns the display list.
//! 5. The app rasterizes only `dirty` regions and presents them.
//! 6. `finishFrame` resets the per-frame arena (`.retain_capacity`), input
//!    edges and the damage list.
//!
//! Widgets never allocate from the general allocator: everything that lives
//! for one frame (formatted strings, mostly) comes from an arena that is
//! recycled every frame.

const std = @import("std");
const geometry = @import("geometry.zig");
const color_mod = @import("color.zig");
const draw = @import("draw.zig");
const input_mod = @import("input.zig");
const clipboard_mod = @import("clipboard.zig");
const font = @import("render/font.zig");
const dirty_mod = @import("render/dirty.zig");
const rasterizer = @import("render/rasterizer.zig");
const semantics_mod = @import("semantics.zig");

pub const Vec2 = geometry.Vec2;
pub const Rect = geometry.Rect;
pub const Edges = geometry.Edges;
pub const PixelRect = geometry.PixelRect;
pub const Size = geometry.Size;
pub const Color = color_mod.Color;
pub const Theme = color_mod.Theme;
pub const Border = draw.Border;
pub const Shadow = draw.Shadow;
pub const GradientAxis = draw.GradientAxis;
pub const DrawCommand = draw.DrawCommand;
pub const InputState = input_mod.InputState;
pub const DirtyRectTracker = dirty_mod.DirtyRectTracker;
pub const Semantics = semantics_mod.Tree;
pub const SemanticRole = semantics_mod.Role;
pub const Clipboard = clipboard_mod.Clipboard;
pub const KeyEvent = input_mod.KeyEvent;
pub const Modifiers = input_mod.Modifiers;

pub const Axis = enum { row, column };
pub const Align = enum { start, center, end, stretch };

pub const max_layout_depth = 48;
pub const max_widget_states = 256;
pub const max_animations = 64;
pub const max_layers = 8;

pub const FrameOptions = struct {
    padding: Edges = .{},
    gap: f32 = 0,
    cross_align: Align = .stretch,
    width: ?f32 = null,
    height: ?f32 = null,
    background: ?Color = null,
    radius: f32 = 0,
    border: ?Border = null,
    shadow: ?Shadow = null,
    rim: ?Color = null,
};

pub const TextOptions = struct {
    color: ?Color = null,
    scale: u8 = 1,
    /// Stable identity for damage tracking. Defaults to the call site.
    id: ?u64 = null,
};

pub const WrappedTextOptions = struct {
    color: ?Color = null,
    scale: u8 = 1,
    id: ?u64 = null,
    /// Wrap width. Null means the width available in the current scope.
    max_width: ?f32 = null,
    line_gap: f32 = 2,
};

pub const ScrollOptions = struct {
    id: ?u64 = null,
    width: ?f32 = null,
    /// Visible height. Null fills the remaining space in the current scope.
    height: ?f32 = null,
    /// Pixels scrolled per wheel notch.
    step: f32 = 48,
    scrollbar: bool = true,
};

/// Handle to an open scroll viewport. Close it with `end()`; content drawn in
/// between is clipped to the viewport and offset by the scroll position.
pub const ScrollArea = struct {
    ctx: *Context,
    index: usize,
    rect: Rect,
    slot: usize,
    scrollbar: bool,

    pub fn end(self: ScrollArea) void {
        self.ctx.endScroll(self);
    }
};

pub const ButtonVariant = enum { primary, secondary, ghost, danger };

pub const ButtonOptions = struct {
    id: ?u64 = null,
    min_width: f32 = 0,
    padding: Edges = .symmetric(16, 9),
    variant: ButtonVariant = .secondary,
};

pub const ButtonResult = struct {
    rect: Rect,
    hovered: bool,
    pressed: bool,
    clicked: bool,
};

pub const BadgeOptions = struct {
    id: ?u64 = null,
    fill: ?Color = null,
    text_color: ?Color = null,
    border: ?Border = null,
};

pub const TextInputOptions = struct {
    id: ?u64 = null,
    /// Storage edited in place.
    buffer: []u8,
    /// Current text length inside `buffer`, updated by the widget.
    length: *usize,
    placeholder: []const u8 = "",
    width: ?f32 = null,
    height: ?f32 = null,
    /// Inner padding, useful when drawing an icon or shortcut hint on top.
    left_pad: f32 = 12,
    right_pad: f32 = 12,
};

pub const TextInputResult = struct {
    rect: Rect,
    focused: bool,
    changed: bool,
    submitted: bool,
};

const LayoutFrame = struct {
    id: u64 = 0,
    axis: Axis,
    outer: Rect,
    content: Rect,
    padding: Edges,
    gap: f32,
    cross_align: Align,
    cursor: Vec2,
    max_cross: f32 = 0,
    count: usize = 0,
    explicit_width: ?f32 = null,
    explicit_height: ?f32 = null,
    background_cmd: ?usize = null,
    radius: f32 = 0,
    border: ?Border = null,
    background_color: ?Color = null,
    shadow: ?Shadow = null,
    rim: ?Color = null,
    /// True for scopes placed with `frameAt`: they do not consume flow space.
    out_of_flow: bool = false,

    fn recomputeContent(self: *LayoutFrame) void {
        self.content = self.outer.inset(self.padding);
        self.cursor = .{ .x = self.content.x, .y = self.content.y };
    }
};

const WidgetState = struct {
    id: u64 = 0,
    rect: PixelRect = .{},
    signature: u64 = 0,
    last_frame: u64 = 0,
};

const LayerState = struct {
    id: u64 = 0,
    signature: u64 = 0,
    pixels: []u32 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    valid: bool = false,
};

/// Handle to an in-progress layer capture. Draw between `beginLayer` and
/// `end`; the recorded commands are replaced by a single cached image blit.
pub const Layer = struct {
    ctx: *Context,
    index: usize,
    start: usize,
    rect: Rect,

    pub fn end(self: Layer) void {
        self.ctx.endLayer(self);
    }
};

const Animation = struct {
    id: u64 = 0,
    from: f32 = 0,
    to: f32 = 0,
    value: f32 = 0,
    start_ms: f64 = 0,
    duration_ms: f32 = 160,
    easing: Context.Easing = .out_cubic,
    active: bool = false,
};

/// Per-text-field edit state. The text itself lives in the caller's buffer;
/// only the caret and selection anchor have to survive between frames.
const TextCursor = struct {
    id: u64 = 0,
    cursor: usize = 0,
    /// Fixed end of the selection. Null means no selection; equal to `cursor`
    /// is treated as none.
    anchor: ?usize = null,

    fn selection(self: TextCursor, len: usize) ?TextSelection {
        const a = self.anchor orelse return null;
        const lo = @min(a, self.cursor);
        const hi = @min(@max(a, self.cursor), len);
        if (lo >= hi) return null;
        return .{ .start = lo, .end = hi };
    }
};

const TextSelection = struct {
    start: usize,
    end: usize,
};

/// Scroll offset for one viewport, kept across frames by id.
const ScrollState = struct {
    id: u64 = 0,
    offset: f32 = 0,
    content_h: f32 = 0,
    last_frame: u64 = 0,
};

/// Removes `start..end` from a length-prefixed buffer, returning the new len.
fn deleteRange(buf: []u8, len: usize, start: usize, end: usize) usize {
    const s = @min(start, len);
    const e = @min(end, len);
    if (e <= s) return len;
    std.mem.copyForwards(u8, buf[s .. len - (e - s)], buf[e..len]);
    return len - (e - s);
}

/// Replaces the current selection (or inserts at the caret) with `insert`,
/// updating the caret and clearing the anchor. Returns the new len.
fn replaceSelection(buf: []u8, len: usize, slot: *TextCursor, insert: []const u8) usize {
    var start = slot.cursor;
    var end = slot.cursor;
    if (slot.selection(len)) |sel| {
        start = sel.start;
        end = sel.end;
    }
    const room = buf.len - (len - (end - start));
    const n = @min(insert.len, room);
    const tail = len - end;
    std.mem.copyBackwards(u8, buf[start + n ..][0..tail], buf[end..][0..tail]);
    @memcpy(buf[start..][0..n], insert[0..n]);
    slot.cursor = start + n;
    slot.anchor = null;
    return len - (end - start) + n;
}

/// Nearest caret boundary for a pointer at `x` (in text-local pixels).
fn indexForX(text: []const u8, x: f32) usize {
    if (x <= 0) return 0;
    var best: usize = 0;
    var best_d: f32 = x;
    var i: usize = 1;
    while (i <= text.len) : (i += 1) {
        const d = @abs(font.measure(text[0..i], 1).w - x);
        if (d < best_d) {
            best_d = d;
            best = i;
        }
    }
    return best;
}

/// Normalizes clipboard text for a single-line field: newlines and tabs become
/// spaces, other control bytes are dropped. Writes over `buf` in place (the
/// write index never passes the read index) and returns the kept prefix.
fn sanitizePaste(buf: []u8, text: []const u8) []const u8 {
    var n: usize = 0;
    for (text) |c| {
        const out: ?u8 = if (c == '\n' or c == '\r' or c == '\t')
            ' '
        else if (c >= 0x20 and c != 0x7f)
            c
        else
            null;
        if (out) |o| {
            if (n < buf.len) {
                buf[n] = o;
                n += 1;
            }
        }
    }
    return buf[0..n];
}

/// A handle to a started layout scope. Builder methods mutate the scope in
/// place and return it again, enabling `ui.row().padding(8).gap(4)`.
pub const Frame = struct {
    ctx: *Context,
    index: usize,
    axis: Axis,

    pub fn padding(self: Frame, value: anytype) Frame {
        const f = &self.ctx.frames[self.index];
        f.padding = Edges.from(value);
        f.recomputeContent();
        return self;
    }

    pub fn gap(self: Frame, value: f32) Frame {
        self.ctx.frames[self.index].gap = value;
        return self;
    }

    pub fn cross(self: Frame, value: Align) Frame {
        self.ctx.frames[self.index].cross_align = value;
        return self;
    }

    pub fn width(self: Frame, value: f32) Frame {
        const f = &self.ctx.frames[self.index];
        f.outer.w = value;
        f.explicit_width = value;
        f.recomputeContent();
        return self;
    }

    pub fn height(self: Frame, value: f32) Frame {
        const f = &self.ctx.frames[self.index];
        f.outer.h = value;
        f.explicit_height = value;
        f.recomputeContent();
        return self;
    }

    pub fn background(self: Frame, value: Color) Frame {
        const f = &self.ctx.frames[self.index];
        f.background_color = value;
        if (f.background_cmd == null) {
            f.background_cmd = self.ctx.appendCommand(.{ .rect = .{ .rect = f.outer, .color = value } });
        }
        return self;
    }

    pub fn radius(self: Frame, value: f32) Frame {
        self.ctx.frames[self.index].radius = value;
        return self;
    }

    pub fn border(self: Frame, value: Border) Frame {
        const f = &self.ctx.frames[self.index];
        f.border = value;
        if (f.background_cmd == null) {
            f.background_cmd = self.ctx.appendCommand(.{ .rect = .{ .rect = f.outer, .color = .transparent } });
        }
        return self;
    }

    pub fn shadow(self: Frame, value: Shadow) Frame {
        const f = &self.ctx.frames[self.index];
        f.shadow = value;
        if (f.background_cmd == null) {
            f.background_cmd = self.ctx.appendCommand(.{ .rect = .{ .rect = f.outer, .color = .transparent } });
        }
        return self;
    }

    pub fn rim(self: Frame, value: Color) Frame {
        const f = &self.ctx.frames[self.index];
        f.rim = value;
        if (f.background_cmd == null) {
            f.background_cmd = self.ctx.appendCommand(.{ .rect = .{ .rect = f.outer, .color = .transparent } });
        }
        return self;
    }

    pub fn end(self: Frame) void {
        self.ctx.popFrame(self.index);
    }
};

pub const Context = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    commands: std.ArrayList(DrawCommand) = .empty,
    frames: [max_layout_depth]LayoutFrame = undefined,
    depth: usize = 0,
    viewport_rect: Rect = .{},
    input: InputState = .{},
    dirty: DirtyRectTracker = .{},
    states: [max_widget_states]WidgetState = std.mem.zeroes([max_widget_states]WidgetState),
    frame_index: u64 = 0,
    redraw_requested: bool = false,
    focused_id: ?u64 = null,
    click_consumed: bool = false,
    /// While true, widgets still render but ignore mouse and keyboard input.
    /// Apps raise it around background content while a modal or popup owns
    /// the interaction, then lower it before drawing the popup itself.
    input_locked: bool = false,
    text_cursors: [64]TextCursor = std.mem.zeroes([64]TextCursor),
    scroll_states: [64]ScrollState = std.mem.zeroes([64]ScrollState),
    /// Optional platform clipboard, wired by the app driver.
    clipboard: ?Clipboard = null,
    /// Accessibility nodes registered by widgets during this frame.
    semantics: semantics_mod.Tree = .{},
    /// Monotonic frame time in milliseconds, set by the app driver.
    frame_time_ms: f64 = 0,
    animations: [max_animations]Animation = std.mem.zeroes([max_animations]Animation),
    layers: [max_layers]LayerState = std.mem.zeroes([max_layers]LayerState),
    theme: Theme = Theme.dark,
    err: ?std.mem.Allocator.Error = null,

    pub fn init(gpa: std.mem.Allocator, size: Size, theme: Theme) Context {
        const rect = Rect.fromSize(@floatFromInt(size.width), @floatFromInt(size.height));
        return .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .viewport_rect = rect,
            .dirty = DirtyRectTracker.init(PixelRect.fromRect(rect)),
            .theme = theme,
        };
    }

    pub fn deinit(self: *Context) void {
        for (&self.layers) |*l| {
            if (l.pixels.len > 0) self.gpa.free(l.pixels);
        }
        self.commands.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn viewport(self: *const Context) Rect {
        return self.viewport_rect;
    }

    /// Rebinds to a new drawable size. Everything is repainted on resize.
    pub fn setViewport(self: *Context, size: Size) void {
        const rect = Rect.fromSize(@floatFromInt(size.width), @floatFromInt(size.height));
        self.viewport_rect = rect;
        self.dirty.setBounds(PixelRect.fromRect(rect));
    }

    pub fn invalidate(self: *Context, rect: PixelRect) void {
        self.dirty.mark(rect);
    }

    pub fn invalidateAll(self: *Context) void {
        self.dirty.markFull();
    }

    /// Asks the app loop to build one more frame immediately (used for state
    /// changes that need a second pass, such as a theme switch).
    pub fn requestRedraw(self: *Context) void {
        self.redraw_requested = true;
    }

    pub fn takeRedrawRequest(self: *Context) bool {
        const wanted = self.redraw_requested;
        self.redraw_requested = false;
        return wanted;
    }

    /// Starts capturing commands into a cached layer. The layer is rasterized
    /// once per `signature` and thereafter blitted as a single image command.
    /// Content must be opaque and drawn in surface coordinates.
    pub fn beginLayer(self: *Context, id: u64, rect: Rect, signature: u64) Layer {
        const w: u32 = @intFromFloat(@max(1, @ceil(rect.right())));
        const h: u32 = @intFromFloat(@max(1, @ceil(rect.bottom())));

        var chosen: ?usize = null;
        var free: ?usize = null;
        for (&self.layers, 0..) |*l, i| {
            if (l.id == id) {
                chosen = i;
                break;
            }
            if (free == null and l.pixels.len == 0) free = i;
        }
        const idx = chosen orelse blk: {
            const i = free orelse 0;
            if (self.layers[i].pixels.len > 0) self.gpa.free(self.layers[i].pixels);
            self.layers[i] = .{ .id = id };
            break :blk i;
        };
        const l = &self.layers[idx];
        if (l.width != w or l.height != h) {
            if (l.pixels.len > 0) self.gpa.free(l.pixels);
            l.pixels = self.gpa.alloc(u32, @as(usize, w) * h) catch blk: {
                self.err = error.OutOfMemory;
                break :blk &[_]u32{};
            };
            l.width = w;
            l.height = h;
            l.valid = false;
        }
        if (l.signature != signature) {
            l.signature = signature;
            l.valid = false;
        }
        return .{ .ctx = self, .index = idx, .start = self.commands.items.len, .rect = rect };
    }

    fn endLayer(self: *Context, layer: Layer) void {
        const l = &self.layers[layer.index];
        if (!l.valid and l.pixels.len > 0) {
            const surface = rasterizer.Surface.init(l.pixels, l.width, l.height);
            @memset(l.pixels, 0xff000000);
            rasterizer.render(surface, self.commands.items[layer.start..]);
            l.valid = true;
            // A changed layer is a single opaque image: damage its rect.
            self.dirty.mark(PixelRect.fromRect(layer.rect));
        }
        self.commands.items.len = layer.start;
        if (l.pixels.len > 0) {
            _ = self.appendCommand(.{ .image = .{
                .rect = layer.rect,
                .pixels = l.pixels,
                .stride = l.width,
            } });
        }
    }

    /// Eased value for a widget's hover/focus animation. Call once per widget
    /// per frame with a stable id; the app keeps ticking frames while any
    /// animation is still active, which keeps the damage confined to the
    /// widget's rectangle.
    /// Easing curves for `animateWith`.
    pub const Easing = enum { linear, out_cubic, in_out_cubic, out_back };

    pub fn ease(easing: Easing, t: f32) f32 {
        const x = std.math.clamp(t, 0, 1);
        return switch (easing) {
            .linear => x,
            .out_cubic => 1 - (1 - x) * (1 - x) * (1 - x),
            .in_out_cubic => if (x < 0.5)
                4 * x * x * x
            else
                1 - @as(f32, 8) * (1 - x) * (1 - x) * (1 - x) / 2,
            .out_back => blk: {
                const c1: f32 = 1.70158;
                const c3 = c1 + 1;
                const u = x - 1;
                break :blk 1 + c3 * u * u * u + c1 * u * u;
            },
        };
    }

    /// Animates a value toward `target` with the default ease-out curve.
    pub fn animate(self: *Context, id: u64, target: f32, duration_ms: f32) f32 {
        return self.animateWith(id, target, duration_ms, .out_cubic);
    }

    /// Returns an eased value that moves from its previous value to `target`
    /// over `duration_ms`. The app loop keeps ticking while any animation is
    /// active (`animationsActive`). A newly seen id starts at the target, so
    /// widgets do not animate in from zero on their first frame.
    pub fn animateWith(self: *Context, id: u64, target: f32, duration_ms: f32, easing: Easing) f32 {
        var chosen: ?*Animation = null;
        var free: ?*Animation = null;
        for (&self.animations) |*a| {
            if (a.id == id) {
                chosen = a;
                break;
            }
            if (free == null and !a.active) free = a;
        }
        const a = chosen orelse blk: {
            const slot = free orelse &self.animations[0];
            slot.* = .{ .id = id, .value = target, .to = target };
            break :blk slot;
        };
        if (a.to != target or a.duration_ms != duration_ms or a.easing != easing) {
            a.from = a.value;
            a.to = target;
            a.start_ms = self.frame_time_ms;
            a.duration_ms = @max(1, duration_ms);
            a.easing = easing;
            a.active = a.from != a.to;
        }
        if (!a.active) return a.to;
        const elapsed = self.frame_time_ms - a.start_ms;
        if (elapsed >= a.duration_ms) {
            a.value = a.to;
            a.active = false;
            return a.to;
        }
        const t = std.math.clamp(elapsed / a.duration_ms, 0, 1);
        const eased = ease(easing, @floatCast(t));
        a.value = a.from + (a.to - a.from) * eased;
        return a.value;
    }

    pub fn animationsActive(self: *const Context) bool {
        for (self.animations) |a| {
            if (a.active) return true;
        }
        return false;
    }

    /// First interactive widget under a mouse press claims the click. Later
    /// widgets in the same frame then know not to react to it.
    pub fn claimClick(self: *Context) bool {
        if (self.input_locked) return false;
        if (self.click_consumed) return false;
        self.click_consumed = true;
        return true;
    }

    pub fn beginFrame(self: *Context) void {
        std.debug.assert(self.depth == 0);
        self.commands.clearRetainingCapacity();
        self.semantics.clear();
        self.frame_index += 1;
        self.click_consumed = false;

        self.frames[0] = .{
            .axis = .column,
            .outer = self.viewport_rect,
            .content = self.viewport_rect,
            .padding = .{},
            .gap = 0,
            .cross_align = .stretch,
            .cursor = .{ .x = self.viewport_rect.x, .y = self.viewport_rect.y },
        };
        self.depth = 1;
    }

    /// Closes the root scope and returns the display list for this frame.
    pub fn endFrame(self: *Context) std.mem.Allocator.Error![]const DrawCommand {
        std.debug.assert(self.depth >= 1);
        // Be forgiving in release builds: close any scope the app forgot.
        while (self.depth > 1) {
            self.popFrame(self.depth - 1);
        }
        self.depth = 0;
        // Widgets that disappeared since last frame leave stale pixels behind;
        // retire their state and damage their old rectangles.
        self.retireMissingWidgets();
        if (self.err) |e| {
            self.err = null;
            return e;
        }
        return self.commands.items;
    }

    /// Releases per-frame resources. Call after presenting.
    pub fn finishFrame(self: *Context) void {
        _ = self.arena.reset(.retain_capacity);
        self.input.endFrame();
        self.dirty.reset();
    }

    fn appendCommand(self: *Context, cmd: DrawCommand) usize {
        const idx = self.commands.items.len;
        self.commands.append(self.gpa, cmd) catch |e| {
            self.err = e;
        };
        return idx;
    }

    fn patchCommand(self: *Context, idx: usize, cmd: DrawCommand) void {
        if (idx < self.commands.items.len) self.commands.items[idx] = cmd;
    }

    // -- layout ------------------------------------------------------------

    pub fn row(self: *Context, opts: FrameOptions) Frame {
        return self.pushFrame(.row, opts, callsiteId());
    }

    pub fn column(self: *Context, opts: FrameOptions) Frame {
        return self.pushFrame(.column, opts, callsiteId());
    }

    fn pushFrame(self: *Context, axis: Axis, opts: FrameOptions, id: u64) Frame {
        std.debug.assert(self.depth > 0);
        const parent = &self.frames[self.depth - 1];

        const avail_w = if (parent.axis == .row) parent.content.right() - parent.cursor.x else parent.content.w;
        const avail_h = if (parent.axis == .column) parent.content.bottom() - parent.cursor.y else parent.content.h;

        const w = opts.width orelse @max(0, avail_w);
        const h = opts.height orelse @max(0, avail_h);

        const x = if (parent.axis == .column) alignOffset(parent.content.x, parent.content.w, w, parent.cross_align) else parent.cursor.x;
        const y = if (parent.axis == .row) alignOffset(parent.content.y, parent.content.h, h, parent.cross_align) else parent.cursor.y;

        return self.pushFrameRect(.{ .x = x, .y = y, .w = w, .h = h }, axis, opts, id, opts.width, opts.height, false);
    }

    /// Starts a layout scope at an explicit rectangle, outside the parent's
    /// flow: the parent cursor does not advance. Overlays (modals, menus,
    /// tooltips) use this to place ordinary widgets at absolute positions.
    pub fn frameAt(self: *Context, rect: Rect, axis: Axis, opts: FrameOptions) Frame {
        return self.pushFrameRect(rect, axis, opts, callsiteId(), rect.w, rect.h, true);
    }

    /// Opens a scroll viewport. Content drawn until `end()` is laid out in a
    /// column, offset by the wheel position and clipped to `rect`. The offset
    /// is remembered per `opts.id` across frames.
    pub fn beginScroll(self: *Context, opts: ScrollOptions) ScrollArea {
        const id = opts.id orelse callsiteId();
        const rect = self.allocate(opts.width, opts.height orelse self.availableHeight());
        const slot = self.scrollSlot(id);
        const st = &self.scroll_states[slot];
        st.last_frame = self.frame_index;

        if (!self.input_locked and rect.contains(self.input.mouse)) {
            st.offset = @max(0, st.offset + self.input.scroll.y * opts.step);
        }

        self.semantics.add(.{ .id = id, .role = .scroll_area, .bounds = rect });
        const bar_w: f32 = if (opts.scrollbar) 8 else 0;
        self.pushClip(rect);
        const frame = self.pushFrameRect(
            .{ .x = rect.x, .y = rect.y - st.offset, .w = @max(0, rect.w - bar_w), .h = rect.h },
            .column,
            .{},
            id,
            @max(0, rect.w - bar_w),
            null,
            true,
        );
        return .{ .ctx = self, .index = frame.index, .rect = rect, .slot = slot, .scrollbar = opts.scrollbar };
    }

    fn endScroll(self: *Context, area: ScrollArea) void {
        const f = &self.frames[area.index];
        const used = if (f.count == 0) 0 else (f.cursor.y - f.content.y) - f.gap;
        const content_h = used + f.padding.top + f.padding.bottom;
        self.popFrame(area.index);
        self.popClip();

        const st = &self.scroll_states[area.slot];
        st.content_h = content_h;
        const max = @max(0, content_h - area.rect.h);
        st.offset = std.math.clamp(st.offset, 0, max);

        if (area.scrollbar and max > 0) {
            const t = self.theme;
            const track_rect = Rect{
                .x = area.rect.right() - 6,
                .y = area.rect.y + 4,
                .w = 4,
                .h = area.rect.h - 8,
            };
            self.roundedRect(track_rect, 2, t.surface_active, null);
            const thumb_h = @max(20, track_rect.h * (area.rect.h / content_h));
            const thumb_y = track_rect.y + (st.offset / max) * (track_rect.h - thumb_h);
            self.roundedRect(.{ .x = track_rect.x, .y = thumb_y, .w = track_rect.w, .h = thumb_h }, 2, t.accent, null);
        }
    }

    fn scrollSlot(self: *Context, id: u64) usize {
        var free: ?usize = null;
        for (&self.scroll_states, 0..) |*st, i| {
            if (st.id == id) return i;
            if (free == null and (st.id == 0 or st.last_frame + 8 < self.frame_index)) free = i;
        }
        const idx = free orelse 0;
        self.scroll_states[idx] = .{ .id = id };
        return idx;
    }

    fn pushFrameRect(
        self: *Context,
        rect: Rect,
        axis: Axis,
        opts: FrameOptions,
        id: u64,
        explicit_width: ?f32,
        explicit_height: ?f32,
        out_of_flow: bool,
    ) Frame {
        std.debug.assert(self.depth > 0);
        std.debug.assert(self.depth < max_layout_depth);

        var frame: LayoutFrame = .{
            .id = id,
            .axis = axis,
            .outer = rect,
            .content = undefined,
            .padding = opts.padding,
            .gap = opts.gap,
            .cross_align = opts.cross_align,
            .cursor = undefined,
            .explicit_width = explicit_width,
            .explicit_height = explicit_height,
            .out_of_flow = out_of_flow,
        };
        frame.recomputeContent();

        if (opts.background != null or opts.border != null) {
            frame.background_color = opts.background;
            frame.border = opts.border;
            frame.radius = opts.radius;
            frame.shadow = opts.shadow;
            frame.rim = opts.rim;
            const cmd: DrawCommand = if (opts.radius > 0 or opts.border != null or opts.shadow != null)
                .{ .rounded_rect_sdf = .{
                    .rect = frame.outer,
                    .radius = opts.radius,
                    .fill = opts.background orelse .transparent,
                    .border = opts.border,
                    .shadow = opts.shadow,
                    .rim = opts.rim,
                } }
            else
                .{ .rect = .{ .rect = frame.outer, .color = opts.background orelse .transparent } };
            frame.background_cmd = self.appendCommand(cmd);
        }

        self.frames[self.depth] = frame;
        self.depth += 1;
        return .{ .ctx = self, .index = self.depth - 1, .axis = axis };
    }

    fn popFrame(self: *Context, index: usize) void {
        std.debug.assert(index + 1 == self.depth);
        const f = &self.frames[index];

        // Shrink auto-sized scopes to the content they actually used.
        const used_main = if (f.count == 0)
            0
        else
            (if (f.axis == .column) f.cursor.y - f.content.y else f.cursor.x - f.content.x) - f.gap;

        // Cross-axis shrink is only safe when children are anchored at the
        // start; centered/end children were placed against the provisional
        // extent and cannot be moved after the fact.
        const can_shrink_cross = f.cross_align == .start or f.cross_align == .stretch;
        const cross_used = f.max_cross + (if (f.axis == .column) f.padding.horizontal() else f.padding.vertical());

        var final = f.outer;
        if (f.axis == .column) {
            final.h = f.explicit_height orelse (used_main + f.padding.top + f.padding.bottom);
            if (f.explicit_width == null and can_shrink_cross) final.w = cross_used;
        } else {
            final.w = f.explicit_width orelse (used_main + f.padding.left + f.padding.right);
            if (f.explicit_height == null and can_shrink_cross) final.h = cross_used;
        }

        if (f.background_cmd != null) {
            // Container backgrounds are damage-tracked like widgets: when an
            // auto-sized card grows, the padding strip at the bottom must be
            // repainted too, not just the new child's rectangle.
            self.track(f.id, final, containerSignature(f.background_color orelse .transparent, f.radius, f.border));
        }
        if (f.background_cmd) |idx| {
            if (f.radius > 0 or f.border != null) {
                self.patchCommand(idx, .{ .rounded_rect_sdf = .{
                    .rect = final,
                    .radius = f.radius,
                    .fill = f.background_color orelse .transparent,
                    .border = f.border,
                    .shadow = f.shadow,
                    .rim = f.rim,
                } });
            } else if (f.background_color) |color| {
                self.patchCommand(idx, .{ .rect = .{ .rect = final, .color = color } });
            }
        }

        self.depth -= 1;
        if (self.depth > 0 and !f.out_of_flow) {
            const parent = &self.frames[self.depth - 1];
            if (parent.axis == .column) {
                parent.cursor.y += final.h + parent.gap;
                parent.max_cross = @max(parent.max_cross, final.w);
            } else {
                parent.cursor.x += final.w + parent.gap;
                parent.max_cross = @max(parent.max_cross, final.h);
            }
            parent.count += 1;
        }
    }

    fn alignOffset(start: f32, extent: f32, child: f32, a: Align) f32 {
        return switch (a) {
            .start, .stretch => start,
            .center => start + (extent - child) / 2,
            .end => start + extent - child,
        };
    }

    /// Reserves space in the innermost scope and returns the placed rectangle.
    /// `null` dimensions stretch along the scope's axis.
    pub fn allocate(self: *Context, width: ?f32, height: ?f32) Rect {
        std.debug.assert(self.depth > 0);
        const f = &self.frames[self.depth - 1];
        var rect: Rect = undefined;

        if (f.axis == .column) {
            const w = width orelse f.content.w;
            const h = height orelse @max(0, f.content.bottom() - f.cursor.y);
            rect = .{
                .x = alignOffset(f.content.x, f.content.w, w, f.cross_align),
                .y = f.cursor.y,
                .w = w,
                .h = h,
            };
            f.cursor.y += h + f.gap;
            f.max_cross = @max(f.max_cross, w);
        } else {
            const w = width orelse @max(0, f.content.right() - f.cursor.x);
            const h = height orelse f.content.h;
            rect = .{
                .x = f.cursor.x,
                .y = alignOffset(f.content.y, f.content.h, h, f.cross_align),
                .w = w,
                .h = h,
            };
            f.cursor.x += w + f.gap;
            f.max_cross = @max(f.max_cross, h);
        }
        f.count += 1;
        return rect;
    }

    pub fn spacer(self: *Context, width: ?f32, height: ?f32) Rect {
        return self.allocate(width, height);
    }

    /// Space left in the innermost scope along its main axis.
    pub fn availableMain(self: *Context) f32 {
        const f = &self.frames[self.depth - 1];
        return switch (f.axis) {
            .row => @max(0, f.content.right() - f.cursor.x),
            .column => @max(0, f.content.bottom() - f.cursor.y),
        };
    }

    pub fn availableWidth(self: *Context) f32 {
        const f = &self.frames[self.depth - 1];
        return switch (f.axis) {
            .row => @max(0, f.content.right() - f.cursor.x),
            .column => f.content.w,
        };
    }

    pub fn availableHeight(self: *Context) f32 {
        const f = &self.frames[self.depth - 1];
        return switch (f.axis) {
            .row => f.content.h,
            .column => @max(0, f.content.bottom() - f.cursor.y),
        };
    }

    /// Consumes all main-axis space except `end_margin`, pushing the next
    /// widget toward the end of the scope (a poor man's "justify to end").
    pub fn spacerTo(self: *Context, end_margin: f32) Rect {
        const f = &self.frames[self.depth - 1];
        const extent = @max(0, self.availableMain() - end_margin);
        return self.allocate(
            if (f.axis == .row) extent else null,
            if (f.axis == .column) extent else null,
        );
    }

    // -- drawing -----------------------------------------------------------

    pub fn fill(self: *Context, rect: Rect, color: Color) void {
        _ = self.appendCommand(.{ .rect = .{ .rect = rect, .color = color } });
    }

    pub fn roundedRect(self: *Context, rect: Rect, radius: f32, fill_color: Color, border: ?Border) void {
        _ = self.appendCommand(.{ .rounded_rect_sdf = .{
            .rect = rect,
            .radius = radius,
            .fill = fill_color,
            .border = border,
        } });
    }

    pub fn linearGradient(self: *Context, rect: Rect, from: Color, to: Color) void {
        _ = self.appendCommand(.{ .linear_gradient = .{ .rect = rect, .from = from, .to = to } });
    }

    pub fn linearGradientAxis(self: *Context, rect: Rect, from: Color, to: Color, axis: GradientAxis) void {
        _ = self.appendCommand(.{ .linear_gradient = .{ .rect = rect, .from = from, .to = to, .axis = axis } });
    }

    pub fn radialGradient(self: *Context, rect: Rect, center: Vec2, radius: f32, inner: Color, outer: Color) void {
        _ = self.appendCommand(.{ .radial_gradient = .{
            .rect = rect,
            .center = center,
            .radius = radius,
            .inner = inner,
            .outer = outer,
        } });
    }

    /// Just a soft shadow behind a rounded shape (transparent fill).
    pub fn shadowRect(self: *Context, rect: Rect, radius: f32, shadow: Shadow) void {
        _ = self.appendCommand(.{ .rounded_rect_sdf = .{
            .rect = rect,
            .radius = radius,
            .fill = .transparent,
            .shadow = shadow,
        } });
    }

    /// Rounded rectangle filled with a vertical gradient.
    pub fn roundedGradient(self: *Context, rect: Rect, radius: f32, from: Color, to: Color, border: ?Border) void {
        _ = self.appendCommand(.{ .rounded_rect_sdf = .{
            .rect = rect,
            .radius = radius,
            .fill = from,
            .gradient = .{ .top = from, .bottom = to },
            .border = border,
        } });
    }

    pub fn pushClip(self: *Context, rect: Rect) void {
        _ = self.appendCommand(.{ .push_clip = rect });
    }

    pub fn popClip(self: *Context) void {
        _ = self.appendCommand(.{ .pop_clip = {} });
    }

    pub fn text(self: *Context, str: []const u8, opts: TextOptions) Rect {
        return self.textImpl(str, opts, opts.id orelse callsiteId());
    }

    pub fn textFmt(self: *Context, comptime fmt: []const u8, args: anytype, opts: TextOptions) Rect {
        const str = std.fmt.allocPrint(self.arena.allocator(), fmt, args) catch {
            self.err = error.OutOfMemory;
            return .{};
        };
        return self.textImpl(str, opts, opts.id orelse callsiteId());
    }

    /// Emits text at an absolute position without touching the layout cursor.
    /// Callers that need damage tracking should use `trackRect` themselves.
    pub fn textAt(self: *Context, pos: Vec2, str: []const u8, opts: TextOptions) void {
        const scale: u8 = @max(1, opts.scale);
        _ = self.appendCommand(.{ .text = .{
            .pos = pos,
            .text = str,
            .color = opts.color orelse self.theme.text,
            .scale = scale,
        } });
    }

    pub fn textCentered(self: *Context, rect: Rect, str: []const u8, opts: TextOptions) void {
        const scale: u8 = @max(1, opts.scale);
        const m = font.measure(str, scale);
        self.textAt(.{
            .x = rect.x + (rect.w - m.w) / 2,
            .y = rect.y + (rect.h - m.h) / 2,
        }, str, .{ .color = opts.color, .scale = scale });
    }

    pub fn measureText(_: *Context, str: []const u8, scale: u8) Vec2 {
        const m = font.measure(str, @max(1, scale));
        return .{ .x = m.w, .y = m.h };
    }

    /// Greedy word wrap: splits `text` into lines no wider than `max_width`
    /// at the given scale. Explicit newlines start a new line, words longer
    /// than a line are broken, and the line slices live in the frame arena.
    pub fn wrapText(self: *Context, str: []const u8, max_width: f32, scale: u8) []const []const u8 {
        const alloc = self.arena.allocator();
        const s: u8 = @max(1, scale);
        var lines: std.ArrayList([]const u8) = .empty;
        if (max_width <= 0) {
            lines.append(alloc, str) catch {};
            return lines.toOwnedSlice(alloc) catch &.{};
        }
        var start: usize = 0;
        var last_space: usize = 0;
        var i: usize = 0;
        while (i < str.len) {
            if (str[i] == '\n') {
                lines.append(alloc, str[start..i]) catch {};
                i += 1;
                start = i;
                last_space = i;
                continue;
            }
            if (i > start and font.measure(str[start .. i + 1], s).w > max_width) {
                const cut = if (last_space > start) last_space else i;
                lines.append(alloc, str[start..cut]) catch {};
                i = if (str[cut] == ' ') cut + 1 else cut;
                start = i;
                last_space = i;
                continue;
            }
            if (str[i] == ' ') last_space = i;
            i += 1;
        }
        if (start < str.len) lines.append(alloc, str[start..]) catch {};
        return lines.toOwnedSlice(alloc) catch &.{};
    }

    /// Draws `text` wrapped to `opts.max_width` (or the available width) as a
    /// single damage-tracked widget and returns its rectangle.
    pub fn textWrapped(self: *Context, str: []const u8, opts: WrappedTextOptions) Rect {
        const scale: u8 = @max(1, opts.scale);
        const max_w = opts.max_width orelse self.availableWidth();
        const line_h = @as(f32, @floatFromInt(font.line_height)) * @as(f32, @floatFromInt(scale)) + opts.line_gap;
        const lines = self.wrapText(str, max_w, scale);
        const rect = self.allocate(if (opts.max_width != null) max_w else null, line_h * @as(f32, @floatFromInt(lines.len)));
        const color = opts.color orelse self.theme.text;
        var y = rect.y;
        for (lines) |line| {
            self.textAt(.{ .x = rect.x, .y = y }, line, .{ .color = color, .scale = scale });
            y += line_h;
        }
        self.track(opts.id orelse callsiteId(), rect, textSignature(str, color, scale));
        return rect;
    }

    fn textImpl(self: *Context, str: []const u8, opts: TextOptions, id: u64) Rect {
        const scale: u8 = @max(1, opts.scale);
        const m = font.measure(str, scale);
        const rect = self.allocate(m.w, m.h);
        const color = opts.color orelse self.theme.text;
        self.track(id, rect, textSignature(str, color, scale));
        self.semantics.add(.{ .id = id, .role = .text, .label = str, .bounds = rect });
        _ = self.appendCommand(.{ .text = .{
            .pos = .{ .x = rect.x, .y = rect.y },
            .text = str,
            .color = color,
            .scale = scale,
        } });
        return rect;
    }

    pub fn button(self: *Context, label: []const u8, opts: ButtonOptions) ButtonResult {
        const m = font.measure(label, 1);
        const w = @max(opts.min_width, m.w + opts.padding.horizontal());
        const h = m.h + opts.padding.vertical();
        const rect = self.allocate(w, h);
        const hovered = rect.contains(self.input.mouse);
        const pressed = hovered and self.input.mouse_down;
        const clicked = hovered and self.input.pressed and self.input.mouse_button == .left;
        const id = opts.id orelse callsiteId();
        if (clicked) _ = self.claimClick();

        // Hover glides over ~140 ms; the dirty rect keeps the redraw local.
        const hover_t = self.animate(id ^ 0xa11ce, if (hovered) 1 else 0, 140);
        const rest_f, const rest_t, const rest_b = self.buttonColors(opts.variant, false, false);
        const hov_f, const hov_t, const hov_b = self.buttonColors(opts.variant, true, false);
        const down_f, const down_t, const down_b = self.buttonColors(opts.variant, true, true);
        var fill_color = Color.lerp(rest_f, hov_f, hover_t);
        var text_color = Color.lerp(rest_t, hov_t, hover_t);
        var border_color = Color.lerp(rest_b, hov_b, hover_t);
        if (pressed) {
            fill_color = down_f;
            text_color = down_t;
            border_color = down_b;
        }

        var sig = buttonSignature(label) *% 31;
        sig ^= @as(u64, fill_color.toU32()) *% 0x9e3779b97f4a7c15;
        sig ^= @as(u64, text_color.toU32()) << 17;
        sig ^= @as(u64, border_color.toU32()) << 33;
        sig ^= @as(u64, @intFromBool(hovered));
        sig ^= @as(u64, @intFromBool(pressed)) << 1;
        sig ^= @as(u64, @intFromFloat(hover_t * 255)) << 2;
        self.track(id, rect, sig);

        _ = self.appendCommand(.{ .rounded_rect_sdf = .{
            .rect = rect,
            .radius = 9,
            .fill = fill_color,
            .border = if (border_color.a == 0) null else .{ .width = 1, .color = border_color },
        } });

        const tx = rect.x + (rect.w - m.w) / 2;
        const ty = rect.y + (rect.h - m.h) / 2;
        _ = self.appendCommand(.{ .text = .{
            .pos = .{ .x = tx, .y = ty },
            .text = label,
            .color = text_color,
            .scale = 1,
        } });

        self.semantics.add(.{ .id = opts.id orelse id, .role = .button, .label = label, .bounds = rect });
        return .{ .rect = rect, .hovered = hovered, .pressed = pressed, .clicked = clicked };
    }

    fn buttonColors(self: *Context, variant: ButtonVariant, hovered: bool, pressed: bool) struct { Color, Color, Color } {
        const t = self.theme;
        return switch (variant) {
            .primary => .{
                if (pressed) t.accent_hover else if (hovered) t.accent_hover else t.accent,
                t.background,
                t.accent,
            },
            .secondary => .{
                if (pressed) t.surface_active else if (hovered) t.surface_hover else t.surface,
                if (hovered) t.text else t.text_muted,
                if (hovered) t.accent else t.border,
            },
            .ghost => .{
                if (pressed) t.surface_active else if (hovered) t.surface_hover else Color.transparent,
                if (hovered) t.text else t.text_muted,
                Color.transparent,
            },
            .danger => .{
                if (pressed) t.danger.withAlpha(70) else if (hovered) t.danger.withAlpha(45) else t.surface,
                t.danger,
                t.danger,
            },
        };
    }

    fn cursorSlot(self: *Context, id: u64) *TextCursor {
        var free: ?*TextCursor = null;
        for (&self.text_cursors) |*slot| {
            if (slot.id == id) return slot;
            if (free == null and slot.id == 0) free = slot;
        }
        const slot = free orelse &self.text_cursors[0];
        slot.* = .{ .id = id, .cursor = 0 };
        return slot;
    }

    /// Single-line text field. Click to focus, type to edit, Enter to submit,
    /// click elsewhere to blur. Editing happens in place in `opts.buffer`.
    pub fn textInput(self: *Context, opts: TextInputOptions) TextInputResult {
        const t = self.theme;
        const id = opts.id orelse callsiteId();
        const height: f32 = opts.height orelse (@as(f32, @floatFromInt(font.line_height)) + 16);
        const rect = self.allocate(opts.width, height);
        const hovered = rect.contains(self.input.mouse);
        const was_focused = self.focused_id != null and self.focused_id.? == id;

        var len = @min(opts.length.*, opts.buffer.len);
        opts.length.* = len;
        const slot = self.cursorSlot(id);
        slot.cursor = @min(slot.cursor, len);
        if (slot.anchor) |a| {
            if (a > len) slot.anchor = len;
        }

        const text_y = rect.y + (rect.h - @as(f32, @floatFromInt(font.line_height))) / 2;
        const inner = Rect{
            .x = rect.x + opts.left_pad,
            .y = text_y,
            .w = @max(0, rect.w - opts.left_pad - opts.right_pad),
            .h = @floatFromInt(font.line_height),
        };

        if (self.input.pressed and !self.input_locked) {
            if (hovered) {
                if (self.claimClick()) {
                    self.focused_id = id;
                    const caret = indexForX(opts.buffer[0..len], self.input.mouse.x - inner.x);
                    slot.cursor = caret;
                    slot.anchor = caret;
                }
            } else if (was_focused) {
                self.focused_id = null;
            }
        }
        const focused = self.focused_id != null and self.focused_id.? == id;
        // Drag-select: while the button is held inside the field, the anchor
        // stays put and the caret follows the pointer.
        if (self.input.mouse_down and hovered and focused and !self.input_locked) {
            slot.cursor = indexForX(opts.buffer[0..len], self.input.mouse.x - inner.x);
        }

        var changed = false;
        var submitted = false;

        if (focused and !self.input_locked) {
            for (self.input.keys()) |kev| {
                const mods = kev.mods;
                switch (kev.key) {
                    .char => |c| {
                        if (mods.ctrl) {
                            switch (std.ascii.toLower(c)) {
                                'a' => {
                                    slot.anchor = 0;
                                    slot.cursor = len;
                                },
                                'c' => if (slot.selection(len)) |sel| self.clipboardWrite(opts.buffer[sel.start..sel.end]),
                                'x' => if (slot.selection(len)) |sel| {
                                    self.clipboardWrite(opts.buffer[sel.start..sel.end]);
                                    len = deleteRange(opts.buffer, len, sel.start, sel.end);
                                    slot.cursor = sel.start;
                                    slot.anchor = null;
                                    changed = true;
                                },
                                'v' => {
                                    var paste_buf: [1024]u8 = undefined;
                                    const raw = self.clipboardRead(&paste_buf);
                                    const pasted = sanitizePaste(&paste_buf, raw);
                                    if (pasted.len > 0) {
                                        len = replaceSelection(opts.buffer, len, slot, pasted);
                                        changed = true;
                                    }
                                },
                                else => {},
                            }
                        } else if (len < opts.buffer.len or slot.selection(len) != null) {
                            len = replaceSelection(opts.buffer, len, slot, &.{c});
                            changed = true;
                        }
                        opts.length.* = len;
                    },
                    .space => {
                        if (len < opts.buffer.len or slot.selection(len) != null) {
                            len = replaceSelection(opts.buffer, len, slot, " ");
                            changed = true;
                        }
                        opts.length.* = len;
                    },
                    .backspace => {
                        if (slot.selection(len)) |sel| {
                            len = deleteRange(opts.buffer, len, sel.start, sel.end);
                            slot.cursor = sel.start;
                            slot.anchor = null;
                            changed = true;
                        } else if (slot.cursor > 0) {
                            len = deleteRange(opts.buffer, len, slot.cursor - 1, slot.cursor);
                            slot.cursor -= 1;
                            changed = true;
                        }
                        opts.length.* = len;
                    },
                    .left => {
                        if (mods.shift) {
                            if (slot.anchor == null) slot.anchor = slot.cursor;
                            slot.cursor -|= 1;
                        } else if (slot.selection(len)) |sel| {
                            slot.cursor = sel.start;
                            slot.anchor = null;
                        } else {
                            slot.cursor -|= 1;
                        }
                    },
                    .right => {
                        if (mods.shift) {
                            if (slot.anchor == null) slot.anchor = slot.cursor;
                            slot.cursor = @min(slot.cursor + 1, len);
                        } else if (slot.selection(len)) |sel| {
                            slot.cursor = sel.end;
                            slot.anchor = null;
                        } else {
                            slot.cursor = @min(slot.cursor + 1, len);
                        }
                    },
                    .enter => {
                        submitted = true;
                        self.focused_id = null;
                    },
                    else => {},
                }
            }
            opts.length.* = len;
        }

        const content = opts.buffer[0..len];
        const preedit = if (focused) self.input.preedit.slice() else "";
        const preedit_cursor = if (focused) @min(self.input.preedit.cursor, preedit.len) else 0;
        const caret_x = font.measure(content[0..slot.cursor], 1).w +
            font.measure(preedit[0..preedit_cursor], 1).w;
        const scroll: f32 = if (focused) @max(0, caret_x - (inner.w - 2)) else 0;

        var sig = std.hash.Wyhash.init(0x7e47);
        sig.update(content);
        sig.update(preedit);
        sig.update(std.mem.asBytes(&focused));
        sig.update(std.mem.asBytes(&hovered));
        sig.update(std.mem.asBytes(&slot.cursor));
        sig.update(std.mem.asBytes(&slot.anchor));
        sig.update(opts.placeholder);
        self.track(id, rect, sig.final());

        const border_color = if (focused) t.accent else if (hovered) t.text_muted else t.border;
        self.roundedRect(rect, 9, t.surface_high, .{ .width = 1, .color = border_color });
        self.pushClip(inner);
        if (focused) {
            if (slot.selection(len)) |sel| {
                const x0 = font.measure(content[0..sel.start], 1).w;
                const x1 = font.measure(content[0..sel.end], 1).w;
                self.fill(.{
                    .x = inner.x + x0 - scroll,
                    .y = text_y,
                    .w = x1 - x0,
                    .h = @floatFromInt(font.line_height),
                }, t.accent.withAlpha(60));
            }
        }
        if (len == 0) {
            self.textAt(.{ .x = inner.x - scroll, .y = text_y }, opts.placeholder, .{ .color = t.text_muted });
        } else {
            self.textAt(.{ .x = inner.x - scroll, .y = text_y }, content, .{ .color = t.text });
        }
        if (preedit.len > 0) {
            const px = inner.x + font.measure(content[0..slot.cursor], 1).w - scroll;
            self.textAt(.{ .x = px, .y = text_y }, preedit, .{ .color = t.accent });
            self.fill(.{
                .x = px,
                .y = text_y + @as(f32, @floatFromInt(font.line_height)) - 2,
                .w = font.measure(preedit, 1).w,
                .h = 1,
            }, t.accent);
        }
        if (focused) {
            self.fill(.{
                .x = inner.x + caret_x - scroll,
                .y = text_y,
                .w = 1,
                .h = @floatFromInt(font.line_height),
            }, t.accent);
        }
        self.popClip();

        self.semantics.add(.{
            .id = id,
            .role = .text_field,
            .label = opts.placeholder,
            .value = content,
            .bounds = rect,
        });
        return .{ .rect = rect, .focused = focused, .changed = changed, .submitted = submitted };
    }

    /// Publishes `value` to the platform clipboard, when one is attached.
    pub fn clipboardWrite(self: *Context, value: []const u8) void {
        if (self.clipboard) |cb| cb.write(value);
    }

    /// Copies the platform clipboard into `buf`, returning the used slice.
    pub fn clipboardRead(self: *Context, buf: []u8) []const u8 {
        const cb = self.clipboard orelse return "";
        return cb.read(buf);
    }

    /// Formats into the per-frame arena. The result stays valid until
    /// `finishFrame`, so it can be passed straight to `textAt` or `roundedRect`.
    pub fn format(self: *Context, comptime format_str: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), format_str, args) catch "";
    }

    /// Small pill label. Allocates layout space like any other widget.
    pub fn badge(self: *Context, label: []const u8, opts: BadgeOptions) Rect {
        const m = font.measure(label, 1);
        const rect = self.allocate(m.w + 14, m.h + 4);
        const bg = opts.fill orelse self.theme.accent.withAlpha(30);
        const fg = opts.text_color orelse self.theme.accent;
        const id = opts.id orelse callsiteId();
        var h = std.hash.Wyhash.init(0xbad6e);
        h.update(label);
        h.update(std.mem.asBytes(&bg));
        h.update(std.mem.asBytes(&fg));
        self.track(id, rect, h.final());
        _ = self.appendCommand(.{ .rounded_rect_sdf = .{
            .rect = rect,
            .radius = rect.h / 2,
            .fill = bg,
            .border = opts.border,
        } });
        self.textCentered(rect, label, .{ .color = fg });
        self.semantics.add(.{ .id = id, .role = .badge, .label = label, .bounds = rect });
        return rect;
    }

    pub fn separator(self: *Context) Rect {
        const rect = self.allocate(null, 1);
        _ = self.appendCommand(.{ .rect = .{ .rect = rect, .color = self.theme.border } });
        return rect;
    }

    /// Styled container: a column with a rounded background and border.
    pub fn card(self: *Context, opts: FrameOptions) Frame {
        var o = opts;
        o.background = o.background orelse self.theme.surface;
        if (o.radius == 0) o.radius = 16;
        if (o.border == null) o.border = .{ .width = 1, .color = self.theme.border.withAlpha(110) };
        if (o.padding.horizontal() == 0 and o.padding.vertical() == 0) o.padding = .all(24);
        if (o.shadow == null) o.shadow = .{
            .offset = .{ .x = 0, .y = 10 },
            .blur = 26,
            .color = self.theme.shadow,
        };
        if (o.rim == null) o.rim = Color.rgba(255, 255, 255, 22);
        return self.pushFrame(.column, o, callsiteId());
    }

    // -- damage tracking ---------------------------------------------------

    fn callsiteId() u64 {
        return @as(u64, @returnAddress());
    }

    fn textSignature(str: []const u8, color: Color, scale: u8) u64 {
        const h = std.hash.Wyhash.hash(0x7a17, str);
        return h ^ (@as(u64, color.toU32()) *% 0x9e3779b97f4a7c15) ^ (@as(u64, scale) << 59);
    }

    fn buttonSignature(label: []const u8) u64 {
        return std.hash.Wyhash.hash(0xb077, label);
    }

    fn containerSignature(color: Color, radius: f32, border: ?Border) u64 {
        var h = std.hash.Wyhash.init(0xc017);
        h.update(std.mem.asBytes(&color));
        h.update(std.mem.asBytes(&radius));
        if (border) |b| h.update(std.mem.asBytes(&b));
        return h.final();
    }

    /// Convenience for custom widgets: returns whether the pointer is inside
    /// `rect` and damages it when that state flips.
    pub fn hover(self: *Context, id: u64, rect: Rect) bool {
        const hovered = !self.input_locked and rect.contains(self.input.mouse);
        self.track(id, rect, @intFromBool(hovered));
        return hovered;
    }

    /// Public escape hatch for custom widgets that manage their own visuals.
    pub fn trackRect(self: *Context, id: u64, rect: Rect, signature: u64) void {
        self.track(id, rect, signature);
    }

    /// Registers an accessibility node. Built-in widgets do this themselves;
    /// custom widgets (dialogs, lists) call it directly.
    pub fn semantic(self: *Context, node: semantics_mod.Node) void {
        self.semantics.add(node);
    }

    /// Nodes collected during this frame, valid until `finishFrame`.
    pub fn semanticNodes(self: *const Context) []const semantics_mod.Node {
        return self.semantics.items();
    }

    /// Compares a widget's visual state with the previous frame and damages
    /// the union of old and new rectangles when anything moved or changed.
    fn track(self: *Context, id: u64, rect: Rect, signature: u64) void {
        const pixel = PixelRect.fromRect(rect).intersect(PixelRect.fromRect(self.viewport_rect));
        var slot: ?*WidgetState = null;
        var free: ?*WidgetState = null;
        for (&self.states) |*st| {
            if (st.id == id) {
                slot = st;
                break;
            }
            if (free == null and (st.id == 0 or st.last_frame + 8 < self.frame_index)) free = st;
        }

        if (slot) |st| {
            if (!st.rect.eql(pixel)) {
                self.dirty.mark(st.rect);
                self.dirty.mark(pixel);
            } else if (st.signature != signature) {
                self.dirty.mark(pixel);
            }
            st.rect = pixel;
            st.signature = signature;
            st.last_frame = self.frame_index;
        } else if (free) |st| {
            if (st.id != 0) self.dirty.mark(st.rect);
            self.dirty.mark(pixel);
            st.* = .{ .id = id, .rect = pixel, .signature = signature, .last_frame = self.frame_index };
        } else {
            // State table exhausted: correctness over cleverness.
            self.dirty.mark(pixel);
        }
    }

    fn retireMissingWidgets(self: *Context) void {
        for (&self.states) |*st| {
            if (st.id != 0 and st.last_frame < self.frame_index) {
                self.dirty.mark(st.rect);
                st.* = .{};
            }
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn testContext(size: Size) !Context {
    return Context.init(std.testing.allocator, size, Theme.dark);
}

test "layout places column children with padding and gap" {
    var ctx = try testContext(.{ .width = 100, .height = 100 });
    defer ctx.deinit();
    ctx.beginFrame();
    const col = ctx.column(.{ .padding = .all(10), .gap = 5 });
    const a = ctx.allocate(20, 10);
    const b = ctx.allocate(20, 10);
    col.end();
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expectEqual(Rect.init(10, 10, 20, 10), a);
    try std.testing.expectEqual(Rect.init(10, 25, 20, 10), b);
}

test "row layout and cross alignment" {
    var ctx = try testContext(.{ .width = 200, .height = 50 });
    defer ctx.deinit();
    ctx.beginFrame();
    const r = ctx.row(.{ .padding = .all(5), .gap = 4, .cross_align = .center });
    const a = ctx.allocate(10, 10);
    const b = ctx.allocate(10, 20);
    r.end();
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expectEqual(Rect.init(5, 20, 10, 10), a);
    try std.testing.expectEqual(Rect.init(19, 15, 10, 20), b);
}

test "card auto-sizes its height to content and patches its background" {
    var ctx = try testContext(.{ .width = 200, .height = 200 });
    defer ctx.deinit();
    ctx.beginFrame();
    const card = ctx.card(.{ .width = 100, .padding = .all(10), .gap = 5 });
    _ = ctx.text("hi", .{});
    _ = ctx.text("hi", .{});
    card.end();
    const cmds = try ctx.endFrame();
    // Last command is the second text; the card background is first and must
    // have grown to padding + two lines + the gap between them.
    const bg = cmds[0].rounded_rect_sdf.rect;
    const expected_h: f32 = @floatFromInt(10 + font.line_height + 5 + font.line_height + 10);
    try std.testing.expectEqual(@as(f32, 100), bg.w);
    try std.testing.expectEqual(expected_h, bg.h);
    ctx.finishFrame();
}

test "hover changes damage exactly the button rect" {
    var ctx = try testContext(.{ .width = 200, .height = 100 });
    defer ctx.deinit();
    ctx.beginFrame();
    _ = ctx.button("ok", .{ .id = 42 });
    _ = try ctx.endFrame();
    ctx.finishFrame();

    // Move the pointer over the button (default layout: top-left at 0,0).
    ctx.input.mouse = .{ .x = 5, .y = 5 };
    ctx.beginFrame();
    _ = ctx.button("ok", .{ .id = 42 });
    _ = try ctx.endFrame();
    try std.testing.expectEqual(@as(usize, 1), ctx.dirty.items().len);
    const r = ctx.dirty.items()[0];
    try std.testing.expect(r.w > 0 and r.h > 0);
    // A hover must repaint the button, not the world.
    try std.testing.expect(ctx.dirty.coveredArea() < (200 * 100) / 4);
    ctx.finishFrame();
}

test "disappearing widget damages its old rect" {
    var ctx = try testContext(.{ .width = 100, .height = 100 });
    defer ctx.deinit();
    ctx.beginFrame();
    _ = ctx.text("hello", .{ .id = 7 });
    _ = try ctx.endFrame();
    ctx.finishFrame();

    ctx.beginFrame();
    _ = try ctx.endFrame();
    try std.testing.expect(!ctx.dirty.isEmpty());
    ctx.finishFrame();
}

fn buildStaticUi(ctx: *Context) void {
    const card = ctx.card(.{ .width = 200 });
    defer card.end();
    _ = ctx.text("hello", .{ .id = 1 });
    _ = ctx.button("ok", .{ .id = 2 });
}

test "a repeated identical frame produces no damage" {
    var ctx = try testContext(.{ .width = 300, .height = 200 });
    defer ctx.deinit();

    ctx.beginFrame();
    buildStaticUi(&ctx);
    _ = try ctx.endFrame();
    ctx.finishFrame();

    ctx.beginFrame();
    buildStaticUi(&ctx);
    _ = try ctx.endFrame();
    // Nothing moved, nothing changed: the app will skip rasterizing entirely.
    try std.testing.expect(ctx.dirty.isEmpty());
    ctx.finishFrame();
}

test "button reports a click only when pressed inside" {
    var ctx = try testContext(.{ .width = 120, .height = 60 });
    defer ctx.deinit();

    ctx.beginFrame();
    const r = ctx.button("go", .{ .id = 11 });
    _ = try ctx.endFrame();
    ctx.finishFrame();

    ctx.input.mouse = .{ .x = r.rect.x + 2, .y = r.rect.y + 2 };
    ctx.input.apply(.{ .mouse_down = .{ .pos = ctx.input.mouse, .button = .left } });
    ctx.beginFrame();
    const clicked = ctx.button("go", .{ .id = 11 });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expect(clicked.clicked);

    ctx.input.apply(.{ .mouse_up = .{ .pos = ctx.input.mouse, .button = .left } });
    ctx.input.mouse = .{ .x = 500, .y = 500 };
    ctx.beginFrame();
    const not_clicked = ctx.button("go", .{ .id = 11 });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expect(!not_clicked.clicked);
}

test "text input focuses, edits and submits" {
    var ctx = try testContext(.{ .width = 220, .height = 100 });
    defer ctx.deinit();
    var buf: [16]u8 = undefined;
    @memcpy(buf[0..4], "hell");
    var len: usize = 4;

    // Click into the field, near the end of the text.
    ctx.input.apply(.{ .mouse_down = .{ .pos = .{ .x = 60, .y = 5 }, .button = .left } });
    ctx.beginFrame();
    const r1 = ctx.textInput(.{ .id = 500, .buffer = &buf, .length = &len, .placeholder = "name" });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expect(r1.focused);

    // Type "o", then backspace, then submit.
    ctx.input.apply(.{ .key_down = .{ .key = .{ .char = 'o' } } });
    ctx.beginFrame();
    const r2 = ctx.textInput(.{ .id = 500, .buffer = &buf, .length = &len, .placeholder = "name" });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expect(r2.changed);
    try std.testing.expectEqualStrings("hello", buf[0..len]);

    ctx.input.apply(.{ .key_down = .{ .key = .backspace } });
    ctx.beginFrame();
    _ = ctx.textInput(.{ .id = 500, .buffer = &buf, .length = &len, .placeholder = "name" });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expectEqualStrings("hell", buf[0..len]);

    ctx.input.apply(.{ .key_down = .{ .key = .enter } });
    ctx.beginFrame();
    const r3 = ctx.textInput(.{ .id = 500, .buffer = &buf, .length = &len, .placeholder = "name" });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expect(r3.submitted);
}

test "frameAt places widgets at an absolute rect without moving the parent cursor" {
    var ctx = try testContext(.{ .width = 300, .height = 200 });
    defer ctx.deinit();
    ctx.beginFrame();
    const reserved = ctx.allocate(10, 10);
    const overlay = Rect{ .x = 120, .y = 60, .w = 100, .h = 40 };
    {
        const f = ctx.frameAt(overlay, .row, .{ .padding = .all(4), .gap = 4 });
        defer f.end();
        const b = ctx.button("ok", .{ .id = 7, .min_width = 40 });
        try std.testing.expectEqual(overlay.x + 4, b.rect.x);
        try std.testing.expectEqual(overlay.y + 4, b.rect.y);
    }
    // The flow cursor is untouched by the overlay scope.
    try std.testing.expectEqual(reserved.y + 10 + ctx.frames[0].gap, ctx.frames[0].cursor.y);
    _ = try ctx.endFrame();
    ctx.finishFrame();
}

test "wrapText breaks on words and respects the width" {
    var ctx = try testContext(.{ .width = 200, .height = 100 });
    defer ctx.deinit();
    ctx.beginFrame();

    const lines = ctx.wrapText("the quick brown fox jumps over the lazy dog", 80, 1);
    try std.testing.expect(lines.len > 1);
    for (lines) |line| {
        try std.testing.expect(ctx.measureText(line, 1).x <= 80);
    }

    // Explicit newlines always start a new line.
    const two = ctx.wrapText("alpha\nbeta", 500, 1);
    try std.testing.expectEqual(@as(usize, 2), two.len);
    try std.testing.expectEqualStrings("alpha", two[0]);
    try std.testing.expectEqualStrings("beta", two[1]);

    // A single word wider than the line is broken instead of overflowing.
    const long = ctx.wrapText("supercalifragilisticexpialidocious", 40, 1);
    try std.testing.expect(long.len > 1);
    for (long) |line| {
        try std.testing.expect(ctx.measureText(line, 1).x <= 40);
    }

    _ = try ctx.endFrame();
    ctx.finishFrame();
}

test "scroll area offsets, clamps and remembers its position" {
    var ctx = try testContext(.{ .width = 200, .height = 120 });
    defer ctx.deinit();

    ctx.input.mouse = .{ .x = 10, .y = 10 };
    ctx.input.apply(.{ .scroll = .{ .y = 3 } });

    var frame: usize = 0;
    while (frame < 2) : (frame += 1) {
        ctx.beginFrame();
        {
            const area = ctx.beginScroll(.{ .id = 77, .height = 100 });
            defer area.end();
            var i: usize = 0;
            while (i < 20) : (i += 1) _ = ctx.text("row", .{ .id = 100 + i });
        }
        _ = try ctx.endFrame();
        ctx.finishFrame();
    }
    const st = ctx.scroll_states[0];
    try std.testing.expect(st.offset > 0);
    try std.testing.expect(st.content_h > 100);
    try std.testing.expect(st.offset <= st.content_h - 100);

    // A huge wheel burst clamps to the bottom.
    ctx.input.apply(.{ .scroll = .{ .y = 1000 } });
    ctx.beginFrame();
    {
        const area = ctx.beginScroll(.{ .id = 77, .height = 100 });
        defer area.end();
        var i: usize = 0;
        while (i < 20) : (i += 1) _ = ctx.text("row", .{ .id = 100 + i });
    }
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expectEqual(ctx.scroll_states[0].content_h - 100, ctx.scroll_states[0].offset);
}

test "semantic nodes describe text, buttons and text fields" {
    var ctx = try testContext(.{ .width = 200, .height = 100 });
    defer ctx.deinit();
    var buf: [16]u8 = undefined;
    @memcpy(buf[0..2], "hi");
    var len: usize = 2;

    ctx.beginFrame();
    _ = ctx.text("hello", .{ .id = 1 });
    _ = ctx.button("go", .{ .id = 2 });
    _ = ctx.textInput(.{ .id = 3, .buffer = &buf, .length = &len });
    const nodes = ctx.semanticNodes();
    try std.testing.expectEqual(@as(usize, 3), nodes.len);
    try std.testing.expect(nodes[0].role == .text);
    try std.testing.expectEqualStrings("hello", nodes[0].label);
    try std.testing.expect(nodes[1].role == .button);
    try std.testing.expectEqualStrings("go", nodes[1].label);
    try std.testing.expect(nodes[2].role == .text_field);
    try std.testing.expectEqualStrings("hi", nodes[2].value);
    _ = try ctx.endFrame();
    ctx.finishFrame();

    // The tree is per-frame: it does not retain last frame's widgets.
    ctx.beginFrame();
    _ = ctx.text("next", .{ .id = 4 });
    try std.testing.expectEqual(@as(usize, 1), ctx.semanticNodes().len);
    _ = try ctx.endFrame();
    ctx.finishFrame();
}

test "IME pre-edit is drawn but never committed to the buffer" {
    var ctx = try testContext(.{ .width = 220, .height = 100 });
    defer ctx.deinit();
    var buf: [16]u8 = undefined;
    @memcpy(buf[0..2], "hi");
    var len: usize = 2;

    // Focus the field.
    ctx.input.apply(.{ .mouse_down = .{ .pos = .{ .x = 5, .y = 5 }, .button = .left } });
    ctx.beginFrame();
    _ = ctx.textInput(.{ .id = 700, .buffer = &buf, .length = &len });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    ctx.input.apply(.{ .mouse_up = .{ .pos = .{ .x = 5, .y = 5 }, .button = .left } });

    ctx.input.apply(.{ .preedit = input_mod.Preedit.init("nih", 2) });
    ctx.beginFrame();
    _ = ctx.textInput(.{ .id = 700, .buffer = &buf, .length = &len });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expectEqualStrings("hi", buf[0..len]);
    try std.testing.expectEqualStrings("nih", ctx.input.preedit.slice());

    // An empty pre-edit clears the composition.
    ctx.input.apply(.{ .preedit = .{} });
    ctx.beginFrame();
    _ = ctx.textInput(.{ .id = 700, .buffer = &buf, .length = &len });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expectEqual(@as(usize, 0), ctx.input.preedit.len);
}

const MockClipboard = struct {
    data: [64]u8 = undefined,
    len: usize = 0,

    const vtable = Clipboard.VTable{ .read = read, .write = write };

    fn interface(self: *MockClipboard) Clipboard {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn read(ptr: *anyopaque, buf: []u8) []const u8 {
        const self: *MockClipboard = @ptrCast(@alignCast(ptr));
        const n = @min(self.len, buf.len);
        @memcpy(buf[0..n], self.data[0..n]);
        return buf[0..n];
    }

    fn write(ptr: *anyopaque, text: []const u8) void {
        const self: *MockClipboard = @ptrCast(@alignCast(ptr));
        const n = @min(text.len, self.data.len);
        @memcpy(self.data[0..n], text[0..n]);
        self.len = n;
    }
};

test "text input selects, copies, cuts and pastes" {
    var ctx = try testContext(.{ .width = 220, .height = 100 });
    defer ctx.deinit();
    var clip = MockClipboard{};
    ctx.clipboard = clip.interface();

    var buf: [16]u8 = undefined;
    @memcpy(buf[0..5], "hello");
    var len: usize = 5;

    // Focus with a click at the end of the text.
    ctx.input.apply(.{ .mouse_down = .{ .pos = .{ .x = 100, .y = 5 }, .button = .left } });
    ctx.beginFrame();
    _ = ctx.textInput(.{ .id = 600, .buffer = &buf, .length = &len });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    ctx.input.apply(.{ .mouse_up = .{ .pos = .{ .x = 100, .y = 5 }, .button = .left } });

    // Shift+left twice selects "lo"; Ctrl+C puts it on the clipboard.
    ctx.input.apply(.{ .key_down = .{ .key = .left, .mods = .{ .shift = true } } });
    ctx.input.apply(.{ .key_down = .{ .key = .left, .mods = .{ .shift = true } } });
    ctx.input.apply(.{ .key_down = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } } });
    ctx.beginFrame();
    _ = ctx.textInput(.{ .id = 600, .buffer = &buf, .length = &len });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expectEqualStrings("lo", clip.data[0..clip.len]);

    // Backspace deletes the selection.
    ctx.input.apply(.{ .key_down = .{ .key = .backspace } });
    ctx.beginFrame();
    _ = ctx.textInput(.{ .id = 600, .buffer = &buf, .length = &len });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expectEqualStrings("hel", buf[0..len]);

    // Ctrl+V pastes it back at the caret.
    ctx.input.apply(.{ .key_down = .{ .key = .{ .char = 'v' }, .mods = .{ .ctrl = true } } });
    ctx.beginFrame();
    const pasted = ctx.textInput(.{ .id = 600, .buffer = &buf, .length = &len });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expect(pasted.changed);
    try std.testing.expectEqualStrings("hello", buf[0..len]);

    // Ctrl+A + Ctrl+X empties the field and fills the clipboard.
    ctx.input.apply(.{ .key_down = .{ .key = .{ .char = 'a' }, .mods = .{ .ctrl = true } } });
    ctx.input.apply(.{ .key_down = .{ .key = .{ .char = 'x' }, .mods = .{ .ctrl = true } } });
    ctx.beginFrame();
    _ = ctx.textInput(.{ .id = 600, .buffer = &buf, .length = &len });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expectEqual(@as(usize, 0), len);
    try std.testing.expectEqualStrings("hello", clip.data[0..clip.len]);
}

test "easing curves hit their endpoints and keep their shape" {
    for ([_]Context.Easing{ .linear, .out_cubic, .in_out_cubic, .out_back }) |easing| {
        try std.testing.expectEqual(@as(f32, 0), Context.ease(easing, 0));
        try std.testing.expectEqual(@as(f32, 1), Context.ease(easing, 1));
        try std.testing.expectEqual(@as(f32, 0), Context.ease(easing, -1));
        try std.testing.expectEqual(@as(f32, 1), Context.ease(easing, 2));
    }
    try std.testing.expectEqual(@as(f32, 0.25), Context.ease(.linear, 0.25));
    try std.testing.expect(Context.ease(.out_cubic, 0.5) > 0.5);
    // out_back overshoots before settling.
    var peak: f32 = 0;
    var i: usize = 0;
    while (i <= 100) : (i += 1) peak = @max(peak, Context.ease(.out_back, @as(f32, @floatFromInt(i)) / 100));
    try std.testing.expect(peak > 1.0);
}

test "animateWith interpolates to the target and settles" {
    var ctx = try testContext(.{ .width = 100, .height = 100 });
    defer ctx.deinit();
    ctx.frame_time_ms = 0;
    // A new id starts at its target (no animate-in on first appearance).
    try std.testing.expectEqual(@as(f32, 0), ctx.animateWith(9, 0, 100, .linear));
    try std.testing.expectEqual(@as(f32, 0), ctx.animateWith(9, 1, 100, .linear));
    try std.testing.expect(ctx.animationsActive());
    ctx.frame_time_ms = 50;
    try std.testing.expectEqual(@as(f32, 0.5), ctx.animateWith(9, 1, 100, .linear));
    ctx.frame_time_ms = 150;
    try std.testing.expectEqual(@as(f32, 1), ctx.animateWith(9, 1, 100, .linear));
    try std.testing.expect(!ctx.animationsActive());
    // Retargeting restarts from the current value.
    ctx.frame_time_ms = 200;
    try std.testing.expectEqual(@as(f32, 1), ctx.animateWith(9, 0, 100, .linear));
    try std.testing.expect(ctx.animationsActive());
}

test "space inserts into a focused text field" {
    var ctx = try testContext(.{ .width = 220, .height = 100 });
    defer ctx.deinit();
    var buf: [8]u8 = undefined;
    @memcpy(buf[0..2], "hi");
    var len: usize = 2;

    ctx.input.apply(.{ .mouse_down = .{ .pos = .{ .x = 60, .y = 5 }, .button = .left } });
    ctx.beginFrame();
    _ = ctx.textInput(.{ .id = 800, .buffer = &buf, .length = &len });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    ctx.input.apply(.{ .mouse_up = .{ .pos = .{ .x = 60, .y = 5 }, .button = .left } });
    ctx.input.mouse = .{ .x = 500, .y = 500 };
    try std.testing.expectEqual(@as(?u64, 800), ctx.focused_id);

    ctx.input.apply(.{ .key_down = .{ .key = .space } });
    ctx.beginFrame();
    const res = ctx.textInput(.{ .id = 800, .buffer = &buf, .length = &len });
    try std.testing.expect(res.changed);
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expectEqualStrings("hi ", buf[0..len]);
}

test "text input blurs on an outside click" {
    var ctx = try testContext(.{ .width = 220, .height = 100 });
    defer ctx.deinit();
    var buf: [8]u8 = undefined;
    @memcpy(buf[0..2], "hi");
    var len: usize = 2;

    ctx.input.apply(.{ .mouse_down = .{ .pos = .{ .x = 5, .y = 5 }, .button = .left } });
    ctx.beginFrame();
    _ = ctx.textInput(.{ .id = 501, .buffer = &buf, .length = &len });
    _ = try ctx.endFrame();
    ctx.finishFrame();

    ctx.input.apply(.{ .mouse_down = .{ .pos = .{ .x = 180, .y = 90 }, .button = .left } });
    ctx.beginFrame();
    const r = ctx.textInput(.{ .id = 501, .buffer = &buf, .length = &len });
    _ = try ctx.endFrame();
    ctx.finishFrame();
    try std.testing.expect(!r.focused);
}
