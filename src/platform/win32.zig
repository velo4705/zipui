//! Native Win32 window backend: classic USER32 window + GDI blitting.
//!
//! The framework owns one top-level window per process. Messages are
//! translated into the same platform-neutral `Event` union the X11 backend
//! produces, pixels are uploaded with `StretchDIBits`, and the clipboard uses
//! `CF_UNICODETEXT`.
//!
//! This backend is cross-compiled and reviewed on Linux (no Windows machine in
//! the development environment), so treat it as CI-grade until it has run on
//! real hardware.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const windows = std.os.windows;
const geometry = @import("../geometry.zig");
const event_mod = @import("event.zig");

pub const Event = event_mod.Event;
pub const MouseButton = event_mod.MouseButton;
pub const Key = event_mod.Key;
pub const KeyEvent = event_mod.KeyEvent;
pub const Modifiers = event_mod.Modifiers;

const HWND = windows.HWND;
const HINSTANCE = windows.HINSTANCE;
const HDC = windows.HDC;
const HANDLE = windows.HANDLE;
const DWORD = windows.DWORD;
const UINT = windows.UINT;
const WPARAM = usize;
const LPARAM = isize;
const LRESULT = isize;
const ATOM = u16;

const Allocator = std.mem.Allocator;

pub const Options = struct {
    title: []const u8 = "ZiPUI",
    width: u32 = 800,
    height: u32 = 600,
};

// -- Win32 ABI declarations (user32/gdi32 live outside Zig's std) ------------

const POINT = extern struct { x: i32, y: i32 };
const RECT = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
const MSG = extern struct {
    hwnd: ?HWND,
    message: UINT,
    wParam: WPARAM,
    lParam: LPARAM,
    time: DWORD,
    pt: POINT,
};
const WndProcFn = *const fn (HWND, UINT, WPARAM, LPARAM) callconv(.winapi) LRESULT;
const WNDCLASSEXW = extern struct {
    cbSize: UINT,
    style: UINT,
    lpfnWndProc: WndProcFn,
    cbClsExtra: c_int,
    cbWndExtra: c_int,
    hInstance: HINSTANCE,
    hIcon: ?*anyopaque,
    hCursor: ?*anyopaque,
    hbrBackground: ?*anyopaque,
    lpszMenuName: ?[*:0]const u16,
    lpszClassName: [*:0]const u16,
    hIconSm: ?*anyopaque,
};
const PAINTSTRUCT = extern struct {
    hdc: HDC,
    fErase: c_int,
    rcPaint: RECT,
    fRestore: c_int,
    fIncUpdate: c_int,
    rgbReserved: [32]u8,
};
const BITMAPINFOHEADER = extern struct {
    biSize: DWORD,
    biWidth: i32,
    biHeight: i32,
    biPlanes: u16,
    biBitCount: u16,
    biCompression: DWORD,
    biSizeImage: DWORD,
    biXPelsPerMeter: i32,
    biYPelsPerMeter: i32,
    biClrUsed: DWORD,
    biClrImportant: DWORD,
};
const BITMAPINFO = extern struct {
    bmiHeader: BITMAPINFOHEADER,
    bmiColors: [1]DWORD,
};
const TRACKMOUSEEVENT = extern struct {
    cbSize: DWORD,
    dwFlags: DWORD,
    hwndTrack: HWND,
    dwHoverTime: DWORD,
};

extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi) ATOM;
extern "user32" fn CreateWindowExW(
    ex_style: DWORD,
    class_name: [*:0]const u16,
    window_name: [*:0]const u16,
    style: DWORD,
    x: c_int,
    y: c_int,
    w: c_int,
    h: c_int,
    parent: ?HWND,
    menu: ?*anyopaque,
    instance: HINSTANCE,
    param: ?*anyopaque,
) callconv(.winapi) ?HWND;
extern "user32" fn DefWindowProcW(HWND, UINT, WPARAM, LPARAM) callconv(.winapi) LRESULT;
extern "user32" fn ShowWindow(HWND, c_int) callconv(.winapi) c_int;
extern "user32" fn UpdateWindow(HWND) callconv(.winapi) c_int;
extern "user32" fn DestroyWindow(HWND) callconv(.winapi) c_int;
extern "user32" fn GetMessageW(*MSG, ?HWND, UINT, UINT) callconv(.winapi) c_int;
extern "user32" fn PeekMessageW(*MSG, ?HWND, UINT, UINT, UINT) callconv(.winapi) c_int;
extern "user32" fn TranslateMessage(*const MSG) callconv(.winapi) c_int;
extern "user32" fn DispatchMessageW(*const MSG) callconv(.winapi) LRESULT;
extern "user32" fn PostQuitMessage(c_int) callconv(.winapi) void;
extern "user32" fn BeginPaint(HWND, *PAINTSTRUCT) callconv(.winapi) HDC;
extern "user32" fn EndPaint(HWND, *const PAINTSTRUCT) callconv(.winapi) c_int;
extern "user32" fn GetDC(?HWND) callconv(.winapi) ?HDC;
extern "user32" fn ReleaseDC(?HWND, HDC) callconv(.winapi) c_int;
extern "user32" fn GetClientRect(HWND, *RECT) callconv(.winapi) c_int;
extern "user32" fn ScreenToClient(HWND, *POINT) callconv(.winapi) c_int;
extern "user32" fn GetKeyState(c_int) callconv(.winapi) i16;
extern "user32" fn MsgWaitForMultipleObjectsEx(
    count: DWORD,
    handles: ?[*]const HANDLE,
    timeout_ms: DWORD,
    wake_mask: DWORD,
    flags: DWORD,
) callconv(.winapi) DWORD;
extern "user32" fn TrackMouseEvent(*TRACKMOUSEEVENT) callconv(.winapi) c_int;
extern "user32" fn SetProcessDPIAware() callconv(.winapi) c_int;
extern "user32" fn OpenClipboard(?HWND) callconv(.winapi) c_int;
extern "user32" fn CloseClipboard() callconv(.winapi) c_int;
extern "user32" fn EmptyClipboard() callconv(.winapi) c_int;
extern "user32" fn SetClipboardData(u32, ?HANDLE) callconv(.winapi) ?HANDLE;
extern "user32" fn GetClipboardData(u32) callconv(.winapi) ?HANDLE;
extern "user32" fn IsClipboardFormatAvailable(u32) callconv(.winapi) c_int;
extern "gdi32" fn StretchDIBits(
    hdc: HDC,
    x_dst: c_int,
    y_dst: c_int,
    w_dst: c_int,
    h_dst: c_int,
    x_src: c_int,
    y_src: c_int,
    w_src: c_int,
    h_src: c_int,
    bits: *const anyopaque,
    info: *const BITMAPINFO,
    usage: UINT,
    rop: DWORD,
) callconv(.winapi) c_int;
extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) ?HINSTANCE;
extern "kernel32" fn GlobalAlloc(flags: UINT, bytes: usize) callconv(.winapi) ?HANDLE;
extern "kernel32" fn GlobalLock(handle: HANDLE) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalUnlock(handle: HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn GlobalFree(handle: HANDLE) callconv(.winapi) ?HANDLE;

const WM_DESTROY = 0x0002;
const WM_SIZE = 0x0005;
const WM_PAINT = 0x000F;
const WM_CLOSE = 0x0010;
const WM_KEYDOWN = 0x0100;
const WM_KEYUP = 0x0101;
const WM_CHAR = 0x0102;
const WM_MOUSEMOVE = 0x0200;
const WM_LBUTTONDOWN = 0x0201;
const WM_LBUTTONUP = 0x0202;
const WM_RBUTTONDOWN = 0x0204;
const WM_RBUTTONUP = 0x0205;
const WM_MBUTTONDOWN = 0x0207;
const WM_MBUTTONUP = 0x0208;
const WM_MOUSEWHEEL = 0x020A;
const WM_MOUSELEAVE = 0x02A3;

const WS_OVERLAPPEDWINDOW: DWORD = 0x00CF0000;
const WS_VISIBLE: DWORD = 0x10000000;
const CW_USEDEFAULT: c_int = @bitCast(@as(u32, 0x80000000));
const SW_SHOW = 5;
const PM_REMOVE = 0x0001;
const QS_ALLINPUT = 0x04FF;
const WAIT_TIMEOUT = 258;
const TME_LEAVE = 0x00000002;
const CF_UNICODETEXT = 13;
const GMEM_MOVEABLE = 0x0002;
const DIB_RGB_COLORS = 0;
const SRCCOPY = 0x00CC0020;
const BI_RGB = 0;

// -- Global window state ----------------------------------------------------
//
// One top-level window per process: the window procedure has no per-instance
// user data to chase through moving `Window` values, so the backend keeps its
// message queue and buffers here.

const State = struct {
    hwnd: ?HWND = null,
    class_registered: bool = false,
    queue: [128]Event = undefined,
    q_head: usize = 0,
    q_len: usize = 0,
    width: u32 = 0,
    height: u32 = 0,
    tracking_leave: bool = false,
    closed: bool = false,
    clipboard: []u8 = &.{},
    clipboard_len: usize = 0,
};

var g: State = .{};

fn enqueue(ev: Event) void {
    if (g.q_len == g.queue.len) {
        g.q_head = (g.q_head + 1) % g.queue.len;
        g.q_len -= 1;
    }
    g.queue[(g.q_head + g.q_len) % g.queue.len] = ev;
    g.q_len += 1;
}

fn pop() ?Event {
    if (g.q_len == 0) return null;
    const ev = g.queue[g.q_head];
    g.q_head = (g.q_head + 1) % g.queue.len;
    g.q_len -= 1;
    return ev;
}

fn xFromLParam(lparam: LPARAM) i32 {
    return @as(i16, @bitCast(@as(u16, @truncate(@as(usize, @bitCast(lparam))))));
}

fn yFromLParam(lparam: LPARAM) i32 {
    return @as(i16, @bitCast(@as(u16, @truncate(@as(usize, @bitCast(lparam)) >> 16))));
}

fn currentMods() Modifiers {
    return .{
        .shift = GetKeyState(0x10) < 0,
        .ctrl = GetKeyState(0x11) < 0,
        .alt = GetKeyState(0x12) < 0,
    };
}

fn namedKey(vk: WPARAM) ?Key {
    return switch (vk & 0xff) {
        0x08 => .backspace,
        0x09 => .tab,
        0x0D => .enter,
        0x1B => .escape,
        0x25 => .left,
        0x26 => .up,
        0x27 => .right,
        0x28 => .down,
        else => null,
    };
}

fn wndProc(hwnd: HWND, msg: UINT, wparam: WPARAM, lparam: LPARAM) callconv(.winapi) LRESULT {
    switch (msg) {
        WM_SIZE => {
            g.width = @max(1, @as(u32, @truncate(wparam)));
            g.height = @max(1, @as(u32, @truncate(wparam >> 16)));
            enqueue(.{ .resize = .{ .width = g.width, .height = g.height } });
            return 0;
        },
        WM_PAINT => {
            var ps: PAINTSTRUCT = undefined;
            _ = BeginPaint(hwnd, &ps);
            enqueue(.{ .expose = .{
                .x = ps.rcPaint.left,
                .y = ps.rcPaint.top,
                .w = ps.rcPaint.right - ps.rcPaint.left,
                .h = ps.rcPaint.bottom - ps.rcPaint.top,
            } });
            _ = EndPaint(hwnd, &ps);
            return 0;
        },
        WM_CLOSE => {
            enqueue(.close);
            return 0;
        },
        WM_DESTROY => {
            g.closed = true;
            PostQuitMessage(0);
            return 0;
        },
        WM_KEYDOWN => {
            if (namedKey(wparam)) |key| {
                enqueue(.{ .key_down = .{ .key = key, .mods = currentMods() } });
            }
            return 0;
        },
        WM_KEYUP => {
            if (namedKey(wparam)) |key| {
                enqueue(.{ .key_up = .{ .key = key, .mods = currentMods() } });
            }
            return 0;
        },
        WM_CHAR => {
            const code: u8 = @truncate(wparam);
            // 1..26 are Ctrl+letter; the named keys already produced their own
            // events, so skip the control codes for those.
            if (code >= 1 and code <= 26 and code != 8 and code != 9 and code != 10 and code != 13) {
                enqueue(.{ .key_down = .{
                    .key = .{ .char = 'a' + code - 1 },
                    .mods = .{ .ctrl = true },
                } });
            } else if (code >= 0x20 and code <= 0x7e) {
                enqueue(.{ .key_down = .{ .key = .{ .char = code }, .mods = currentMods() } });
            }
            return 0;
        },
        WM_MOUSEMOVE => {
            if (!g.tracking_leave) {
                var tme = TRACKMOUSEEVENT{
                    .cbSize = @sizeOf(TRACKMOUSEEVENT),
                    .dwFlags = TME_LEAVE,
                    .hwndTrack = hwnd,
                    .dwHoverTime = 0,
                };
                _ = TrackMouseEvent(&tme);
                g.tracking_leave = true;
            }
            enqueue(.{ .mouse_move = .{
                .x = @floatFromInt(xFromLParam(lparam)),
                .y = @floatFromInt(yFromLParam(lparam)),
            } });
            return 0;
        },
        WM_MOUSELEAVE => {
            g.tracking_leave = false;
            enqueue(.mouse_leave);
            return 0;
        },
        WM_LBUTTONDOWN, WM_RBUTTONDOWN, WM_MBUTTONDOWN, WM_LBUTTONUP, WM_RBUTTONUP, WM_MBUTTONUP => {
            const button: MouseButton = switch (msg) {
                WM_LBUTTONDOWN, WM_LBUTTONUP => .left,
                WM_RBUTTONDOWN, WM_RBUTTONUP => .right,
                else => .middle,
            };
            const pos = geometry.Vec2{
                .x = @floatFromInt(xFromLParam(lparam)),
                .y = @floatFromInt(yFromLParam(lparam)),
            };
            const down = msg == WM_LBUTTONDOWN or msg == WM_RBUTTONDOWN or msg == WM_MBUTTONDOWN;
            enqueue(if (down)
                .{ .mouse_down = .{ .pos = pos, .button = button } }
            else
                .{ .mouse_up = .{ .pos = pos, .button = button } });
            return 0;
        },
        WM_MOUSEWHEEL => {
            const delta: i16 = @bitCast(@as(u16, @truncate(wparam >> 16)));
            var pt = POINT{ .x = xFromLParam(lparam), .y = yFromLParam(lparam) };
            _ = ScreenToClient(hwnd, &pt);
            enqueue(.{ .scroll = .{ .y = -@as(f32, @floatFromInt(delta)) / 120.0 } });
            return 0;
        },
        else => {},
    }
    return DefWindowProcW(hwnd, msg, wparam, lparam);
}

fn dispatch(msg: *MSG) void {
    _ = TranslateMessage(msg);
    _ = DispatchMessageW(msg);
}

// -- Window -----------------------------------------------------------------

pub const Window = struct {
    gpa: Allocator,
    io: Io,

    pub fn init(gpa: Allocator, io: Io, opts: Options) !Window {
        _ = SetProcessDPIAware();
        const instance = GetModuleHandleW(null) orelse return error.NoInstance;
        const class_name = std.unicode.utf8ToUtf16LeStringLiteral("ZiPUIWindow");

        if (!g.class_registered) {
            const wc = WNDCLASSEXW{
                .cbSize = @sizeOf(WNDCLASSEXW),
                .style = 0,
                .lpfnWndProc = wndProc,
                .cbClsExtra = 0,
                .cbWndExtra = 0,
                .hInstance = instance,
                .hIcon = null,
                .hCursor = null,
                .hbrBackground = null,
                .lpszMenuName = null,
                .lpszClassName = class_name,
                .hIconSm = null,
            };
            if (RegisterClassExW(&wc) == 0) return error.RegisterClassFailed;
            g.class_registered = true;
        }

        var title_buf: [512]u16 = undefined;
        const title_len = std.unicode.utf8ToUtf16Le(&title_buf, opts.title) catch 0;
        title_buf[title_len] = 0;

        const hwnd = CreateWindowExW(
            0,
            class_name,
            @ptrCast(&title_buf),
            WS_OVERLAPPEDWINDOW | WS_VISIBLE,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            @intCast(opts.width),
            @intCast(opts.height),
            null,
            null,
            instance,
            null,
        ) orelse return error.CreateWindowFailed;
        g.hwnd = hwnd;

        var rc: RECT = undefined;
        _ = GetClientRect(hwnd, &rc);
        g.width = @intCast(@max(1, rc.right - rc.left));
        g.height = @intCast(@max(1, rc.bottom - rc.top));
        g.closed = false;
        _ = ShowWindow(hwnd, SW_SHOW);
        _ = UpdateWindow(hwnd);

        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *Window) void {
        if (g.hwnd) |hwnd| {
            _ = DestroyWindow(hwnd);
            g.hwnd = null;
        }
        if (g.clipboard.len > 0) self.gpa.free(g.clipboard);
        g = .{};
    }

    pub fn size(_: *const Window) geometry.Size {
        return .{ .width = g.width, .height = g.height };
    }

    pub fn nextEvent(_: *Window) ?Event {
        return nextEventTimeout(-1);
    }

    pub fn nextEventTimeout(_: *Window, timeout_ms: i32) ?Event {
        if (pop()) |ev| return ev;
        if (g.closed) return .close;
        while (true) {
            if (timeout_ms < 0) {
                var msg: MSG = undefined;
                if (GetMessageW(&msg, null, 0, 0) <= 0) return .close;
                dispatch(&msg);
            } else {
                const timeout: DWORD = @intCast(timeout_ms);
                _ = MsgWaitForMultipleObjectsEx(0, null, timeout, QS_ALLINPUT, 0);
                var msg: MSG = undefined;
                while (PeekMessageW(&msg, null, 0, 0, PM_REMOVE) != 0) dispatch(&msg);
            }
            if (pop()) |ev| return ev;
        }
    }

    pub fn pollEvent(_: *Window) ?Event {
        if (pop()) |ev| return ev;
        var msg: MSG = undefined;
        if (PeekMessageW(&msg, null, 0, 0, PM_REMOVE) != 0) dispatch(&msg);
        return pop();
    }

    pub fn present(_: *Window, pixels: []const u32, stride: u32, regions: []const geometry.PixelRect) !void {
        const hwnd = g.hwnd orelse return error.NoWindow;
        const hdc = GetDC(hwnd) orelse return error.DeviceContext;
        defer _ = ReleaseDC(hwnd, hdc);

        var info = BITMAPINFO{
            .bmiHeader = .{
                .biSize = @sizeOf(BITMAPINFOHEADER),
                .biWidth = @intCast(stride),
                // Negative height: rows are stored top-down.
                .biHeight = -@as(i32, @intCast(g.height)),
                .biPlanes = 1,
                .biBitCount = 32,
                .biCompression = BI_RGB,
                .biSizeImage = 0,
                .biXPelsPerMeter = 0,
                .biYPelsPerMeter = 0,
                .biClrUsed = 0,
                .biClrImportant = 0,
            },
            .bmiColors = undefined,
        };

        for (regions) |region| {
            const r = region.intersect(.{ .x = 0, .y = 0, .w = @intCast(g.width), .h = @intCast(g.height) });
            if (r.isEmpty()) continue;
            _ = StretchDIBits(
                hdc,
                r.x,
                r.y,
                r.w,
                r.h,
                r.x,
                r.y,
                r.w,
                r.h,
                @ptrCast(pixels.ptr),
                &info,
                DIB_RGB_COLORS,
                SRCCOPY,
            );
        }
    }

    pub fn clipboardWrite(self: *Window, value: []const u8) void {
        const hwnd = g.hwnd orelse return;
        if (OpenClipboard(hwnd) == 0) return;
        defer _ = CloseClipboard();
        _ = EmptyClipboard();

        const wide_len = value.len + 1;
        const mem = GlobalAlloc(GMEM_MOVEABLE, wide_len * 2) orelse return;
        const locked = GlobalLock(mem) orelse {
            _ = GlobalFree(mem);
            return;
        };
        const wide: [*]u16 = @ptrCast(@alignCast(locked));
        var i: usize = 0;
        while (i < value.len) : (i += 1) wide[i] = value[i];
        wide[value.len] = 0;
        _ = GlobalUnlock(mem);
        if (SetClipboardData(CF_UNICODETEXT, mem) == null) {
            _ = GlobalFree(mem);
        }
        _ = self;
    }

    pub fn clipboardRead(_: *Window, buf: []u8) []const u8 {
        const hwnd = g.hwnd orelse return "";
        if (IsClipboardFormatAvailable(CF_UNICODETEXT) == 0) return "";
        if (OpenClipboard(hwnd) == 0) return "";
        defer _ = CloseClipboard();
        const handle = GetClipboardData(CF_UNICODETEXT) orelse return "";
        const locked = GlobalLock(handle) orelse return "";
        defer _ = GlobalUnlock(handle);
        const wide: [*:0]const u16 = @ptrCast(@alignCast(locked));
        const n = std.unicode.utf16LeToUtf8(buf, std.mem.span(wide)) catch return "";
        return buf[0..n];
    }
};
