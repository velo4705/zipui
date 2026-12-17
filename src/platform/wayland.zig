//! Native Wayland backend, implemented directly against the wire protocol
//! over the Unix socket. No libwayland, no xdg-shell code generator.
//!
//! Supported: wl_compositor, wl_shm (ARGB8888, double buffering), xdg-shell
//! (toplevel, configure/ack/close), wl_seat with keyboard (US layout, evdev
//! keycodes) and pointer (motion, buttons, vertical axis).
//!
//! Not implemented yet: clipboard/data-device, touch, HiDPI buffer scale,
//! input methods, decorations. Clipboard calls are no-ops.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const linux = std.os.linux;
const geometry = @import("../geometry.zig");
const event_mod = @import("event.zig");

pub const Event = event_mod.Event;
pub const MouseButton = event_mod.MouseButton;
pub const Key = event_mod.Key;
pub const KeyEvent = event_mod.KeyEvent;
pub const Modifiers = event_mod.Modifiers;

const Allocator = std.mem.Allocator;

pub const Options = struct {
    title: []const u8 = "ZiPUI",
    width: u32 = 800,
    height: u32 = 600,
    /// Wayland socket name, e.g. "wayland-0".
    wayland_display: []const u8,
    /// Directory containing the socket, usually $XDG_RUNTIME_DIR.
    runtime_dir: []const u8,
};

const Kind = enum {
    registry,
    callback,
    compositor,
    surface,
    shm,
    pool,
    buffer,
    xdg_wm_base,
    xdg_surface,
    toplevel,
    seat,
    keyboard,
    pointer,
};

const Object = struct {
    id: u32,
    kind: Kind,
};

const Buffer = struct {
    id: u32 = 0,
    /// The shm pool is kept alive with the buffer. Destroying it earlier is
    /// legal, but some compositors (gamescope among them) misparse the stream
    /// afterwards, so it dies together with the buffer.
    pool: u32 = 0,
    memory: []align(std.heap.page_size_min) u8 = &.{},
    pixels: []u32 = &.{},
    stride: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    busy: bool = false,
};

const max_objects = 256;
const buffer_count = 2;
const ARGB8888: u32 = 0;

/// Builds one Wayland request: 8-byte header plus little-endian arguments.
const Msg = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn init(object_id: u32, opcode: u16) Msg {
        var m = Msg{};
        std.mem.writeInt(u32, m.buf[0..4], object_id, .little);
        std.mem.writeInt(u16, m.buf[4..6], opcode, .little);
        m.len = 8;
        return m;
    }

    fn putU32(self: *Msg, value: u32) void {
        std.mem.writeInt(u32, self.buf[self.len..][0..4], value, .little);
        self.len += 4;
    }

    fn putI32(self: *Msg, value: i32) void {
        self.putU32(@bitCast(value));
    }

    fn putString(self: *Msg, value: []const u8) void {
        self.putU32(@intCast(value.len + 1));
        @memcpy(self.buf[self.len..][0..value.len], value);
        self.len += value.len;
        self.buf[self.len] = 0;
        self.len += 1;
        while (self.len % 4 != 0) : (self.len += 1) self.buf[self.len] = 0;
    }

    fn send(self: *Msg, fd: posix.fd_t) !void {
        std.mem.writeInt(u16, self.buf[6..8], @intCast(self.len), .little);
        var written: usize = 0;
        while (written < self.len) {
            const rc: isize = @bitCast(linux.write(fd, self.buf[written..].ptr, self.len - written));
            if (rc < 0) return error.WriteFailed;
            written += @intCast(rc);
        }
    }

    /// Sends the message with one file descriptor attached (SCM_RIGHTS).
    fn sendWithFd(self: *Msg, fd: posix.fd_t, passed: posix.fd_t) !void {
        std.mem.writeInt(u16, self.buf[6..8], @intCast(self.len), .little);
        var iov = [_]posix.iovec_const{.{ .base = &self.buf, .len = self.len }};
        var control: [@sizeOf(posix.cmsghdr) + @sizeOf(posix.fd_t)]u8 align(@alignOf(posix.cmsghdr)) = undefined;
        const hdr: *posix.cmsghdr = @ptrCast(&control);
        hdr.* = .{
            .len = @sizeOf(posix.cmsghdr) + @sizeOf(posix.fd_t),
            .level = posix.SOL.SOCKET,
            .type = posix.SCM.RIGHTS,
        };
        @memcpy(control[@sizeOf(posix.cmsghdr)..][0..@sizeOf(posix.fd_t)], std.mem.asBytes(&passed));
        const msg = linux.msghdr_const{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &control,
            .controllen = control.len,
            .flags = 0,
        };
        const rc: isize = @bitCast(linux.sendmsg(fd, &msg, 0));
        if (rc < 0) return error.SendFailed;
    }
};

/// Reads message arguments.
const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn getU32(self: *Reader) u32 {
        const v = std.mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    fn getI32(self: *Reader) i32 {
        return @bitCast(self.getU32());
    }

    fn getString(self: *Reader) []const u8 {
        const len = self.getU32();
        if (len == 0) return "";
        const s = self.data[self.pos .. self.pos + len - 1];
        self.pos += std.mem.alignForward(usize, len, 4);
        return s;
    }

    fn skip(self: *Reader, bytes: usize) void {
        self.pos += std.mem.alignForward(usize, bytes, 4);
    }
};

pub const Window = struct {
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    fd: posix.fd_t,

    objects: [max_objects]Object = undefined,
    object_count: usize = 0,
    next_id: u32 = 2,

    compositor: u32 = 0,
    shm: u32 = 0,
    xdg_wm_base: u32 = 0,
    seat: u32 = 0,
    surface: u32 = 0,
    xdg_surface: u32 = 0,
    toplevel: u32 = 0,
    keyboard: u32 = 0,
    pointer: u32 = 0,

    width: u32 = 1,
    height: u32 = 1,
    buffers: [buffer_count]Buffer = .{ .{}, .{} },

    mods: Modifiers = .{},

    in_buf: [16384]u8 = undefined,
    in_len: usize = 0,
    pending_fds: [8]posix.fd_t = undefined,
    pending_fd_count: usize = 0,

    queue: [128]Event = undefined,
    q_head: usize = 0,
    q_len: usize = 0,

    configured: bool = false,
    pending_width: u32 = 0,
    pending_height: u32 = 0,
    closed: bool = false,
    roundtrip_done: bool = false,

    pub fn init(gpa: Allocator, io: Io, opts: Options) !Window {
        var path_buf: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ opts.runtime_dir, opts.wayland_display });
        var addr = try Io.net.UnixAddress.init(path);
        const stream = try addr.connect(io);
        errdefer stream.close(io);

        var self = Window{
            .gpa = gpa,
            .io = io,
            .stream = stream,
            .fd = stream.socket.handle,
            .width = @max(1, opts.width),
            .height = @max(1, opts.height),
        };

        _ = self.newObject(.registry);
        var m = Msg.init(1, 1); // wl_display.get_registry
        m.putU32(2);
        try m.send(self.fd);
        try self.roundtrip();

        if (self.compositor == 0 or self.shm == 0 or self.xdg_wm_base == 0) return error.MissingGlobals;

        self.surface = self.newObject(.surface);
        m = Msg.init(self.compositor, 0); // create_surface
        m.putU32(self.surface);
        try m.send(self.fd);

        self.xdg_surface = self.newObject(.xdg_surface);
        m = Msg.init(self.xdg_wm_base, 2); // get_xdg_surface
        m.putU32(self.xdg_surface);
        m.putU32(self.surface);
        try m.send(self.fd);

        self.toplevel = self.newObject(.toplevel);
        m = Msg.init(self.xdg_surface, 1); // get_toplevel
        m.putU32(self.toplevel);
        try m.send(self.fd);

        m = Msg.init(self.toplevel, 2); // set_title
        m.putString(opts.title);
        try m.send(self.fd);
        m = Msg.init(self.toplevel, 3); // set_app_id
        m.putString("zipui");
        try m.send(self.fd);

        m = Msg.init(self.surface, 6); // commit (no buffer) to get the first configure
        try m.send(self.fd);

        try self.roundtrip();
        if (!self.configured) return error.NoConfigure;
        return self;
    }

    pub fn deinit(self: *Window) void {
        for (&self.buffers) |*b| self.destroyBuffer(b);
        if (self.toplevel != 0) {
            var m = Msg.init(self.toplevel, 0);
            m.send(self.fd) catch {};
            m = Msg.init(self.xdg_surface, 0);
            m.send(self.fd) catch {};
            m = Msg.init(self.surface, 0);
            m.send(self.fd) catch {};
        }
        self.stream.close(self.io);
        for (self.pending_fds[0..self.pending_fd_count]) |fd| _ = linux.close(fd);
        self.* = undefined;
    }

    pub fn size(self: *const Window) geometry.Size {
        return .{ .width = self.width, .height = self.height };
    }

    // -- protocol plumbing --------------------------------------------------

    fn newObject(self: *Window, kind: Kind) u32 {
        const id = self.next_id;
        self.next_id += 1;
        if (self.object_count < self.objects.len) {
            self.objects[self.object_count] = .{ .id = id, .kind = kind };
            self.object_count += 1;
        }
        return id;
    }

    fn findObject(self: *const Window, id: u32) ?Object {
        for (self.objects[0..self.object_count]) |obj| {
            if (obj.id == id) return obj;
        }
        return null;
    }

    fn roundtrip(self: *Window) !void {
        const cb = self.newObject(.callback);
        var m = Msg.init(1, 0); // wl_display.sync
        m.putU32(cb);
        try m.send(self.fd);
        self.roundtrip_done = false;
        while (!self.roundtrip_done) {
            try self.readEvents(null);
        }
    }

    /// Reads one batch of bytes, queues fds, parses complete messages.
    fn readEvents(self: *Window, timeout_ms: ?i32) !void {
        if (self.in_len >= 8) {
            if (try self.processMessages()) return;
        }
        if (timeout_ms) |ms| {
            var fds = [_]posix.pollfd{.{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 }};
            const n = try posix.poll(&fds, ms);
            if (n == 0) return error.Timeout;
        }
        var control: [64]u8 align(@alignOf(posix.cmsghdr)) = undefined;
        var iov = [_][]u8{self.in_buf[self.in_len..]};
        const result = try self.stream.readWithControl(self.io, &iov, &control);
        if (result.data_len == 0) return error.ConnectionClosed;
        self.in_len += result.data_len;
        self.collectFds(control[0..result.control_len]);
        _ = try self.processMessages();
    }

    fn collectFds(self: *Window, control: []const u8) void {
        var offset: usize = 0;
        while (offset + @sizeOf(posix.cmsghdr) <= control.len) {
            const hdr: *const posix.cmsghdr = @ptrCast(@alignCast(control.ptr + offset));
            const len: usize = hdr.len;
            if (len < @sizeOf(posix.cmsghdr) or offset + len > control.len) break;
            if (hdr.level == posix.SOL.SOCKET and hdr.type == posix.SCM.RIGHTS) {
                const data = control[offset + @sizeOf(posix.cmsghdr) .. offset + len];
                const fds: []const posix.fd_t = @as([*]const posix.fd_t, @ptrCast(@alignCast(data.ptr)))[0 .. data.len / @sizeOf(posix.fd_t)];
                for (fds) |fd| {
                    if (self.pending_fd_count < self.pending_fds.len) {
                        self.pending_fds[self.pending_fd_count] = fd;
                        self.pending_fd_count += 1;
                    } else {
                        _ = linux.close(fd);
                    }
                }
            }
            offset += std.mem.alignForward(usize, len, @sizeOf(usize));
        }
    }

    fn processMessages(self: *Window) !bool {
        var processed = false;
        while (self.in_len >= 8) {
            const msg_size: usize = std.mem.readInt(u16, self.in_buf[6..8], .little);
            if (msg_size < 8 or msg_size > self.in_len) break;
            const object_id = std.mem.readInt(u32, self.in_buf[0..4], .little);
            const opcode = std.mem.readInt(u16, self.in_buf[4..6], .little);
            var reader = Reader{ .data = self.in_buf[8..msg_size] };
            try self.dispatch(object_id, opcode, &reader);
            std.mem.copyForwards(u8, self.in_buf[0 .. self.in_len - msg_size], self.in_buf[msg_size..self.in_len]);
            self.in_len -= msg_size;
            processed = true;
        }
        return processed;
    }

    fn dispatch(self: *Window, object_id: u32, opcode: u16, r: *Reader) !void {
        const obj = self.findObject(object_id) orelse return;
        switch (obj.kind) {
            .registry => switch (opcode) {
                0 => { // global
                    const name = r.getU32();
                    const iface = r.getString();
                    const version = r.getU32();
                    try self.bindGlobal(name, iface, version);
                },
                else => {},
            },
            .callback => {
                self.roundtrip_done = true;
            },
            .xdg_wm_base => switch (opcode) {
                0 => { // ping
                    const serial = r.getU32();
                    var m = Msg.init(object_id, 3); // pong
                    m.putU32(serial);
                    try m.send(self.fd);
                },
                else => {},
            },
            .xdg_surface => switch (opcode) {
                0 => { // configure
                    const serial = r.getU32();
                    var m = Msg.init(object_id, 4); // ack_configure
                    m.putU32(serial);
                    try m.send(self.fd);
                    self.configured = true;
                    if (self.pending_width != 0 and self.pending_height != 0) {
                        self.width = self.pending_width;
                        self.height = self.pending_height;
                    }
                    m = Msg.init(object_id, 3); // set_window_geometry
                    m.putI32(0);
                    m.putI32(0);
                    m.putI32(@intCast(self.width));
                    m.putI32(@intCast(self.height));
                    try m.send(self.fd);
                    self.enqueue(.{ .expose = .{
                        .x = 0,
                        .y = 0,
                        .w = @intCast(self.width),
                        .h = @intCast(self.height),
                    } });
                },
                else => {},
            },
            .toplevel => switch (opcode) {
                0 => { // configure
                    self.pending_width = @intCast(@max(0, r.getI32()));
                    self.pending_height = @intCast(@max(0, r.getI32()));
                    const states_len = r.getU32();
                    r.skip(states_len * 4);
                },
                1 => self.enqueue(.close),
                else => {},
            },
            .seat => switch (opcode) {
                0 => { // capabilities
                    const caps = r.getU32();
                    if (caps & 1 != 0 and self.pointer == 0) {
                        self.pointer = self.newObject(.pointer);
                        var m = Msg.init(object_id, 0); // get_pointer
                        m.putU32(self.pointer);
                        try m.send(self.fd);
                    }
                    if (caps & 2 != 0 and self.keyboard == 0) {
                        self.keyboard = self.newObject(.keyboard);
                        var m = Msg.init(object_id, 1); // get_keyboard
                        m.putU32(self.keyboard);
                        try m.send(self.fd);
                    }
                },
                else => {},
            },
            .keyboard => switch (opcode) {
                0 => { // keymap (format, fd, size): we map evdev codes ourselves
                    if (self.pending_fd_count > 0) {
                        _ = linux.close(self.pending_fds[0]);
                        std.mem.copyForwards(posix.fd_t, self.pending_fds[0 .. self.pending_fd_count - 1], self.pending_fds[1..self.pending_fd_count]);
                        self.pending_fd_count -= 1;
                    }
                    _ = r.getU32();
                    _ = r.getU32();
                },
                3 => { // key(serial, time, key, state)
                    _ = r.getU32();
                    _ = r.getU32();
                    const code = r.getU32() - 8;
                    const pressed = r.getU32() == 1;
                    const kev = translateKey(code, self.mods);
                    self.enqueue(if (pressed) .{ .key_down = kev } else .{ .key_up = kev });
                },
                4 => { // modifiers(serial, depressed, latched, locked, group)
                    _ = r.getU32();
                    const depressed = r.getU32();
                    self.mods = .{
                        .shift = depressed & 1 != 0,
                        .ctrl = depressed & 4 != 0,
                        .alt = depressed & 8 != 0,
                    };
                },
                else => {},
            },
            .pointer => switch (opcode) {
                2 => { // motion(time, x, y)
                    _ = r.getU32();
                    const x = fixedToFloat(r.getI32());
                    const y = fixedToFloat(r.getI32());
                    self.enqueue(.{ .mouse_move = .{ .x = x, .y = y } });
                },
                3 => { // button(serial, time, button, state)
                    _ = r.getU32();
                    _ = r.getU32();
                    const button = r.getU32();
                    const pressed = r.getU32() == 1;
                    const mods: MouseButton = switch (button) {
                        0x110 => .left,
                        0x111 => .right,
                        0x112 => .middle,
                        else => return,
                    };
                    self.enqueue(if (pressed)
                        .{ .mouse_down = .{ .pos = .{ .x = 0, .y = 0 }, .button = mods } }
                    else
                        .{ .mouse_up = .{ .pos = .{ .x = 0, .y = 0 }, .button = mods } });
                },
                4 => { // axis(time, axis, value)
                    _ = r.getU32();
                    const axis = r.getU32();
                    const value = fixedToFloat(r.getI32());
                    if (axis == 0) self.enqueue(.{ .scroll = .{ .y = value } }) else self.enqueue(.{ .scroll = .{ .x = value } });
                },
                else => {},
            },
            .buffer => switch (opcode) {
                0 => { // release
                    for (&self.buffers) |*b| {
                        if (b.id == object_id) b.busy = false;
                    }
                },
                else => {},
            },
            else => {},
        }
    }

    fn bindGlobal(self: *Window, name: u32, iface: []const u8, version: u32) !void {
        if (std.mem.eql(u8, iface, "wl_compositor")) {
            self.compositor = self.newObject(.compositor);
            try self.bind(name, iface, @min(version, 4), self.compositor);
        } else if (std.mem.eql(u8, iface, "wl_shm")) {
            self.shm = self.newObject(.shm);
            try self.bind(name, iface, 1, self.shm);
        } else if (std.mem.eql(u8, iface, "xdg_wm_base")) {
            self.xdg_wm_base = self.newObject(.xdg_wm_base);
            try self.bind(name, iface, @min(version, 2), self.xdg_wm_base);
        } else if (std.mem.eql(u8, iface, "wl_seat")) {
            self.seat = self.newObject(.seat);
            try self.bind(name, iface, @min(version, 5), self.seat);
        }
    }

    fn bind(self: *Window, name: u32, iface: []const u8, version: u32, id: u32) !void {
        var m = Msg.init(2, 0); // wl_registry.bind
        m.putU32(name);
        m.putString(iface);
        m.putU32(version);
        m.putU32(id);
        try m.send(self.fd);
    }

    fn enqueue(self: *Window, ev: Event) void {
        if (self.q_len == self.queue.len) {
            self.q_head = (self.q_head + 1) % self.queue.len;
            self.q_len -= 1;
        }
        self.queue[(self.q_head + self.q_len) % self.queue.len] = ev;
        self.q_len += 1;
    }

    fn pop(self: *Window) ?Event {
        if (self.q_len == 0) return null;
        const ev = self.queue[self.q_head];
        self.q_head = (self.q_head + 1) % self.queue.len;
        self.q_len -= 1;
        return ev;
    }

    // -- public event API ---------------------------------------------------

    pub fn nextEvent(self: *Window) ?Event {
        return self.nextEventTimeout(-1);
    }

    pub fn nextEventTimeout(self: *Window, timeout_ms: i32) ?Event {
        if (self.pop()) |ev| return ev;
        if (self.closed) return .close;
        while (true) {
            if (timeout_ms < 0) {
                self.readEvents(null) catch return .close;
            } else {
                self.readEvents(timeout_ms) catch return null;
            }
            if (self.pop()) |ev| return ev;
            if (timeout_ms >= 0) return null;
        }
    }

    pub fn pollEvent(self: *Window) ?Event {
        if (self.pop()) |ev| return ev;
        var fds = [_]posix.pollfd{.{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 }};
        const n = posix.poll(&fds, 0) catch return null;
        if (n == 0) return null;
        self.readEvents(0) catch return null;
        return self.pop();
    }

    // -- presenting ---------------------------------------------------------

    fn destroyBuffer(self: *Window, b: *Buffer) void {
        if (b.id != 0) {
            var m = Msg.init(b.id, 0); // wl_buffer.destroy
            m.send(self.fd) catch {};
        }
        if (b.pool != 0) {
            var m = Msg.init(b.pool, 2); // wl_shm_pool.destroy
            m.send(self.fd) catch {};
        }
        if (b.memory.len > 0) posix.munmap(b.memory);
        b.* = .{};
    }

    fn ensureBuffers(self: *Window) !void {
        if (self.buffers[0].width == self.width and self.buffers[0].height == self.height) return;
        // Wait for the compositor to release the old buffers before replacing.
        var waited: usize = 0;
        while ((self.buffers[0].busy or self.buffers[1].busy) and waited < 500) : (waited += 1) {
            self.readEvents(10) catch break;
        }
        for (&self.buffers) |*b| self.destroyBuffer(b);

        const stride: u32 = self.width * 4;
        const pool_size: usize = @as(usize, stride) * self.height;
        for (&self.buffers) |*b| {
            const memfd = try posix.memfd_create("zipui-wayland", 0);
            defer _ = linux.close(memfd);
            const truncated: isize = @bitCast(linux.ftruncate(memfd, @intCast(pool_size)));
            if (truncated < 0) return error.TruncateFailed;
            const memory = try posix.mmap(
                null,
                pool_size,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .SHARED },
                memfd,
                0,
            );
            const pool = self.newObject(.pool);
            var m = Msg.init(self.shm, 0); // wl_shm.create_pool
            m.putU32(pool);
            m.putI32(@intCast(pool_size));
            try m.sendWithFd(self.fd, memfd);

            const buffer_id = self.newObject(.buffer);
            m = Msg.init(pool, 0); // wl_shm_pool.create_buffer
            m.putU32(buffer_id);
            m.putI32(0);
            m.putI32(@intCast(self.width));
            m.putI32(@intCast(self.height));
            m.putI32(@intCast(stride));
            m.putU32(ARGB8888);
            try m.send(self.fd);

            b.* = .{
                .id = buffer_id,
                .pool = pool,
                .memory = memory,
                .pixels = std.mem.bytesAsSlice(u32, memory),
                .stride = stride,
                .width = self.width,
                .height = self.height,
            };
        }
    }

    fn acquireBuffer(self: *Window) !*Buffer {
        try self.ensureBuffers();
        var waited: usize = 0;
        while (waited < 500) : (waited += 1) {
            for (&self.buffers) |*b| {
                if (!b.busy) {
                    b.busy = true;
                    return b;
                }
            }
            self.readEvents(10) catch {};
        }
        return error.NoFreeBuffer;
    }

    pub fn present(self: *Window, pixels: []const u32, stride: u32, regions: []const geometry.PixelRect) !void {
        if (regions.len == 0) return;
        const b = try self.acquireBuffer();
        const bounds = geometry.PixelRect{ .x = 0, .y = 0, .w = @intCast(self.width), .h = @intCast(self.height) };
        for (regions) |region| {
            const r = region.intersect(bounds);
            if (r.isEmpty()) continue;
            var y = r.y;
            while (y < r.bottom()) : (y += 1) {
                const src = @as(usize, @intCast(y)) * stride + @as(usize, @intCast(r.x));
                const dst = @as(usize, @intCast(y)) * b.stride / 4 + @as(usize, @intCast(r.x));
                @memcpy(b.pixels[dst..][0..@intCast(r.w)], pixels[src..][0..@intCast(r.w)]);
            }
        }

        var m = Msg.init(self.surface, 1); // attach
        m.putU32(b.id);
        m.putI32(0);
        m.putI32(0);
        try m.send(self.fd);
        for (regions) |region| {
            const r = region.intersect(bounds);
            if (r.isEmpty()) continue;
            m = Msg.init(self.surface, 9); // damage_buffer
            m.putI32(r.x);
            m.putI32(r.y);
            m.putI32(r.w);
            m.putI32(r.h);
            try m.send(self.fd);
        }
        m = Msg.init(self.surface, 6); // commit
        try m.send(self.fd);
    }

    /// Wayland clipboard is not implemented yet.
    pub fn clipboardRead(_: *Window, _: []u8) []const u8 {
        return "";
    }

    pub fn clipboardWrite(_: *Window, _: []const u8) void {}
};

fn fixedToFloat(value: i32) f32 {
    return @as(f32, @floatFromInt(value)) / 256.0;
}

const LayoutPair = struct { plain: u8, shifted: u8 };

/// US QWERTY for Linux evdev keycodes.
fn usLayout(code: u32) ?LayoutPair {
    return switch (code) {
        2 => .{ .plain = '1', .shifted = '!' },
        3 => .{ .plain = '2', .shifted = '@' },
        4 => .{ .plain = '3', .shifted = '#' },
        5 => .{ .plain = '4', .shifted = '$' },
        6 => .{ .plain = '5', .shifted = '%' },
        7 => .{ .plain = '6', .shifted = '^' },
        8 => .{ .plain = '7', .shifted = '&' },
        9 => .{ .plain = '8', .shifted = '*' },
        10 => .{ .plain = '9', .shifted = '(' },
        11 => .{ .plain = '0', .shifted = ')' },
        12 => .{ .plain = '-', .shifted = '_' },
        13 => .{ .plain = '=', .shifted = '+' },
        16 => .{ .plain = 'q', .shifted = 'Q' },
        17 => .{ .plain = 'w', .shifted = 'W' },
        18 => .{ .plain = 'e', .shifted = 'E' },
        19 => .{ .plain = 'r', .shifted = 'R' },
        20 => .{ .plain = 't', .shifted = 'T' },
        21 => .{ .plain = 'y', .shifted = 'Y' },
        22 => .{ .plain = 'u', .shifted = 'U' },
        23 => .{ .plain = 'i', .shifted = 'I' },
        24 => .{ .plain = 'o', .shifted = 'O' },
        25 => .{ .plain = 'p', .shifted = 'P' },
        26 => .{ .plain = '[', .shifted = '{' },
        27 => .{ .plain = ']', .shifted = '}' },
        30 => .{ .plain = 'a', .shifted = 'A' },
        31 => .{ .plain = 's', .shifted = 'S' },
        32 => .{ .plain = 'd', .shifted = 'D' },
        33 => .{ .plain = 'f', .shifted = 'F' },
        34 => .{ .plain = 'g', .shifted = 'G' },
        35 => .{ .plain = 'h', .shifted = 'H' },
        36 => .{ .plain = 'j', .shifted = 'J' },
        37 => .{ .plain = 'k', .shifted = 'K' },
        38 => .{ .plain = 'l', .shifted = 'L' },
        39 => .{ .plain = ';', .shifted = ':' },
        40 => .{ .plain = '\'', .shifted = '"' },
        41 => .{ .plain = '`', .shifted = '~' },
        43 => .{ .plain = '\\', .shifted = '|' },
        44 => .{ .plain = 'z', .shifted = 'Z' },
        45 => .{ .plain = 'x', .shifted = 'X' },
        46 => .{ .plain = 'c', .shifted = 'C' },
        47 => .{ .plain = 'v', .shifted = 'V' },
        48 => .{ .plain = 'b', .shifted = 'B' },
        49 => .{ .plain = 'n', .shifted = 'N' },
        50 => .{ .plain = 'm', .shifted = 'M' },
        51 => .{ .plain = ',', .shifted = '<' },
        52 => .{ .plain = '.', .shifted = '>' },
        53 => .{ .plain = '/', .shifted = '?' },
        57 => .{ .plain = ' ', .shifted = ' ' },
        else => null,
    };
}

fn translateKey(code: u32, mods: Modifiers) KeyEvent {
    const named: ?Key = switch (code) {
        1 => .escape,
        14 => .backspace,
        15 => .tab,
        28 => .enter,
        103 => .up,
        105 => .left,
        106 => .right,
        108 => .down,
        else => null,
    };
    if (named) |key| return .{ .key = key, .mods = mods };
    const pair = usLayout(code) orelse return .{ .key = .{ .unknown = code }, .mods = mods };
    var ch = if (mods.shift) pair.shifted else pair.plain;
    if (mods.ctrl) ch = std.ascii.toLower(ch);
    return .{ .key = .{ .char = ch }, .mods = mods };
}
