//! A small calculator built with ziPUI: keyboard + on-screen keypad, a live
//! result preview, and a tiny recursive-descent expression evaluator.
//!
//! `zig build run-calc`
//! `ZIPUI_HEADLESS=1 ZIPUI_DUMP=/tmp/calc.ppm zig build run-calc`

const std = @import("std");
const zipui = @import("zipui");

const Calc = struct {
    buf: [128]u8 = undefined,
    len: usize = 0,
    error_state: bool = false,
    evaluated: bool = false,

    fn text(self: *const Calc) []const u8 {
        return self.buf[0..self.len];
    }

    fn clear(self: *Calc) void {
        self.len = 0;
        self.error_state = false;
        self.evaluated = false;
    }

    fn backspace(self: *Calc) void {
        if (self.len > 0) self.len -= 1;
        self.error_state = false;
        self.evaluated = false;
    }

    fn pushToken(self: *Calc, token: []const u8) void {
        // After "=", a digit starts a new number; an operator continues from
        // the result (classic calculator behavior).
        if (self.evaluated and token.len == 1 and (std.ascii.isDigit(token[0]) or token[0] == '.')) {
            self.len = 0;
        }
        self.error_state = false;
        self.evaluated = false;
        if (self.len + token.len > self.buf.len) return;
        @memcpy(self.buf[self.len..][0..token.len], token);
        self.len += token.len;
    }

    fn equals(self: *Calc) void {
        if (self.len == 0) return;
        const value = evaluate(self.text()) catch {
            self.error_state = true;
            return;
        };
        var tmp: [64]u8 = undefined;
        const rendered = formatValue(&tmp, value);
        @memcpy(self.buf[0..rendered.len], rendered);
        self.len = rendered.len;
        self.error_state = false;
        self.evaluated = true;
    }
};

// ---------------------------------------------------------------------------
// Expression evaluator: + - * /, parentheses, unary signs, decimals
// ---------------------------------------------------------------------------

const EvalError = error{ Invalid, DivisionByZero, Overflow };

const Parser = struct {
    src: []const u8,
    i: usize = 0,

    fn skipSpace(self: *Parser) void {
        while (self.i < self.src.len and self.src[self.i] == ' ') self.i += 1;
    }

    fn peek(self: *Parser) ?u8 {
        self.skipSpace();
        return if (self.i < self.src.len) self.src[self.i] else null;
    }

    fn parseExpr(self: *Parser) EvalError!f64 {
        var value = try self.parseTerm();
        while (true) {
            const c = self.peek() orelse break;
            if (c == '+') {
                self.i += 1;
                value += try self.parseTerm();
            } else if (c == '-') {
                self.i += 1;
                value -= try self.parseTerm();
            } else break;
        }
        return value;
    }

    fn parseTerm(self: *Parser) EvalError!f64 {
        var value = try self.parseFactor();
        while (true) {
            const c = self.peek() orelse break;
            if (c == '*') {
                self.i += 1;
                value *= try self.parseFactor();
            } else if (c == '/') {
                self.i += 1;
                const divisor = try self.parseFactor();
                if (divisor == 0) return error.DivisionByZero;
                value /= divisor;
            } else break;
        }
        return value;
    }

    fn parseFactor(self: *Parser) EvalError!f64 {
        const c = self.peek() orelse return error.Invalid;
        if (c == '+') {
            self.i += 1;
            return self.parseFactor();
        }
        if (c == '-') {
            self.i += 1;
            return -(try self.parseFactor());
        }
        if (c == '(') {
            self.i += 1;
            const value = try self.parseExpr();
            if (self.peek() != ')') return error.Invalid;
            self.i += 1;
            return value;
        }
        return self.parseNumber();
    }

    fn parseNumber(self: *Parser) EvalError!f64 {
        self.skipSpace();
        const start = self.i;
        var seen_dot = false;
        while (self.i < self.src.len) {
            const c = self.src[self.i];
            if (std.ascii.isDigit(c)) {
                self.i += 1;
            } else if (c == '.' and !seen_dot) {
                seen_dot = true;
                self.i += 1;
            } else break;
        }
        if (self.i == start) return error.Invalid;
        return std.fmt.parseFloat(f64, self.src[start..self.i]) catch error.Invalid;
    }
};

fn evaluate(src: []const u8) EvalError!f64 {
    var parser: Parser = .{ .src = src };
    if (parser.peek() == null) return error.Invalid;
    const value = try parser.parseExpr();
    if (parser.peek() != null) return error.Invalid;
    if (!std.math.isFinite(value)) return error.Overflow;
    return value;
}

/// Renders a float compactly: 7.000000 -> "7", 0.333333 -> "0.333333",
/// very large/small values go to scientific notation.
fn formatValue(buf: []u8, value: f64) []const u8 {
    if (std.math.isNan(value)) return "nan";
    if (!std.math.isFinite(value)) return if (value < 0) "-inf" else "inf";
    const mag = @abs(value);
    if (mag != 0 and (mag >= 1e12 or mag < 1e-6)) {
        return std.fmt.bufPrint(buf, "{e:.4}", .{value}) catch "?";
    }
    var tmp: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{d:.6}", .{value}) catch return "?";
    var end = s.len;
    if (std.mem.indexOfScalar(u8, s, '.') != null) {
        while (end > 0 and s[end - 1] == '0') end -= 1;
        if (end > 0 and s[end - 1] == '.') end -= 1;
    }
    const out = s[0..end];
    if (std.mem.eql(u8, out, "-0")) return "0";
    @memcpy(buf[0..out.len], out);
    return buf[0..out.len];
}

// ---------------------------------------------------------------------------
// UI
// ---------------------------------------------------------------------------

const keypad = [5][4][]const u8{
    .{ "C", "(", ")", "/" },
    .{ "7", "8", "9", "*" },
    .{ "4", "5", "6", "-" },
    .{ "1", "2", "3", "+" },
    .{ "0", ".", "DEL", "=" },
};

pub fn main(init: std.process.Init) !void {
    const headless = init.environ_map.get("ZIPUI_HEADLESS") != null;
    var app = try zipui.App.init(init.gpa, init.io, .{
        .theme = zipui.Theme.dark,
        .window = .{
            .title = "ZiPUI Calculator",
            .width = 420,
            .height = 600,
            .display = init.environ_map.get("DISPLAY"),
            .wayland_display = init.environ_map.get("WAYLAND_DISPLAY"),
            .runtime_dir = init.environ_map.get("XDG_RUNTIME_DIR"),
            .xauthority = init.environ_map.get("XAUTHORITY"),
            .home = init.environ_map.get("HOME"),
            .backend = if (headless) .headless else .auto,
        },
    });
    defer app.deinit();

    var calc: Calc = .{};
    // Screenshot aid: prefill the expression headlessly.
    if (init.environ_map.get("ZIPUI_EXPR")) |q| calc.pushToken(q);
    try app.run(draw, &calc);

    if (init.environ_map.get("ZIPUI_DUMP")) |path| {
        try app.dumpPpm(path);
    }
}

fn draw(ui: *zipui.Context, userdata: ?*anyopaque) void {
    const calc: *Calc = @ptrCast(@alignCast(userdata.?));
    const t = ui.theme;
    const vp = ui.viewport();
    ui.linearGradient(vp, t.background, zipui.Color.lerp(t.background, t.accent, 0.05));

    // Keyboard: digits, operators, Enter (=), Backspace, Escape (clear).
    for (ui.input.keys()) |kev| {
        switch (kev.key) {
            .char => |c| {
                if (std.ascii.isDigit(c) or std.mem.indexOfScalar(u8, ".+-*/()", c) != null) {
                    calc.pushToken(&.{c});
                }
            },
            .enter => calc.equals(),
            .backspace => calc.backspace(),
            .escape => calc.clear(),
            else => {},
        }
    }

    const root = ui.column(.{ .padding = .all(20), .gap = 14, .cross_align = .center });
    defer root.end();

    {
        const header = ui.row(.{ .height = 40, .gap = 10, .cross_align = .center });
        defer header.end();
        _ = ui.text("Calculator", .{ .scale = 2, .color = t.text, .id = 1 });
        _ = ui.badge("ZiPUI", .{ .id = 2 });
    }

    {
        const panel = ui.card(.{ .width = 360, .padding = .all(20), .gap = 14 });
        defer panel.end();

        // ---- display -------------------------------------------------
        const display = ui.allocate(ui.availableWidth(), 96);
        ui.roundedRect(display, 14, t.surface_high, .{ .width = 1, .color = t.border });

        const expr = calc.text();
        const shown = if (expr.len == 0) "0" else expr;

        var num_buf: [64]u8 = undefined;
        var line_buf: [80]u8 = undefined;
        var result_text: []const u8 = "";
        var result_color = t.text_muted;
        if (calc.error_state) {
            result_text = "invalid expression";
            result_color = t.danger;
        } else if (expr.len > 0) {
            if (evaluate(expr)) |value| {
                const num = formatValue(&num_buf, value);
                result_text = std.fmt.bufPrint(&line_buf, "= {s}", .{num}) catch "";
            } else |_| {}
        }

        ui.pushClip(display.inset(.{ .left = 12, .right = 12, .top = 6, .bottom = 6 }));
        {
            const m = ui.measureText(shown, 2);
            ui.textAt(.{ .x = display.right() - 12 - m.x, .y = display.y + 12 }, shown, .{
                .color = if (calc.error_state) t.danger else t.text,
                .scale = 2,
            });
        }
        if (result_text.len > 0) {
            const m = ui.measureText(result_text, 1);
            ui.textAt(.{ .x = display.right() - 12 - m.x, .y = display.y + 64 }, result_text, .{ .color = result_color });
        }
        ui.popClip();

        var sig = std.hash.Wyhash.init(0xca1c);
        sig.update(expr);
        sig.update(result_text);
        sig.update(std.mem.asBytes(&calc.error_state));
        ui.trackRect(50, display, sig.final());

        // ---- keypad --------------------------------------------------
        const gap: f32 = 10;
        const cell_w = (ui.availableWidth() - 3 * gap) / 4;
        const cell_h: f32 = 52;
        for (keypad, 0..) |row_labels, r| {
            const row = ui.row(.{ .height = cell_h, .gap = gap });
            defer row.end();
            for (row_labels, 0..) |label, c| {
                drawKey(ui, calc, ui.allocate(cell_w, cell_h), label, 100 + r * 4 + c);
            }
        }

        _ = ui.text("click or type   |   Esc clears", .{ .color = t.text_muted, .id = 3 });
    }
}

const KeyKind = enum { digit, op, clear, del, equal };

fn drawKey(ui: *zipui.Context, calc: *Calc, rect: zipui.Rect, label: []const u8, id: u64) void {
    const t = ui.theme;
    const hovered = rect.contains(ui.input.mouse);
    const pressed = hovered and ui.input.mouse_down;
    const clicked = hovered and ui.input.pressed and ui.input.mouse_button == .left;
    ui.trackRect(id, rect, @as(u64, @intFromBool(hovered)) | (@as(u64, @intFromBool(pressed)) << 1));

    const kind: KeyKind = if (std.mem.eql(u8, label, "C"))
        .clear
    else if (std.mem.eql(u8, label, "DEL"))
        .del
    else if (std.mem.eql(u8, label, "="))
        .equal
    else if (label.len == 1 and std.mem.indexOfScalar(u8, "+-*/", label[0]) != null)
        .op
    else
        .digit;

    var bg: zipui.Color = t.surface_high;
    var fg: zipui.Color = t.text;
    switch (kind) {
        .digit => bg = if (pressed) t.surface_active else if (hovered) t.surface_hover else t.surface_high,
        .op => {
            bg = if (pressed) t.accent.withAlpha(80) else if (hovered) t.accent.withAlpha(50) else t.surface;
            fg = t.accent;
        },
        .clear => {
            bg = t.danger.withAlpha(if (pressed) 70 else if (hovered) 48 else 24);
            fg = t.danger;
        },
        .del => {
            bg = if (pressed) t.surface_active else if (hovered) t.surface_hover else t.surface_high;
            fg = t.text_muted;
        },
        .equal => {
            bg = if (hovered or pressed) t.accent_hover else t.accent;
            fg = t.background;
        },
    }

    ui.roundedRect(rect, 12, bg, if (kind == .equal) null else .{ .width = 1, .color = t.border });
    ui.textCentered(rect, label, .{ .color = fg, .scale = if (label.len > 1) 1 else 2 });

    if (clicked) {
        switch (kind) {
            .clear => calc.clear(),
            .del => calc.backspace(),
            .equal => calc.equals(),
            .digit, .op => calc.pushToken(label),
        }
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "evaluator handles precedence, parentheses and signs" {
    const cases = [_]struct { src: []const u8, want: f64 }{
        .{ .src = "1+2*3", .want = 7 },
        .{ .src = "(1+2)*3", .want = 9 },
        .{ .src = "2.5*4", .want = 10 },
        .{ .src = "-3+1", .want = -2 },
        .{ .src = "2*(3+4)", .want = 14 },
        .{ .src = "10/4", .want = 2.5 },
        .{ .src = "-(2+3)", .want = -5 },
    };
    for (cases) |c| {
        try std.testing.expectApproxEqAbs(c.want, try evaluate(c.src), 1e-9);
    }
}

test "evaluator rejects malformed input" {
    try std.testing.expectError(error.Invalid, evaluate("1+"));
    try std.testing.expectError(error.Invalid, evaluate("abc"));
    try std.testing.expectError(error.Invalid, evaluate("(1+2"));
    try std.testing.expectError(error.Invalid, evaluate("1 2"));
    try std.testing.expectError(error.DivisionByZero, evaluate("1/0"));
}

test "formatValue trims trailing zeros" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("7", formatValue(&buf, 7));
    try std.testing.expectEqualStrings("2.5", formatValue(&buf, 2.5));
    try std.testing.expectEqualStrings("0", formatValue(&buf, -0.0));
    try std.testing.expectEqualStrings("0.333333", formatValue(&buf, 1.0 / 3.0));
}

test "calculator edits and evaluates in place" {
    var calc: Calc = .{};
    for ("12+30") |c| calc.pushToken(&.{c});
    calc.equals();
    try std.testing.expectEqualStrings("42", calc.text());
    // An operator continues from the result, a digit starts fresh.
    calc.pushToken("+");
    try std.testing.expectEqualStrings("42+", calc.text());
    calc.pushToken("8");
    calc.equals();
    try std.testing.expectEqualStrings("50", calc.text());
    calc.pushToken("7");
    try std.testing.expectEqualStrings("7", calc.text());
    calc.backspace();
    try std.testing.expectEqualStrings("", calc.text());
    calc.clear();
    try std.testing.expectEqualStrings("", calc.text());
}
