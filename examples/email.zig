//! Modern email client built with ZiPUI.
//!
//! Three panes (folders, message list, reading pane) with search, keyboard
//! navigation, unread state and a compose modal. Drawn entirely with the
//! public immediate-mode API: layout scopes, scroll viewports, wrapped text,
//! overlays via frameAt and input gating.
//!
//! Run:        zig build run-mail
//! Screenshot: ZIPUI_HEADLESS=1 ZIPUI_DUMP=/tmp/mail.ppm zig build run-mail

const std = @import("std");
const zipui = @import("zipui");

const search_id: u64 = 0x5ea4c5;

const Folder = enum { inbox, starred, sent, drafts, archive, trash };

const folder_names = [_][]const u8{ "Inbox", "Starred", "Sent", "Drafts", "Archive", "Trash" };

const Email = struct {
    sender: []const u8,
    address: []const u8,
    subject: []const u8,
    preview: []const u8,
    body: []const u8,
    time: []const u8,
    folder: Folder,
    unread: bool = false,
    starred: bool = false,
};

const emails = [_]Email{
    .{ .sender = "Maya Chen", .address = "maya@northwind.studio", .subject = "Re: Q1 design review", .preview = "The new onboarding flow looks great. Two notes before we ship it...", .body = "Hi Nix,\n\nThe new onboarding flow looks great. Two notes before we ship it:\n\n1. The empty state needs a real illustration, not just text.\n2. Can we shorten the copy on the second step? It wraps at 1024.\n\nI attached the updated spec in the shared drive. If you can turn these around by Thursday we stay on schedule.\n\nThanks,\nMaya", .time = "09:42", .folder = .inbox, .unread = true, .starred = true },
    .{ .sender = "GitHub", .address = "noreply@github.com", .subject = "[zipui] PR #128: Wayland backend", .preview = "lumen merged 3 commits into main from wayland-backend...", .body = "lumen merged 3 commits into main from wayland-backend.\n\n- wl_shm double buffering\n- xdg-shell configure handling\n- keyboard and pointer input\n\nView the pull request on GitHub.", .time = "09:15", .folder = .inbox, .unread = true },
    .{ .sender = "Lena Ortiz", .address = "lena@ferrous.io", .subject = "Lunch on Friday?", .preview = "There is a new ramen place near the office. Noon work for you?", .body = "Hey!\n\nThere is a new ramen place near the office. Noon work for you? I can book a table for four if the team wants to come.\n\nLena", .time = "08:58", .folder = .inbox, .unread = true },
    .{ .sender = "Stripe", .address = "receipts@stripe.com", .subject = "Your December invoice", .preview = "Invoice #4821 for $49.00 has been paid. Thanks for being a customer.", .body = "Invoice #4821 for $49.00 has been paid.\n\nYou can download the PDF from the billing dashboard. Nothing else is needed from you.\n\nThanks for being a customer.", .time = "08:20", .folder = .inbox },
    .{ .sender = "Dev Weekly", .address = "digest@devweekly.dev", .subject = "Issue 312: SIMD rasterizers, Zig 0.17, and more", .preview = "This week: writing a software rasterizer that keeps up with...", .body = "This week in Issue 312:\n\n- Writing a software rasterizer that keeps up with a 120 Hz display\n- Zig 0.17: what changed in std.Io\n- Five small UI libraries worth a look\n\nRead online or unsubscribe from the footer.", .time = "07:44", .folder = .inbox },
    .{ .sender = "Tom Nakamura", .address = "tom@nakamura.dev", .subject = "Font atlas question", .preview = "How are you packing 16/32/48 px into one atlas? Are you using...", .body = "Hi Nix,\n\nHow are you packing 16/32/48 px into one atlas? Are you using a shelf packer or something custom? We are fighting with this in our own toolkit and the subpixel coverage is a mess.\n\nTom", .time = "Yesterday", .folder = .inbox, .unread = true },
    .{ .sender = "NixOS", .address = "security@nixos.org", .subject = "Security advisory: 24.11 updates", .preview = "Three packages received security updates this week. No action...", .body = "Three packages received security updates this week. No action is required if you follow the stable channel.\n\nFull details are on the security tracker.", .time = "Yesterday", .folder = .inbox },
    .{ .sender = "Priya Raman", .address = "priya@raman.co", .subject = "Contractor paperwork", .preview = "Signed copy attached. Let me know if the bank details are...", .body = "Hi,\n\nSigned copy attached. Let me know if the bank details are correct this time, we had a typo on the last invoice.\n\nPriya", .time = "Yesterday", .folder = .inbox, .starred = true },
    .{ .sender = "Cloud Provider", .address = "billing@cloud.example", .subject = "Your usage report", .preview = "142 compute hours, 18 GB storage, $86.20 this month...", .body = "Your usage for this month:\n\n142 compute hours\n18 GB storage\n$86.20 total\n\nManage your plan in the console.", .time = "Tue", .folder = .inbox },
    .{ .sender = "Ana Silva", .address = "ana@silva.pt", .subject = "Photos from Lisbon", .preview = "Finally sorted the good ones. The tram shot is my favorite...", .body = "Finally sorted the good ones. The tram shot is my favorite. There are 60 or so in the album, all full resolution.\n\nAna", .time = "Tue", .folder = .inbox },
    .{ .sender = "Zig Community", .address = "hello@ziglang.org", .subject = "Call for proposals: Zig Days", .preview = "Talk submissions are open until January 15. We would love to...", .body = "Talk submissions are open until January 15. We would love to see something about software rendering or desktop UI in Zig.\n\nSubmit through the conference site.", .time = "Mon", .folder = .inbox },
    .{ .sender = "Sam Okafor", .address = "sam@okafor.xyz", .subject = "Re: Re: build server", .preview = "Bumped the runners to 16 cores. The long test suite is under...", .body = "Bumped the runners to 16 cores. The long test suite is under four minutes now, so we can afford to run it on every push.\n\nSam", .time = "Mon", .folder = .inbox },
    .{ .sender = "Dr. Patel", .address = "front.desk@clinic.example", .subject = "Appointment reminder", .preview = "This is a reminder for your check-up on Monday at 10:30...", .body = "This is a reminder for your check-up on Monday at 10:30. Reply CANCEL if you cannot make it.", .time = "Sun", .folder = .inbox },
    .{ .sender = "Nix", .address = "nix@localhost", .subject = "Re: Q1 design review", .preview = "Good notes, I'll fix the empty state and trim the copy...", .body = "Good notes, I'll fix the empty state and trim the copy. Expect a new build Thursday morning.", .time = "09:50", .folder = .sent },
    .{ .sender = "Nix", .address = "nix@localhost", .subject = "Draft: release notes 0.2", .preview = "New: Wayland backend, scroll viewports, semantic tree...", .body = "New: Wayland backend, scroll viewports, semantic tree. Fixes: ...", .time = "08:10", .folder = .drafts },
    .{ .sender = "Maya Chen", .address = "maya@northwind.studio", .subject = "Old thread about the palette", .preview = "Archiving this one, the new palette landed...", .body = "Archiving this one, the new palette landed and everyone is happy with it.", .time = "Nov 12", .folder = .archive },
};

const max_list = 64;

const State = struct {
    folder: Folder = .inbox,
    selected: usize = 0,
    search: [64]u8 = undefined,
    search_len: usize = 0,
    filtered: [max_list]u32 = undefined,
    filtered_len: usize = 0,
    scroll: f32 = 0,
    composing: bool = false,
    to: [64]u8 = undefined,
    to_len: usize = 0,
    subject: [64]u8 = undefined,
    subject_len: usize = 0,
    message: [256]u8 = undefined,
    message_len: usize = 0,
    reply: [256]u8 = undefined,
    reply_len: usize = 0,

    fn init(self: *State) void {
        self.refilter();
    }

    fn refilter(self: *State) void {
        const needle = self.search[0..self.search_len];
        var n: usize = 0;
        for (emails, 0..) |mail, i| {
            if (self.folder == .starred) {
                if (!mail.starred) continue;
            } else if (mail.folder != self.folder) continue;
            if (!matches(mail, needle)) continue;
            self.filtered[n] = @intCast(i);
            n += 1;
        }
        self.filtered_len = n;
        self.selected = if (n == 0) 0 else @min(self.selected, n - 1);
        self.scroll = 0;
    }

    fn current(self: *const State) ?Email {
        if (self.filtered_len == 0) return null;
        return emails[self.filtered[@min(self.selected, self.filtered_len - 1)]];
    }
};

fn matches(mail: Email, needle: []const u8) bool {
    if (needle.len == 0) return true;
    return containsIgnoreCase(mail.sender, needle) or
        containsIgnoreCase(mail.subject, needle) or
        containsIgnoreCase(mail.preview, needle);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn folderCount(folder: Folder) usize {
    var n: usize = 0;
    for (emails) |mail| {
        const in_folder = if (folder == .starred) mail.starred else mail.folder == folder;
        if (in_folder and mail.unread) n += 1;
    }
    return n;
}

const avatar_colors = [_]zipui.Color{
    zipui.Color.hex(0x7C8CF8),
    zipui.Color.hex(0x4ADE80),
    zipui.Color.hex(0xFBBF24),
    zipui.Color.hex(0xFB7185),
    zipui.Color.hex(0x38BDF8),
    zipui.Color.hex(0xC084FC),
};

fn avatarColor(name: []const u8) zipui.Color {
    return avatar_colors[std.hash.Wyhash.hash(0xa11, name) % avatar_colors.len];
}

fn initials(name: []const u8) [2]u8 {
    var out = [2]u8{ ' ', ' ' };
    var n: usize = 0;
    var word = true;
    for (name) |c| {
        if (word and std.ascii.isAlphabetic(c) and n < 2) {
            out[n] = std.ascii.toUpper(c);
            n += 1;
            word = false;
        } else if (c == ' ') {
            word = true;
        }
    }
    return out;
}

// ---------------------------------------------------------------------------
// Drawing
// ---------------------------------------------------------------------------

fn draw(ui: *zipui.Context, state: *State) void {
    const t = ui.theme;
    const vp = ui.viewport();
    ui.linearGradient(vp, zipui.Color.lerp(t.background, t.accent, 0.03), t.background);

    handleKeys(ui, state);
    // Seeded every frame so the first compose frame fades in from zero.
    const compose_t = ui.animateWith(0xc0de, if (state.composing) 1 else 0, 120, .out_cubic);

    const top_h: f32 = 58;
    drawTopBar(ui, state, top_h);

    const body_h = vp.h - top_h;
    const sidebar_w: f32 = if (vp.w >= 980) 208 else 0;
    const list_w: f32 = if (vp.w >= 760) 360 else @min(360, vp.w * 0.5);

    {
        const body = ui.row(.{ .height = body_h, .padding = .all(0), .gap = 0 });
        defer body.end();
        if (sidebar_w > 0) drawSidebar(ui, state, sidebar_w, body_h);
        drawList(ui, state, list_w, body_h);
        drawReading(ui, state, ui.availableWidth(), body_h);
    }

    // Overlays last, with the page underneath locked out of input.
    if (state.composing) {
        ui.input_locked = true;
        drawCompose(ui, state, compose_t);
    }
}

fn handleKeys(ui: *zipui.Context, state: *State) void {
    const overlay = state.composing;
    for (ui.input.keys()) |kev| {
        if (kev.mods.ctrl) {
            switch (kev.key) {
                .char => |c| if (c == 'f' and !overlay) {
                    ui.focused_id = search_id;
                    continue;
                },
                else => {},
            }
        }
        switch (kev.key) {
            .escape => {
                if (state.composing) {
                    state.composing = false;
                } else if (ui.focused_id != null) {
                    ui.focused_id = null;
                }
            },
            .down => if (!overlay) {
                if (state.filtered_len > 0) state.selected = @min(state.selected + 1, state.filtered_len - 1);
            },
            .up => if (!overlay) {
                state.selected -|= 1;
            },
            .enter => if (!overlay and ui.focused_id == search_id) {
                ui.focused_id = null;
            },
            else => {},
        }
    }
}

fn drawTopBar(ui: *zipui.Context, state: *State, height: f32) void {
    const t = ui.theme;
    const bar = ui.row(.{
        .height = height,
        .padding = .symmetric(18, 12),
        .gap = 12,
        .cross_align = .center,
        .background = t.surface,
    });
    defer bar.end();

    const logo = ui.allocate(28, 28);
    ui.roundedRect(logo, 8, t.accent, null);
    ui.textCentered(logo, "Z", .{ .color = t.background });
    _ = ui.text("ZiP Mail", .{ .color = t.text, .id = 1 });
    _ = ui.badge(ui.format("{d} unread", .{folderCount(.inbox)}), .{ .id = 2 });

    _ = ui.spacerTo(240 + 12 + 120 + 18);
    const search = ui.textInput(.{
        .id = search_id,
        .buffer = &state.search,
        .length = &state.search_len,
        .placeholder = "Search mail",
        .width = 240,
        .height = 32,
    });
    if (search.changed) state.refilter();

    if (ui.button("Compose", .{ .id = 3, .variant = .primary, .min_width = 120, .padding = .symmetric(14, 6) }).clicked) {
        state.composing = true;
        state.to_len = 0;
        state.subject_len = 0;
        state.message_len = 0;
        ui.focused_id = null;
    }
}

fn drawSidebar(ui: *zipui.Context, state: *State, width: f32, height: f32) void {
    const t = ui.theme;
    const col = ui.column(.{
        .width = width,
        .height = height,
        .padding = .all(14),
        .gap = 3,
        .background = t.sidebar,
    });
    defer col.end();

    _ = ui.text("FOLDERS", .{ .color = t.text_muted, .id = 10 });
    _ = ui.spacer(null, 4);
    for (folder_names, 0..) |name, i| {
        const folder: Folder = @fromBackingInt(@intCast(i));
        const active = state.folder == folder;
        const unread = folderCount(folder);
        const rect = ui.allocate(null, 32);
        if (active) {
            ui.roundedRect(rect, 8, t.accent.withAlpha(30), null);
            ui.fill(.{ .x = rect.x, .y = rect.y + 8, .w = 3, .h = 16 }, t.accent);
        } else if (rect.contains(ui.input.mouse) and !ui.input_locked) {
            ui.roundedRect(rect, 8, t.surface_hover, null);
        }
        ui.textAt(.{ .x = rect.x + 14, .y = rect.y + 7 }, name, .{
            .color = if (active) t.text else t.text_muted,
        });
        if (unread > 0) {
            const label = ui.format("{d}", .{unread});
            ui.textAt(.{ .x = rect.right() - 12 - ui.measureText(label, 1).x, .y = rect.y + 7 }, label, .{ .color = t.accent });
        }
        if (rect.contains(ui.input.mouse) and ui.input.pressed and !ui.input_locked and ui.claimClick()) {
            state.folder = folder;
            state.selected = 0;
            state.refilter();
        }
    }

    _ = ui.spacerTo(80);
    _ = ui.separator();
    _ = ui.spacer(null, 10);
    {
        const account = ui.row(.{ .height = 40, .gap = 8, .cross_align = .center });
        defer account.end();
        avatar(ui, ui.allocate(32, 32), "Nix", t.accent);
        const who = ui.column(.{ .gap = 0, .height = 36 });
        defer who.end();
        _ = ui.text("nix@localhost", .{ .color = t.text, .id = 20 });
        _ = ui.text("Free plan", .{ .color = t.text_muted, .id = 21 });
    }
}

const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";

fn avatar(ui: *zipui.Context, rect: zipui.Rect, name: []const u8, color: zipui.Color) void {
    ui.roundedRect(rect, rect.h / 2, color.withAlpha(45), null);
    const chars = initials(name);
    // Slice the static alphabet instead of a stack buffer: draw commands are
    // replayed after this function returns.
    var label: [2][]const u8 = undefined;
    var n: usize = 0;
    for (chars) |c| {
        if (c < 'A' or c > 'Z') continue;
        label[n] = alphabet[c - 'A' ..][0..1];
        n += 1;
    }
    if (n == 0) return;
    const joined = if (n == 2) ui.format("{s}{s}", .{ label[0], label[1] }) else label[0];
    const m = ui.measureText(joined, 1);
    ui.textAt(.{ .x = rect.x + (rect.w - m.x) / 2, .y = rect.y + (rect.h - m.y) / 2 }, joined, .{ .color = color });
}

fn drawList(ui: *zipui.Context, state: *State, width: f32, height: f32) void {
    const t = ui.theme;
    const col = ui.column(.{
        .width = width,
        .height = height,
        .padding = .{ .left = 0, .right = 1, .top = 0, .bottom = 0 },
        .gap = 0,
        .background = t.surface,
    });
    defer col.end();

    {
        const header = ui.row(.{
            .height = 44,
            .padding = .symmetric(16, 10),
            .gap = 8,
            .cross_align = .center,
        });
        defer header.end();
        _ = ui.text(folder_names[@backingInt(state.folder)], .{ .scale = 2, .color = t.text, .id = 30 });
        const count_label = ui.format("{d} messages", .{state.filtered_len});
        _ = ui.spacerTo(ui.measureText(count_label, 1).x);
        _ = ui.text(count_label, .{ .color = t.text_muted, .id = 31 });
    }
    _ = ui.separator();

    const row_h: f32 = 88;
    if (state.filtered_len == 0) {
        _ = ui.spacer(null, 30);
        _ = ui.text("No messages here.", .{ .color = t.text_muted, .id = 32 });
        return;
    }

    const area = ui.beginScroll(.{ .id = 0x1157, .height = ui.availableHeight() });
    defer area.end();
    var i: usize = 0;
    while (i < state.filtered_len) : (i += 1) {
        const mail = emails[state.filtered[i]];
        const row = ui.allocate(null, row_h);
        const selected = i == state.selected;
        const hovered = !ui.input_locked and row.contains(ui.input.mouse);
        if (selected) {
            ui.fill(row, t.accent.withAlpha(26));
            ui.fill(.{ .x = row.x, .y = row.y, .w = 2, .h = row.h }, t.accent);
        } else if (hovered) {
            ui.fill(row, t.surface_hover);
        }

        const av = zipui.Rect{ .x = row.x + 14, .y = row.y + 14, .w = 34, .h = 34 };
        avatar(ui, av, mail.sender, avatarColor(mail.sender));

        ui.textAt(.{ .x = row.x + 58, .y = row.y + 12 }, mail.sender, .{
            .color = if (mail.unread) t.text else t.text_muted,
        });
        ui.textAt(.{ .x = row.right() - 16 - ui.measureText(mail.time, 1).x, .y = row.y + 12 }, mail.time, .{ .color = t.text_muted });

        ui.pushClip(.{ .x = row.x + 58, .y = row.y + 32, .w = row.w - 74, .h = 18 });
        ui.textAt(.{ .x = row.x + 58, .y = row.y + 32 }, mail.subject, .{ .color = if (mail.unread) t.text else t.text_muted });
        ui.popClip();

        ui.pushClip(.{ .x = row.x + 58, .y = row.y + 52, .w = row.w - 74, .h = 18 });
        ui.textAt(.{ .x = row.x + 58, .y = row.y + 52 }, mail.preview, .{ .color = t.text_muted });
        ui.popClip();

        if (mail.starred) {
            ui.textAt(.{ .x = row.right() - 16 - 8, .y = row.y + 48 }, "*", .{ .color = t.warning });
        }
        if (mail.unread) {
            ui.roundedRect(.{ .x = row.x + 8, .y = row.y + 38, .w = 5, .h = 5 }, 2.5, t.accent, null);
        }

        ui.fill(.{ .x = row.x + 58, .y = row.bottom() - 1, .w = row.w - 74, .h = 1 }, t.border.withAlpha(70));

        if (hovered and ui.input.pressed and ui.claimClick()) {
            state.selected = i;
        }
    }
}

fn drawReading(ui: *zipui.Context, state: *State, width: f32, height: f32) void {
    const t = ui.theme;
    const col = ui.column(.{
        .width = width,
        .height = height,
        .padding = .all(22),
        .gap = 10,
    });
    defer col.end();

    const mail = state.current() orelse {
        _ = ui.text("Select a message", .{ .color = t.text_muted, .id = 40 });
        return;
    };

    // Action row.
    {
        const actions = ui.row(.{ .height = 30, .gap = 6, .cross_align = .center });
        defer actions.end();
        _ = ui.button("Reply", .{ .id = 41, .variant = .secondary, .padding = .symmetric(10, 4) });
        _ = ui.button("Forward", .{ .id = 42, .variant = .ghost, .padding = .symmetric(10, 4) });
        _ = ui.button("Archive", .{ .id = 43, .variant = .ghost, .padding = .symmetric(10, 4) });
        _ = ui.button("Delete", .{ .id = 44, .variant = .danger, .padding = .symmetric(10, 4) });
        if (mail.starred) {
            _ = ui.spacerTo(ui.measureText("Starred", 1).x + 14);
            _ = ui.badge("Starred", .{ .id = 45, .text_color = t.warning, .fill = t.warning.withAlpha(25) });
        }
    }

    _ = ui.separator();
    _ = ui.spacer(null, 6);

    _ = ui.text(mail.subject, .{ .scale = 2, .color = t.text, .id = 46 });
    _ = ui.spacer(null, 6);

    {
        const sender = ui.row(.{ .height = 44, .gap = 10, .cross_align = .center });
        defer sender.end();
        avatar(ui, ui.allocate(36, 36), mail.sender, avatarColor(mail.sender));
        const who = ui.column(.{ .gap = 1, .height = 40 });
        defer who.end();
        _ = ui.textFmt("{s}  <{s}>", .{ mail.sender, mail.address }, .{ .color = t.text, .id = 47 });
        _ = ui.textFmt("to me  |  {s}", .{mail.time}, .{ .color = t.text_muted, .id = 48 });
    }

    _ = ui.separator();
    _ = ui.spacer(null, 4);

    {
        const body = ui.beginScroll(.{ .id = 0x99a1, .height = ui.availableHeight() - 48 });
        defer body.end();
        _ = ui.textWrapped(mail.body, .{
            .color = t.text,
            .max_width = body.rect.w - 4,
        });
    }

    const reply_row = ui.row(.{ .height = 40, .gap = 8, .cross_align = .center });
    defer reply_row.end();
    const hint = ui.textInput(.{
        .id = 49,
        .buffer = &state.reply,
        .length = &state.reply_len,
        .placeholder = "Reply to this message",
        .width = ui.availableWidth() - 96,
        .height = 32,
    });
    if (hint.submitted) state.reply_len = 0;
    _ = ui.button("Send", .{ .id = 50, .variant = .primary, .min_width = 80 });
}

fn drawCompose(ui: *zipui.Context, state: *State, fade: f32) void {
    const t = ui.theme;
    const vp = ui.viewport();
    ui.fill(vp, zipui.Color.rgba(0, 0, 0, @intFromFloat(120 * fade)));

    const w: f32 = @min(560, vp.w - 40);
    const h: f32 = @min(380, vp.h - 60);
    const rect = zipui.Rect{ .x = (vp.w - w) / 2, .y = (vp.h - h) / 2 + (1 - fade) * 16, .w = w, .h = h };

    // The overlay owns input even though it sits above the locked page.
    ui.input_locked = false;
    const card = ui.frameAt(rect, .column, .{
        .padding = .all(20),
        .gap = 10,
        .background = t.surface,
        .radius = 16,
        .border = .{ .width = 1, .color = t.border },
        .shadow = .{ .offset = .{ .x = 0, .y = 14 }, .blur = 30, .color = t.shadow },
    });
    defer card.end();

    _ = ui.text("New message", .{ .scale = 2, .color = t.text, .id = 60 });
    _ = ui.textInput(.{ .id = 61, .buffer = &state.to, .length = &state.to_len, .placeholder = "To", .height = 32 });
    _ = ui.textInput(.{ .id = 62, .buffer = &state.subject, .length = &state.subject_len, .placeholder = "Subject", .height = 32 });
    const body = ui.textInput(.{ .id = 63, .buffer = &state.message, .length = &state.message_len, .placeholder = "Write your message", .height = 32 });
    _ = body;
    _ = ui.spacerTo(44);
    {
        const row = ui.row(.{ .height = 32, .gap = 8, .cross_align = .end });
        defer row.end();
        if (ui.button("Cancel", .{ .id = 64, .variant = .secondary, .min_width = 90 }).clicked) state.composing = false;
        if (ui.button("Send", .{ .id = 65, .variant = .primary, .min_width = 90 }).clicked) {
            state.composing = false;
            ui.focused_id = null;
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const headless = init.environ_map.get("ZIPUI_HEADLESS") != null;
    var app = try zipui.App.init(init.gpa, init.io, .{
        .theme = zipui.Theme.dark,
        .window = .{
            .title = "ZiP Mail",
            .width = 1280,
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

    var state = State{};
    state.init();
    if (init.environ_map.get("ZIPUI_COMPOSE") != null) state.composing = true;

    try app.run(drawCallback, &state);

    if (init.environ_map.get("ZIPUI_DUMP")) |path| {
        try app.dumpPpm(path);
    }
}

fn drawCallback(ui: *zipui.Context, userdata: ?*anyopaque) void {
    const state: *State = @ptrCast(@alignCast(userdata.?));
    draw(ui, state);
}
