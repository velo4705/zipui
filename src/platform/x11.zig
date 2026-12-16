//! Native X11 window backend, implemented directly against the X11 wire
//! protocol over the Unix socket. No libX11, no SDL, no GLFW, no GPU.
//!
//! The protocol pieces used here are the smallest useful subset:
//!   * connection setup and MIT-MAGIC-COOKIE-1 authentication,
//!   * CreateWindow / MapWindow / CreateGC / DestroyWindow,
//!   * InternAtom + ChangeProperty for the title and WM_DELETE_WINDOW,
//!   * GetKeyboardMapping to translate keycodes into keysyms,
//!   * PutImage (ZPixmap) for blitting the CPU framebuffer,
//!   * and the event packets we actually react to.
//!
//! Every request is a few words in a flat buffer; replies are matched by
//! sequence number. The socket is waited on with `poll`, so an idle window
//! consumes no CPU.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const geometry = @import("../geometry.zig");
const event_mod = @import("event.zig");

pub const Event = event_mod.Event;
pub const MouseButton = event_mod.MouseButton;
pub const Key = event_mod.Key;
pub const KeyEvent = event_mod.KeyEvent;
pub const Modifiers = event_mod.Modifiers;

const Allocator = std.mem.Allocator;

/// Largest request we build. The X server's own limit is advertised during
/// setup; this is a local cap that keeps PutImage chunks cache-friendly.
const request_capacity = 64 * 1024;
const write_buffer_capacity = 16 * 1024;
const event_queue_capacity = 128;
/// How long a synchronous CLIPBOARD paste waits for the owner to answer.
const clipboard_timeout_ms = 250;

pub const Options = struct {
    title: []const u8 = "ZiPUI",
    width: u32 = 800,
    height: u32 = 600,
    /// X display string, e.g. ":0" or "unix:0.0".
    display: []const u8,
    /// Overrides $XAUTHORITY.
    xauthority: ?[]const u8 = null,
    /// Used to locate ~/.Xauthority when `xauthority` is null.
    home: ?[]const u8 = null,
};

const Atoms = struct {
    wm_protocols: u32 = 0,
    wm_delete: u32 = 0,
    wm_name: u32 = 0,
    net_wm_name: u32 = 0,
    utf8_string: u32 = 0,
    string: u32 = 0,
    clipboard: u32 = 0,
    targets: u32 = 0,
    /// Property used for both incoming and outgoing selection transfers.
    selection: u32 = 0,
};

const DisplayInfo = struct {
    host: []const u8,
    number: u16,
    screen: u16,
};

fn parseDisplay(display: []const u8) !DisplayInfo {
    const colon = std.mem.indexOfScalar(u8, display, ':') orelse return error.InvalidDisplay;
    const host = display[0..colon];
    const rest = display[colon + 1 ..];
    var num_part = rest;
    var screen: u16 = 0;
    if (std.mem.indexOfScalar(u8, rest, '.')) |dot| {
        num_part = rest[0..dot];
        screen = try std.fmt.parseInt(u16, rest[dot + 1 ..], 10);
    }
    if (num_part.len == 0) return error.InvalidDisplay;
    return .{
        .host = host,
        .number = try std.fmt.parseInt(u16, num_part, 10),
        .screen = screen,
    };
}

fn be16(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .big);
}
fn le16(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .little);
}
fn le32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}

const Auth = struct {
    name: []const u8 = "",
    data: []const u8 = "",
};

/// Parses an Xauthority file and finds the cookie for `display_number`.
/// Entries are big-endian, length-prefixed, with no padding.
fn findAuth(file: []const u8, num_buf: []const u8) Auth {
    var result: Auth = .{};
    var off: usize = 0;
    while (off + 2 <= file.len) {
        const family = be16(file, off);
        off += 2;
        if (off + 2 > file.len) break;
        const addr_len = be16(file, off);
        off += 2;
        if (off + addr_len + 2 > file.len) break;
        off += addr_len;
        const num_len = be16(file, off);
        off += 2;
        if (off + num_len + 2 > file.len) break;
        const number = file[off..][0..num_len];
        off += num_len;
        const name_len = be16(file, off);
        off += 2;
        if (off + name_len + 2 > file.len) break;
        const name = file[off..][0..name_len];
        off += name_len;
        const data_len = be16(file, off);
        off += 2;
        if (off + data_len > file.len) break;
        const data = file[off..][0..data_len];
        off += data_len;

        if (std.mem.eql(u8, number, num_buf) and std.mem.eql(u8, name, "MIT-MAGIC-COOKIE-1")) {
            // Prefer a local-family entry, but accept a wildcard fallback.
            if (result.name.len == 0 or family == 256) {
                result = .{ .name = name, .data = data };
            }
        }
    }
    return result;
}

const Setup = struct {
    root: u32,
    root_visual: u32,
    root_depth: u8,
    id_base: u32,
    id_mask: u32,
    max_request_bytes: u32,
    image_msb_first: bool,
    red_mask: u32,
    green_mask: u32,
    blue_mask: u32,
    min_keycode: u8,
    max_keycode: u8,
};

fn parseSetup(data: []const u8) !Setup {
    if (data.len < 32) return error.MalformedSetup;
    const vendor_len = le16(data, 16);
    const formats = data[21];
    const roots = data[20];
    if (roots == 0) return error.MalformedSetup;

    const screen_off = 32 + std.mem.alignForward(usize, vendor_len, 4) + 8 * @as(usize, formats);
    if (screen_off + 40 > data.len) return error.MalformedSetup;

    const root_visual = le32(data, screen_off + 32);
    const root_depth = data[screen_off + 38];
    const depths_len = data[screen_off + 39];

    var masks: ?[3]u32 = null;
    var p = screen_off + 40;
    var d: usize = 0;
    while (d < depths_len) : (d += 1) {
        if (p + 8 > data.len) return error.MalformedSetup;
        const visuals_len = le16(data, p + 2);
        p += 8;
        var v: usize = 0;
        while (v < visuals_len) : (v += 1) {
            if (p + 24 > data.len) return error.MalformedSetup;
            if (le32(data, p) == root_visual) {
                masks = .{ le32(data, p + 8), le32(data, p + 12), le32(data, p + 16) };
            }
            p += 24;
        }
    }
    const m = masks orelse return error.MalformedSetup;

    return .{
        .root = le32(data, screen_off),
        .root_visual = root_visual,
        .root_depth = root_depth,
        .id_base = le32(data, 4),
        .id_mask = le32(data, 8),
        .max_request_bytes = @as(u32, le16(data, 18)) * 4,
        .image_msb_first = data[22] == 1,
        .red_mask = m[0],
        .green_mask = m[1],
        .blue_mask = m[2],
        .min_keycode = data[26],
        .max_keycode = data[27],
    };
}

fn channelShift(mask: u32) !u5 {
    if (mask == 0) return error.UnsupportedVisual;
    const shift: u5 = @intCast(@ctz(mask));
    if (@popCount(mask) != 8) return error.UnsupportedVisual;
    if ((mask >> shift) != 0xff) return error.UnsupportedVisual;
    return shift;
}

/// A mapped X11 window driven by a client-side framebuffer.
pub const Window = struct {
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    fd: posix.fd_t,

    width: u32,
    height: u32,
    root: u32,
    visual: u32,
    depth: u8,
    wid: u32,
    gc: u32,

    xid_base: u32,
    xid_mask: u32,
    xid_next: u32 = 1,
    seq: u16 = 0,

    red_shift: u5,
    green_shift: u5,
    blue_shift: u5,
    msb_first: bool,

    req_buf: []u8,
    req_len: usize = 0,
    wr_buf: []u8,
    writer: Io.net.Stream.Writer,

    keymap: [256]u32 = std.mem.zeroes([256]u32),
    atoms: Atoms = .{},

    /// Text we currently own on the CLIPBOARD selection, and how much of the
    /// allocation is live. Served to other clients on SelectionRequest.
    clipboard_text: []u8 = &.{},
    clipboard_len: usize = 0,
    owns_clipboard: bool = false,

    queue: [event_queue_capacity]Event = undefined,
    q_head: usize = 0,
    q_len: usize = 0,

    closed: bool = false,

    pub fn init(gpa: Allocator, io: Io, opts: Options) !Window {
        const info = try parseDisplay(opts.display);
        if (!(info.host.len == 0 or std.mem.eql(u8, info.host, "unix"))) {
            // TCP displays are a Phase 2 concern; local sockets cover desktops.
            return error.UnsupportedDisplay;
        }

        var path_buf: [108]u8 = undefined;
        const socket_path = try std.fmt.bufPrint(&path_buf, "/tmp/.X11-unix/X{d}", .{info.number});

        // --- authentication -------------------------------------------------
        var num_buf: [8]u8 = undefined;
        const num_str = try std.fmt.bufPrint(&num_buf, "{d}", .{info.number});

        var auth_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const auth_path: ?[]const u8 = if (opts.xauthority) |p|
            p
        else if (opts.home) |h|
            std.fmt.bufPrint(&auth_path_buf, "{s}/.Xauthority", .{h}) catch null
        else
            null;

        var auth_file: ?[]u8 = null;
        defer if (auth_file) |f| gpa.free(f);
        var auth: Auth = .{};
        if (auth_path) |p| {
            auth_file = Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(1 << 20)) catch null;
            if (auth_file) |file| auth = findAuth(file, num_str);
        }

        // --- connect + setup handshake --------------------------------------
        var unix_addr = try Io.net.UnixAddress.init(socket_path);
        const stream = try unix_addr.connect(io);
        errdefer stream.close(io);

        {
            var setup_req: [512]u8 = @splat(0);
            setup_req[0] = 'l'; // little-endian client
            std.mem.writeInt(u16, setup_req[2..4], 11, .little);
            std.mem.writeInt(u16, setup_req[4..6], 0, .little);
            std.mem.writeInt(u16, setup_req[6..8], @intCast(auth.name.len), .little);
            std.mem.writeInt(u16, setup_req[8..10], @intCast(auth.data.len), .little);
            var at: usize = 12;
            @memcpy(setup_req[at..][0..auth.name.len], auth.name);
            at += std.mem.alignForward(usize, auth.name.len, 4);
            @memcpy(setup_req[at..][0..auth.data.len], auth.data);
            at += std.mem.alignForward(usize, auth.data.len, 4);

            var tmp_wr: [1024]u8 = undefined;
            var tmp_writer = stream.writer(io, &tmp_wr);
            try tmp_writer.interface.writeAll(setup_req[0..at]);
            try tmp_writer.interface.flush();
        }

        var hdr: [8]u8 = undefined;
        try readExact(io, stream, &hdr);
        // The setup payload length is expressed in 4-byte units.
        const setup_len = @as(usize, le16(&hdr, 6)) * 4;
        const setup_data = try gpa.alloc(u8, setup_len);
        defer gpa.free(setup_data);
        try readExact(io, stream, setup_data);

        if (hdr[0] != 1) {
            const reason_len = hdr[1];
            if (reason_len > 0 and reason_len <= setup_data.len) {
                std.debug.print("zipui: X server refused connection: {s}\n", .{setup_data[0..reason_len]});
            }
            return error.XConnectionRefused;
        }
        const setup = try parseSetup(setup_data);

        const req_buf = try gpa.alloc(u8, @min(request_capacity, setup.max_request_bytes));
        errdefer gpa.free(req_buf);
        const wr_buf = try gpa.alloc(u8, write_buffer_capacity);
        errdefer gpa.free(wr_buf);

        var self: Window = .{
            .gpa = gpa,
            .io = io,
            .stream = stream,
            .fd = stream.socket.handle,
            .width = @max(1, opts.width),
            .height = @max(1, opts.height),
            .root = setup.root,
            .visual = setup.root_visual,
            .depth = setup.root_depth,
            .wid = 0,
            .gc = 0,
            .xid_base = setup.id_base,
            .xid_mask = setup.id_mask,
            .red_shift = try channelShift(setup.red_mask),
            .green_shift = try channelShift(setup.green_mask),
            .blue_shift = try channelShift(setup.blue_mask),
            .msb_first = setup.image_msb_first,
            .req_buf = req_buf,
            .wr_buf = wr_buf,
            .writer = undefined,
        };
        self.writer = self.stream.writer(io, self.wr_buf);

        try self.fetchKeyboardMapping(setup.min_keycode, setup.max_keycode);
        try self.createWindow(opts.title);
        try self.createGc();
        try self.mapWindow();
        return self;
    }

    pub fn deinit(self: *Window) void {
        if (!self.closed and self.wid != 0) {
            self.begin(4, 0); // DestroyWindow
            self.putU32(self.wid);
            self.finish() catch {};
            if (self.gc != 0) {
                self.begin(60, 0); // FreeGC
                self.putU32(self.gc);
                self.finish() catch {};
            }
            self.writer.interface.flush() catch {};
        }
        self.stream.close(self.io);
        self.gpa.free(self.req_buf);
        self.gpa.free(self.wr_buf);
        if (self.clipboard_text.len > 0) self.gpa.free(self.clipboard_text);
        self.* = undefined;
    }

    pub fn size(self: *const Window) geometry.Size {
        return .{ .width = self.width, .height = self.height };
    }

    // -- request building --------------------------------------------------

    fn xid(self: *Window) u32 {
        const id = self.xid_base | (self.xid_next & self.xid_mask);
        self.xid_next +%= 1;
        return id;
    }

    fn begin(self: *Window, opcode: u8, data: u8) void {
        self.req_len = 4;
        self.req_buf[0] = opcode;
        self.req_buf[1] = data;
    }

    fn putU8(self: *Window, v: u8) void {
        self.req_buf[self.req_len] = v;
        self.req_len += 1;
    }

    fn putU16(self: *Window, v: u16) void {
        std.mem.writeInt(u16, self.req_buf[self.req_len..][0..2], v, .little);
        self.req_len += 2;
    }

    fn putI16(self: *Window, v: i16) void {
        std.mem.writeInt(i16, self.req_buf[self.req_len..][0..2], v, .little);
        self.req_len += 2;
    }

    fn putU32(self: *Window, v: u32) void {
        std.mem.writeInt(u32, self.req_buf[self.req_len..][0..4], v, .little);
        self.req_len += 4;
    }

    fn putBytes(self: *Window, bytes: []const u8) void {
        @memcpy(self.req_buf[self.req_len..][0..bytes.len], bytes);
        self.req_len += bytes.len;
    }

    fn finish(self: *Window) !void {
        while (self.req_len % 4 != 0) {
            self.req_buf[self.req_len] = 0;
            self.req_len += 1;
        }
        std.debug.assert(self.req_len / 4 <= std.math.maxInt(u16));
        std.mem.writeInt(u16, self.req_buf[2..4], @intCast(self.req_len / 4), .little);
        try self.writer.interface.writeAll(self.req_buf[0..self.req_len]);
        self.seq +%= 1;
    }

    fn readExact(io: Io, stream: Io.net.Stream, buf: []u8) !void {
        var got: usize = 0;
        while (got < buf.len) {
            var iov = [_][]u8{buf[got..]};
            const result = try stream.readWithControl(io, &iov, &.{});
            if (result.data_len == 0) return error.ConnectionClosed;
            got += result.data_len;
        }
    }

    fn readPacket(self: *Window) ![32]u8 {
        var pkt: [32]u8 = undefined;
        try readExact(self.io, self.stream, &pkt);
        return pkt;
    }

    /// Waits for the reply matching the most recently sent request, queueing
    /// any events that arrive in the meantime.
    fn roundTrip(self: *Window) ![32]u8 {
        try self.writer.interface.flush();
        const want = self.seq;
        while (true) {
            const pkt = try self.readPacket();
            switch (pkt[0]) {
                1 => {
                    if (le16(&pkt, 2) == want) return pkt;
                },
                0 => {
                    std.debug.print("zipui: X error {d} on request {d} (major {d})\n", .{ pkt[1], le16(&pkt, 2), pkt[10] });
                },
                else => self.handlePacket(pkt),
            }
        }
    }

    fn internAtom(self: *Window, name: []const u8) !u32 {
        self.begin(16, 0); // InternAtom, only_if_exists = false
        self.putU16(@intCast(name.len));
        self.putU16(0);
        self.putBytes(name);
        try self.finish();
        const rep = try self.roundTrip();
        return le32(&rep, 8);
    }

    fn fetchKeyboardMapping(self: *Window, min_keycode: u8, max_keycode: u8) !void {
        const count: u8 = max_keycode - min_keycode + 1;
        self.begin(101, 0); // GetKeyboardMapping
        self.putU8(min_keycode);
        self.putU8(count);
        self.putU16(0);
        try self.finish();
        const rep = try self.roundTrip();
        const per: usize = rep[1];
        const extra_len = @as(usize, le32(&rep, 4)) * 4;
        if (extra_len > self.req_buf.len) return error.KeymapTooLarge;
        const payload = self.req_buf[0..extra_len];
        try readExact(self.io, self.stream, payload);
        if (per == 0) return;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const base = i * per * 4;
            if (base + 4 <= payload.len) {
                self.keymap[min_keycode + i] = le32(payload, base);
            }
        }
    }

    fn createWindow(self: *Window, title: []const u8) !void {
        self.wid = self.xid();
        const event_mask: u32 = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) |
            (1 << 4) | (1 << 5) | (1 << 6) | (1 << 15) | (1 << 17);
        self.begin(1, self.depth); // CreateWindow
        self.putU32(self.wid);
        self.putU32(self.root);
        self.putI16(0);
        self.putI16(0);
        self.putU16(@intCast(self.width));
        self.putU16(@intCast(self.height));
        self.putU16(0); // border width
        self.putU16(1); // InputOutput
        self.putU32(self.visual);
        self.putU32((1 << 1) | (1 << 11)); // background_pixel | event_mask
        self.putU32(0x000000); // background
        self.putU32(event_mask);
        try self.finish();

        self.atoms.wm_protocols = try self.internAtom("WM_PROTOCOLS");
        self.atoms.wm_delete = try self.internAtom("WM_DELETE_WINDOW");
        self.atoms.wm_name = try self.internAtom("WM_NAME");
        self.atoms.net_wm_name = try self.internAtom("_NET_WM_NAME");
        self.atoms.utf8_string = try self.internAtom("UTF8_STRING");
        self.atoms.string = try self.internAtom("STRING");
        self.atoms.clipboard = try self.internAtom("CLIPBOARD");
        self.atoms.targets = try self.internAtom("TARGETS");
        self.atoms.selection = try self.internAtom("_ZIPUI_SELECTION");

        try self.changeProperty8(self.atoms.wm_name, self.atoms.string, title);
        try self.changeProperty8(self.atoms.net_wm_name, self.atoms.utf8_string, title);
        try self.changeProperty32(self.atoms.wm_protocols, 4, &.{self.atoms.wm_delete}); // type ATOM
    }

    fn changeProperty8(self: *Window, property: u32, typ: u32, value: []const u8) !void {
        self.begin(18, 0); // ChangeProperty, replace
        self.putU32(self.wid);
        self.putU32(property);
        self.putU32(typ);
        self.putU8(8);
        self.putU8(0);
        self.putU16(0);
        self.putU32(@intCast(value.len));
        self.putBytes(value);
        try self.finish();
    }

    fn changeProperty32(self: *Window, property: u32, typ: u32, value: []const u32) !void {
        self.begin(18, 0);
        self.putU32(self.wid);
        self.putU32(property);
        self.putU32(typ);
        self.putU8(32);
        self.putU8(0);
        self.putU16(0);
        self.putU32(@intCast(value.len));
        for (value) |v| self.putU32(v);
        try self.finish();
    }

    fn createGc(self: *Window) !void {
        self.gc = self.xid();
        self.begin(55, 0); // CreateGC
        self.putU32(self.gc);
        self.putU32(self.wid);
        self.putU32(1 << 2); // foreground
        self.putU32(0x00ffffff);
        try self.finish();
    }

    fn mapWindow(self: *Window) !void {
        self.begin(8, 0); // MapWindow
        self.putU32(self.wid);
        try self.finish();
        try self.writer.interface.flush();
    }

    // -- clipboard (CLIPBOARD selection) ------------------------------------

    /// Stores `text` and takes ownership of the CLIPBOARD selection, so other
    /// clients can request it from us while we keep running.
    pub fn clipboardWrite(self: *Window, text: []const u8) void {
        if (self.clipboard_text.len < text.len) {
            const grown = self.gpa.alloc(u8, @max(text.len, 256)) catch return;
            if (self.clipboard_text.len > 0) self.gpa.free(self.clipboard_text);
            self.clipboard_text = grown;
        }
        @memcpy(self.clipboard_text[0..text.len], text);
        self.clipboard_len = text.len;

        self.begin(22, 0); // SetSelectionOwner
        self.putU32(self.wid);
        self.putU32(self.atoms.clipboard);
        self.putU32(0); // CurrentTime
        self.finish() catch return;
        self.writer.interface.flush() catch return;
        self.owns_clipboard = true;
    }

    /// Synchronously fetches the CLIPBOARD text into `buf` and returns the
    /// used slice (empty when there is no owner or the target is unsupported).
    /// Events that arrive meanwhile are queued for the normal loop, so a
    /// paste never drops input.
    pub fn clipboardRead(self: *Window, buf: []u8) []const u8 {
        if (buf.len == 0 or self.atoms.clipboard == 0) return "";
        self.begin(24, 0); // ConvertSelection
        self.putU32(self.wid); // requestor
        self.putU32(self.atoms.clipboard); // selection
        self.putU32(self.atoms.utf8_string); // target
        self.putU32(self.atoms.selection); // property
        self.putU32(0); // CurrentTime
        self.finish() catch return "";
        self.writer.interface.flush() catch return "";

        const start: u64 = @intCast(Io.Timestamp.now(self.io, .awake).nanoseconds);
        const deadline = start + clipboard_timeout_ms * std.time.ns_per_ms;
        while (true) {
            const now: u64 = @intCast(Io.Timestamp.now(self.io, .awake).nanoseconds);
            const remaining = deadline -| now;
            if (remaining == 0) return "";
            var fds = [_]posix.pollfd{.{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 }};
            const wait_ms: i32 = @intCast(@min(remaining / std.time.ns_per_ms + 1, @as(u64, std.math.maxInt(i32))));
            const n = posix.poll(&fds, wait_ms) catch return "";
            if (n == 0) continue;
            const pkt = self.readPacket() catch return "";
            if ((pkt[0] & 0x7f) == 31 and le32(&pkt, 8) == self.wid and le32(&pkt, 12) == self.atoms.clipboard) {
                const property = le32(&pkt, 20);
                if (property == 0) return "";
                return self.readProperty(property, buf);
            }
            self.handlePacket(pkt);
        }
    }

    /// GetProperty (delete = true) into `buf`.
    fn readProperty(self: *Window, property: u32, buf: []u8) []const u8 {
        self.begin(20, 1); // GetProperty, delete
        self.putU32(self.wid);
        self.putU32(property);
        self.putU32(0); // AnyPropertyType
        self.putU32(0); // long_offset
        self.putU32(@intCast((buf.len + 3) / 4)); // long_length
        self.finish() catch return "";
        const rep = self.roundTrip() catch return "";
        const format: usize = rep[1];
        const value_len = @as(usize, le32(&rep, 16));
        const total = switch (format) {
            8 => value_len,
            16 => value_len * 2,
            32 => value_len * 4,
            else => 0,
        };
        // The value is the reply's variable-length payload; the fixed 32-byte
        // header carries only its type and length.
        const reply_bytes = @as(usize, le32(&rep, 4)) * 4;
        const n = @min(@min(total, buf.len), reply_bytes);
        readExact(self.io, self.stream, buf[0..n]) catch return "";
        var rest = reply_bytes - n;
        var scratch: [256]u8 = undefined;
        while (rest > 0) {
            const chunk = @min(rest, scratch.len);
            readExact(self.io, self.stream, scratch[0..chunk]) catch return "";
            rest -= chunk;
        }
        return buf[0..n];
    }

    /// Serves a SelectionRequest for the CLIPBOARD we own.
    fn handleSelectionRequest(self: *Window, pkt: [32]u8) void {
        // Layout: time(4), owner(8), requestor(12), selection(16),
        // target(20), property(24).
        const time = le32(&pkt, 4);
        const requestor = le32(&pkt, 12);
        const selection = le32(&pkt, 16);
        const target = le32(&pkt, 20);
        const requested = le32(&pkt, 24);

        var reply_property = requested;
        if (selection != self.atoms.clipboard or requested == 0 or !self.owns_clipboard) {
            reply_property = 0;
        } else if (target == self.atoms.targets) {
            const targets = [_]u32{ self.atoms.utf8_string, self.atoms.string };
            self.changeProperty32On(requestor, requested, 4, &targets) catch {
                reply_property = 0;
            };
        } else if (target == self.atoms.utf8_string or target == self.atoms.string) {
            self.changeProperty8On(requestor, requested, target, self.clipboard_text[0..self.clipboard_len]) catch {
                reply_property = 0;
            };
        } else {
            reply_property = 0;
        }
        self.sendSelectionNotify(time, requestor, selection, target, reply_property);
    }

    fn changeProperty8On(self: *Window, target: u32, property: u32, typ: u32, value: []const u8) !void {
        const padded = std.mem.alignForward(usize, value.len, 4);
        if (24 + padded > self.req_buf.len) return error.SelectionTooLarge;
        self.begin(18, 0); // ChangeProperty, replace
        self.putU32(target);
        self.putU32(property);
        self.putU32(typ);
        self.putU8(8);
        self.putU8(0);
        self.putU16(0);
        self.putU32(@intCast(value.len));
        self.putBytes(value);
        try self.finish();
    }

    fn changeProperty32On(self: *Window, target: u32, property: u32, typ: u32, value: []const u32) !void {
        if (24 + value.len * 4 > self.req_buf.len) return error.SelectionTooLarge;
        self.begin(18, 0);
        self.putU32(target);
        self.putU32(property);
        self.putU32(typ);
        self.putU8(32);
        self.putU8(0);
        self.putU16(0);
        self.putU32(@intCast(value.len));
        for (value) |v| self.putU32(v);
        try self.finish();
    }

    fn sendSelectionNotify(self: *Window, time: u32, requestor: u32, selection: u32, target: u32, property: u32) void {
        self.begin(25, 0); // SendEvent, propagate = false
        self.putU32(requestor);
        self.putU32(0); // event mask (unused without propagation)
        self.putU8(31); // SelectionNotify
        self.putU8(0);
        self.putU16(0); // sequence
        self.putU32(time);
        self.putU32(requestor);
        self.putU32(selection);
        self.putU32(target);
        self.putU32(property);
        self.putU32(0); // pad
        self.putU32(0);
        self.finish() catch return;
        self.writer.interface.flush() catch return;
    }

    // -- event handling ----------------------------------------------------

    fn enqueue(self: *Window, ev: Event) void {
        if (self.q_len == self.queue.len) {
            // Drop the oldest; damage events are re-derived on the next expose.
            self.q_head = (self.q_head + 1) % self.queue.len;
            self.q_len -= 1;
        }
        const idx = (self.q_head + self.q_len) % self.queue.len;
        self.queue[idx] = ev;
        self.q_len += 1;
    }

    fn pop(self: *Window) ?Event {
        if (self.q_len == 0) return null;
        const ev = self.queue[self.q_head];
        self.q_head = (self.q_head + 1) % self.queue.len;
        self.q_len -= 1;
        return ev;
    }

    fn translateKey(keysym: u32) Key {
        return switch (keysym) {
            0xFF1B => .escape,
            0xFF0D, 0xFF8D => .enter,
            0x20 => .space,
            0xFF09 => .tab,
            0xFF08 => .backspace,
            0xFF51 => .left,
            0xFF53 => .right,
            0xFF52 => .up,
            0xFF54 => .down,
            else => if (keysym >= 0x20 and keysym <= 0x7e)
                .{ .char = @intCast(keysym) }
            else
                .{ .unknown = keysym },
        };
    }

    fn handlePacket(self: *Window, pkt: [32]u8) void {
        const code = pkt[0] & 0x7f;
        switch (code) {
            0 => std.debug.print("zipui: X error {d} (major {d})\n", .{ pkt[1], pkt[10] }),
            2, 3 => {
                const keysym = self.keymap[pkt[1]];
                const state = le16(&pkt, 28);
                const kev = KeyEvent{
                    .key = translateKey(keysym),
                    .mods = .{
                        .shift = state & (1 << 0) != 0,
                        .ctrl = state & (1 << 2) != 0,
                        .alt = state & (1 << 3) != 0,
                    },
                };
                self.enqueue(if (code == 2) .{ .key_down = kev } else .{ .key_up = kev });
            },
            4, 5 => {
                if (pkt[1] >= 4 and pkt[1] <= 7) {
                    const dir: f32 = if (pkt[1] == 4 or pkt[1] == 6) -1 else 1;
                    self.enqueue(.{ .scroll = .{
                        .x = if (pkt[1] >= 6) dir else 0,
                        .y = if (pkt[1] <= 5) dir else 0,
                    } });
                    return;
                }
                const button: MouseButton = switch (pkt[1]) {
                    1 => .left,
                    2 => .middle,
                    3 => .right,
                    else => return,
                };
                const pos = geometry.Vec2{
                    .x = @floatFromInt(le16(&pkt, 24)),
                    .y = @floatFromInt(le16(&pkt, 26)),
                };
                self.enqueue(if (code == 4)
                    .{ .mouse_down = .{ .pos = pos, .button = button } }
                else
                    .{ .mouse_up = .{ .pos = pos, .button = button } });
            },
            6 => {
                // MotionNotify: event_x/event_y live after root_x/root_y.
                self.enqueue(.{ .mouse_move = .{
                    .x = @floatFromInt(le16(&pkt, 24)),
                    .y = @floatFromInt(le16(&pkt, 26)),
                } });
            },
            7 => {
                self.enqueue(.{ .mouse_move = .{
                    .x = @floatFromInt(le16(&pkt, 24)),
                    .y = @floatFromInt(le16(&pkt, 26)),
                } });
            },
            8 => self.enqueue(.mouse_leave),
            12 => {
                if (le32(&pkt, 4) == self.wid) {
                    self.enqueue(.{ .expose = .{
                        .x = le16(&pkt, 8),
                        .y = le16(&pkt, 10),
                        .w = le16(&pkt, 12),
                        .h = le16(&pkt, 14),
                    } });
                }
            },
            17 => {
                if (le32(&pkt, 4) == self.wid) {
                    self.closed = true;
                    self.enqueue(.close);
                }
            },
            22 => {
                if (le32(&pkt, 4) == self.wid) {
                    const w: u32 = le16(&pkt, 20);
                    const h: u32 = le16(&pkt, 22);
                    if (w != self.width or h != self.height) {
                        self.width = @max(1, w);
                        self.height = @max(1, h);
                        self.enqueue(.{ .resize = self.size() });
                    }
                }
            },
            29 => {
                // SelectionClear: another client took the CLIPBOARD.
                // Layout: time(4), owner(8), selection(12).
                if (le32(&pkt, 12) == self.atoms.clipboard) self.owns_clipboard = false;
            },
            30 => self.handleSelectionRequest(pkt),
            31 => {}, // SelectionNotify is consumed by clipboardRead's loop.
            33 => {
                if (le32(&pkt, 8) == self.atoms.wm_protocols and le32(&pkt, 12) == self.atoms.wm_delete) {
                    self.enqueue(.close);
                }
            },
            else => {},
        }
    }

    /// Blocks until at least one event is available.
    pub fn nextEvent(self: *Window) ?Event {
        return self.nextEventTimeout(-1);
    }

    /// Waits up to `timeout_ms` (negative blocks forever). Returns null when
    /// the timeout expires first, which the app loop uses to tick animations.
    pub fn nextEventTimeout(self: *Window, timeout_ms: i32) ?Event {
        if (self.pop()) |ev| return ev;
        if (self.closed) return .close;
        while (true) {
            var fds = [_]posix.pollfd{.{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 }};
            const n = posix.poll(&fds, timeout_ms) catch return null;
            if (n == 0) return null;
            const pkt = self.readPacket() catch return null;
            self.handlePacket(pkt);
            if (self.pop()) |ev| return ev;
        }
    }

    /// Non-blocking variant used to drain a burst of events before a frame.
    pub fn pollEvent(self: *Window) ?Event {
        if (self.pop()) |ev| return ev;
        var fds = [_]posix.pollfd{.{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 }};
        const n = posix.poll(&fds, 0) catch return null;
        if (n == 0) return null;
        const pkt = self.readPacket() catch return null;
        self.handlePacket(pkt);
        return self.pop();
    }

    // -- presenting --------------------------------------------------------

    inline fn convertPixel(self: *const Window, p: u32) u32 {
        const r = (p >> 16) & 0xff;
        const g = (p >> 8) & 0xff;
        const b = p & 0xff;
        return (r << self.red_shift) | (g << self.green_shift) | (b << self.blue_shift);
    }

    fn putPixelBytes(self: *Window, v: u32) void {
        if (self.msb_first) {
            self.req_buf[self.req_len + 0] = @intCast((v >> 24) & 0xff);
            self.req_buf[self.req_len + 1] = @intCast((v >> 16) & 0xff);
            self.req_buf[self.req_len + 2] = @intCast((v >> 8) & 0xff);
            self.req_buf[self.req_len + 3] = @intCast(v & 0xff);
        } else {
            std.mem.writeInt(u32, self.req_buf[self.req_len..][0..4], v, .little);
        }
        self.req_len += 4;
    }

    /// Uploads damaged regions of an `0xAARRGGBB` framebuffer to the window.
    /// Rows are chunked so a request never exceeds `req_buf`.
    pub fn present(self: *Window, pixels: []const u32, stride: u32, regions: []const geometry.PixelRect) !void {
        if (regions.len == 0) return;
        const bounds = geometry.PixelRect{ .x = 0, .y = 0, .w = @intCast(self.width), .h = @intCast(self.height) };

        for (regions) |region| {
            const r = region.intersect(bounds);
            if (r.isEmpty()) continue;
            const row_bytes = @as(usize, @intCast(r.w)) * 4;
            const header_bytes = 24;
            if (row_bytes + header_bytes > self.req_buf.len) return error.SurfaceTooWide;
            const max_rows = @max(1, (self.req_buf.len - header_bytes) / row_bytes);

            var y = r.y;
            while (y < r.bottom()) : (y += @intCast(max_rows)) {
                const rows: u32 = @intCast(@min(@as(i32, @intCast(max_rows)), r.bottom() - y));
                self.begin(72, 2); // PutImage, ZPixmap
                self.putU32(self.wid);
                self.putU32(self.gc);
                self.putU16(@intCast(r.w));
                self.putU16(@intCast(rows));
                self.putI16(@intCast(r.x));
                self.putI16(@intCast(y));
                self.putU8(0); // left pad
                self.putU8(self.depth);
                self.putU16(0); // pad

                var row = y;
                const end = y + @as(i32, @intCast(rows));
                while (row < end) : (row += 1) {
                    const start = @as(usize, @intCast(row)) * stride + @as(usize, @intCast(r.x));
                    for (pixels[start..][0..@intCast(r.w)]) |p| {
                        self.putPixelBytes(self.convertPixel(p));
                    }
                }
                try self.finish();
            }
        }
        try self.writer.interface.flush();
    }
};

// ---------------------------------------------------------------------------
// Tests (pure parsing helpers; no X server needed)
// ---------------------------------------------------------------------------

test "parse DISPLAY strings" {
    const a = try parseDisplay(":0");
    try std.testing.expectEqualStrings("", a.host);
    try std.testing.expectEqual(@as(u16, 0), a.number);
    try std.testing.expectEqual(@as(u16, 0), a.screen);

    const b = try parseDisplay("unix:3.1");
    try std.testing.expectEqualStrings("unix", b.host);
    try std.testing.expectEqual(@as(u16, 3), b.number);
    try std.testing.expectEqual(@as(u16, 1), b.screen);

    const c = try parseDisplay("localhost:10");
    try std.testing.expectEqualStrings("localhost", c.host);
    try std.testing.expectEqual(@as(u16, 10), c.number);
    try std.testing.expectEqual(@as(u16, 0), c.screen);

    try std.testing.expectError(error.InvalidDisplay, parseDisplay("nonsense"));
}

test "findAuth matches display number and cookie name" {
    // family(2) addrlen(2) addr numlen(2) num namelen(2) name datalen(2) data
    const file = [_]u8{
        0x01, 0x00, 0x00, 0x05, 'n', 'i', 'x', 'o', 's',  0x00, 0x01, '0',
        0x00, 0x12, 'M',  'I',  'T', '-', 'M', 'A', 'G',  'I',  'C',  '-',
        'C',  'O',  'O',  'K',  'I', 'E', '-', '1', 0x00, 0x04, 0xde, 0xad,
        0xbe, 0xef,
    };
    const a = findAuth(&file, "0");
    try std.testing.expectEqualStrings("MIT-MAGIC-COOKIE-1", a.name);
    try std.testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe, 0xef }, a.data);
    const b = findAuth(&file, "1");
    try std.testing.expectEqual(@as(usize, 0), b.name.len);
}

test "channelShift validates 8-bit contiguous masks" {
    try std.testing.expectEqual(@as(u5, 16), try channelShift(0x00ff0000));
    try std.testing.expectEqual(@as(u5, 8), try channelShift(0x0000ff00));
    try std.testing.expectEqual(@as(u5, 0), try channelShift(0x000000ff));
    try std.testing.expectError(error.UnsupportedVisual, channelShift(0x0000f800));
    try std.testing.expectError(error.UnsupportedVisual, channelShift(0));
}
