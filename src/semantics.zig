//! Lightweight semantic tree collected alongside each immediate-mode frame.
//!
//! Widgets register a node (role, label, value, bounds) as they draw. The tree
//! is rebuilt every frame and read after `endFrame()`, which is the shape
//! accessibility bridges (AT-SPI, UI Automation, NSAccessibility) need: they
//! query the current tree on demand instead of tracking widget lifetimes.
//!
//! Labels and values point at strings owned elsewhere (literals, the caller's
//! text buffer, or the frame arena), so the tree is valid until
//! `finishFrame()`.

pub const Role = enum {
    window,
    button,
    text,
    text_field,
    badge,
    scroll_area,
    dialog,
    list,
    list_item,
    separator,
    progress_bar,
};

pub const Node = struct {
    id: u64,
    role: Role,
    label: []const u8 = "",
    value: []const u8 = "",
    bounds: @import("geometry.zig").Rect = .{},
};

pub const max_nodes = 256;

pub const Tree = struct {
    nodes: [max_nodes]Node = undefined,
    len: usize = 0,

    pub fn clear(self: *Tree) void {
        self.len = 0;
    }

    pub fn add(self: *Tree, node: Node) void {
        if (self.len < self.nodes.len) {
            self.nodes[self.len] = node;
            self.len += 1;
        }
    }

    pub fn items(self: *const Tree) []const Node {
        return self.nodes[0..self.len];
    }
};
