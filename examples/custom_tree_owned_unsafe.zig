//! Port of Taffy's `examples/custom_tree_owned_unsafe.rs`.
//!
//! Demonstrates a recursive node tree where each `Node` directly owns its
//! `children: ArrayListUnmanaged(Node)`, and `NodeId` encodes the raw node
//! pointer (`@intFromPtr(node)`). A lightweight `PointerTree` wrapper decodes
//! `NodeId` via `@ptrFromInt`, enabling full-tree passes (`compute_root_layout`,
//! `round_layout`, and `printTree`) without maintaining an external node table.
//!
//! Safety invariant: nodes must not move in memory (no `appendChild` calls)
//! while a layout or rounding pass is running.

const std = @import("std");
const zafi = @import("zafi");
const image = @import("common/image.zig");
const text = @import("common/text.zig");

const NodeId = zafi.NodeId;
const Layout = zafi.Layout;
const LayoutInput = zafi.LayoutInput;
const LayoutOutput = zafi.LayoutOutput;
const OofCandidate = zafi.tree.layout.OofCandidate;
const OofCandidates = zafi.tree.layout.OofCandidates;

const NodeKind = enum {
    flexbox,
    grid,
    text,
    image,

    fn debugLabel(self: NodeKind) []const u8 {
        return switch (self) {
            .flexbox => "FLEX",
            .grid => "GRID",
            .text => "TEXT",
            .image => "IMAGE",
        };
    }
};

const Node = struct {
    allocator: std.mem.Allocator,
    kind: NodeKind = .flexbox,
    style: zafi.Style = .{},
    text_data: ?text.TextContext = null,
    image_data: ?image.ImageContext = null,
    cache: zafi.Cache = .{},
    cached_oof_candidates: std.ArrayListUnmanaged(OofCandidate) = .empty,
    unrounded_layout: Layout = Layout.with_order(0),
    final_layout: Layout = Layout.with_order(0),
    children: std.ArrayListUnmanaged(Node) = .empty,
    /// Pointer-encoded `NodeId`s for `children`, refreshed before layout.
    child_ptr_ids: std.ArrayListUnmanaged(NodeId) = .empty,
    hoisted_children: std.ArrayListUnmanaged(NodeId) = .empty,
    detailed: ?*const anyopaque = null,
    detailed_deinit: ?*const fn (*const anyopaque, std.mem.Allocator) void = null,

    pub fn newRow(allocator: std.mem.Allocator, style: zafi.Style) Node {
        var s = style;
        s.display = .flex;
        s.flex_direction = .row;
        return .{ .allocator = allocator, .kind = .flexbox, .style = s };
    }

    pub fn newColumn(allocator: std.mem.Allocator, style: zafi.Style) Node {
        var s = style;
        s.display = .flex;
        s.flex_direction = .column;
        return .{ .allocator = allocator, .kind = .flexbox, .style = s };
    }

    pub fn newGrid(allocator: std.mem.Allocator, style: zafi.Style) Node {
        var s = style;
        s.display = .grid;
        return .{ .allocator = allocator, .kind = .grid, .style = s };
    }

    pub fn newText(allocator: std.mem.Allocator, style: zafi.Style, text_data: text.TextContext) Node {
        return .{ .allocator = allocator, .kind = .text, .style = style, .text_data = text_data };
    }

    pub fn newImage(allocator: std.mem.Allocator, style: zafi.Style, image_data: image.ImageContext) Node {
        return .{ .allocator = allocator, .kind = .image, .style = style, .image_data = image_data };
    }

    pub fn deinit(self: *Node) void {
        for (self.children.items) |*child| child.deinit();
        self.children.deinit(self.allocator);
        self.child_ptr_ids.deinit(self.allocator);
        self.hoisted_children.deinit(self.allocator);
        self.cached_oof_candidates.deinit(self.allocator);
        if (self.detailed) |info| {
            if (self.detailed_deinit) |release| release(info, self.allocator);
        }
    }

    pub fn appendChild(self: *Node, child: Node) !void {
        try self.children.append(self.allocator, child);
    }

    inline fn asId(self: *const Node) NodeId {
        return @intFromPtr(self);
    }

    /// Snapshot stable child pointer IDs once the tree stops mutating.
    fn refreshChildIds(self: *Node) !void {
        self.child_ptr_ids.clearRetainingCapacity();
        try self.child_ptr_ids.ensureTotalCapacity(self.allocator, self.children.items.len);
        for (self.children.items) |*child| {
            self.child_ptr_ids.appendAssumeCapacity(child.asId());
            try child.refreshChildIds();
        }
    }

    pub fn computeLayout(
        self: *Node,
        available_space: zafi.Size(zafi.AvailableSpace),
        use_rounding: bool,
    ) !void {
        try self.refreshChildIds();
        var tree = PointerTree.init(self.allocator);
        defer tree.deinit();
        const root_id = self.asId();
        _ = try zafi.compute_root_layout(PointerTree, &tree, root_id, available_space);
        if (use_rounding) {
            try zafi.round_layout(PointerTree, &tree, root_id);
        }
    }

    pub fn printTree(self: *const Node) void {
        std.debug.print("TREE\n", .{});
        printNode(self.asId(), "", false);
    }
};

inline fn nodeFromId(id: NodeId) *const Node {
    return @ptrFromInt(@as(usize, @intCast(id)));
}

inline fn nodeFromIdMut(id: NodeId) *Node {
    return @ptrFromInt(@as(usize, @intCast(id)));
}

fn printNode(id: NodeId, prefix: []const u8, has_sibling: bool) void {
    const node = nodeFromId(id);
    const layout = node.final_layout;
    const branch = if (has_sibling) "├── " else "└── ";
    std.debug.print("{s}{s}{s}: x={d} y={d} w={d} h={d}\n", .{
        prefix,
        branch,
        node.kind.debugLabel(),
        layout.location.x,
        layout.location.y,
        layout.size.width,
        layout.size.height,
    });
    var buf: [256]u8 = undefined;
    const ext = if (has_sibling) "│   " else "    ";
    const next_prefix = if (prefix.len + ext.len <= buf.len) blk: {
        @memcpy(buf[0..prefix.len], prefix);
        @memcpy(buf[prefix.len .. prefix.len + ext.len], ext);
        break :blk buf[0 .. prefix.len + ext.len];
    } else prefix;

    for (node.children.items, 0..) |*child, idx| {
        printNode(child.asId(), next_prefix, idx + 1 < node.children.items.len);
    }
}

const PointerTree = struct {
    allocator: std.mem.Allocator,
    scratch: std.heap.ArenaAllocator,
    in_pass: bool = false,
    font_metrics: text.FontMetrics = .{ .char_width = 10.0, .char_height = 10.0 },

    pub const Error = zafi.compute.ComputeError;

    fn init(allocator: std.mem.Allocator) PointerTree {
        return .{
            .allocator = allocator,
            .scratch = std.heap.ArenaAllocator.init(allocator),
        };
    }

    fn deinit(self: *PointerTree) void {
        self.scratch.deinit();
    }

    pub fn child_count(_: *const PointerTree, id: NodeId) Error!usize {
        return nodeFromId(id).children.items.len;
    }

    pub fn child_at(_: *const PointerTree, id: NodeId, index: usize) Error!NodeId {
        const children = nodeFromId(id).children.items;
        if (index >= children.len) return error.ChildIndexOutOfBounds;
        return children[index].asId();
    }

    pub fn child_ids(_: *const PointerTree, id: NodeId) Error![]const NodeId {
        return nodeFromId(id).child_ptr_ids.items;
    }

    pub fn scratch_allocator(self: *PointerTree) std.mem.Allocator {
        return self.scratch.allocator();
    }

    pub fn begin_layout_pass(self: *PointerTree) void {
        if (self.in_pass) return;
        _ = self.scratch.reset(.retain_capacity);
        self.in_pass = true;
    }

    pub fn end_layout_pass(self: *PointerTree) void {
        self.in_pass = false;
    }

    pub fn get_style(_: *const PointerTree, id: NodeId) *const zafi.Style {
        return &nodeFromId(id).style;
    }

    pub fn calc(_: *const PointerTree, _: ?*const anyopaque, _: f32) ?f32 {
        return 0.0;
    }

    pub fn compute_child_layout(self: *PointerTree, id: NodeId, input: LayoutInput) Error!LayoutOutput {
        return zafi.compute_cached_layout(PointerTree, self, id, input);
    }

    pub fn compute_leaf_layout(self: *PointerTree, id: NodeId, input: LayoutInput) Error!LayoutOutput {
        const node = nodeFromId(id);
        return switch (node.kind) {
            .text => blk: {
                const MeasureCtx = struct {
                    text_data: *const text.TextContext,
                    font_metrics: *const text.FontMetrics,
                };
                var ctx = MeasureCtx{
                    .text_data = &node.text_data.?,
                    .font_metrics = &self.font_metrics,
                };
                const measureFn = struct {
                    fn call(raw: ?*anyopaque, known: zafi.Size(?f32), space: zafi.Size(zafi.AvailableSpace)) zafi.Size(f32) {
                        const c: *const MeasureCtx = @ptrCast(@alignCast(raw.?));
                        return text.text_measure_function(known, space, c.text_data, c.font_metrics);
                    }
                }.call;
                break :blk zafi.compute_leaf_layout(input, &node.style, &ctx, measureFn);
            },
            .image => blk: {
                const measureFn = struct {
                    fn call(raw: ?*anyopaque, known: zafi.Size(?f32), _: zafi.Size(zafi.AvailableSpace)) zafi.Size(f32) {
                        const img: *const image.ImageContext = @ptrCast(@alignCast(raw.?));
                        return image.image_measure_function(known, img);
                    }
                }.call;
                break :blk zafi.compute_leaf_layout(input, &node.style, @constCast(&node.image_data.?), measureFn);
            },
            .flexbox, .grid => zafi.compute_leaf_layout(input, &node.style, null, null),
        };
    }

    pub fn cache_get(self: *PointerTree, id: NodeId, input: *const LayoutInput) ?LayoutOutput {
        const node = nodeFromIdMut(id);
        var output = node.cache.get(input.*) orelse return null;
        if (input.run_mode == .perform_layout and node.cached_oof_candidates.items.len != 0) {
            var candidates: OofCandidates = .empty;
            candidates.appendSlice(self.scratch_allocator(), node.cached_oof_candidates.items) catch return null;
            output.oof_candidates = candidates;
        }
        return output;
    }

    pub fn cache_store(_: *PointerTree, id: NodeId, input: *const LayoutInput, output: LayoutOutput) Error!void {
        const node = nodeFromIdMut(id);
        if (input.run_mode == .perform_layout) {
            node.cached_oof_candidates.clearRetainingCapacity();
            try node.cached_oof_candidates.appendSlice(node.allocator, output.oof_candidates.items);
        }
        node.cache.store(input.*, output);
    }

    pub fn cache_clear(_: *PointerTree, id: NodeId) Error!void {
        _ = nodeFromIdMut(id).cache.clear();
    }

    pub fn set_unrounded_layout(_: *PointerTree, id: NodeId, value: Layout) Error!void {
        nodeFromIdMut(id).unrounded_layout = value;
    }

    pub fn unrounded_layout(_: *const PointerTree, id: NodeId) Error!Layout {
        return nodeFromId(id).unrounded_layout;
    }

    pub fn set_final_layout(_: *PointerTree, id: NodeId, value: Layout) Error!void {
        nodeFromIdMut(id).final_layout = value;
    }

    pub fn is_out_of_flow(_: *const PointerTree, id: NodeId) bool {
        const s = &nodeFromId(id).style;
        return s.position.is_out_of_flow() and s.display != .none;
    }

    pub fn clear_hoisted_children(_: *PointerTree, id: NodeId) Error!void {
        nodeFromIdMut(id).hoisted_children.clearRetainingCapacity();
    }

    pub fn add_hoisted_children(_: *PointerTree, id: NodeId, hoisted: []const NodeId) Error!void {
        const node = nodeFromIdMut(id);
        try node.hoisted_children.appendSlice(node.allocator, hoisted);
    }

    pub fn hoisted_child_count(_: *const PointerTree, id: NodeId) Error!usize {
        return nodeFromId(id).hoisted_children.items.len;
    }

    pub fn get_hoisted_child_id(_: *const PointerTree, id: NodeId, index: usize) Error!NodeId {
        const hoisted = nodeFromId(id).hoisted_children.items;
        if (index >= hoisted.len) return error.ChildIndexOutOfBounds;
        return hoisted[index];
    }

    pub fn get_detailed_layout_info(_: *const PointerTree, id: NodeId) ?*const anyopaque {
        return nodeFromId(id).detailed;
    }

    pub fn clear_detailed_layout_info(_: *PointerTree, id: NodeId) Error!void {
        const node = nodeFromIdMut(id);
        if (node.detailed) |info| {
            if (node.detailed_deinit) |release| release(info, node.allocator);
        }
        node.detailed = null;
        node.detailed_deinit = null;
    }

    pub fn set_detailed_layout_info(
        _: *PointerTree,
        id: NodeId,
        info: *const anyopaque,
        deinit_fn: *const fn (*const anyopaque, std.mem.Allocator) void,
    ) Error!void {
        const node = nodeFromIdMut(id);
        if (node.detailed) |existing| {
            if (node.detailed_deinit) |release| release(existing, node.allocator);
        }
        node.detailed = info;
        node.detailed_deinit = deinit_fn;
    }
};

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa.deinit() == .ok);
    const allocator = gpa.allocator();

    var root = Node.newColumn(allocator, .{});
    defer root.deinit();

    try root.appendChild(Node.newText(allocator, .{}, .{
        .text_content = text.LOREM_IPSUM,
        .writing_mode = .horizontal,
    }));

    try root.appendChild(Node.newImage(allocator, .{}, .{
        .width = 400.0,
        .height = 300.0,
    }));

    try root.computeLayout(.{ .width = .max_content, .height = .max_content }, true);
    root.printTree();
}
