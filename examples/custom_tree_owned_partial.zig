//! Port of Taffy's `examples/custom_tree_owned_partial.rs`.
//!
//! Demonstrates a recursive node tree where each `Node` directly owns its
//! `children: ArrayListUnmanaged(Node)`. Each node implements `LayoutTree`
//! knowing only itself (`self_id = maxInt(NodeId)`) and its direct children
//! (indexed `0..children.len`), delegating deeper recursion directly to each
//! owned child node.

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

const self_id: NodeId = std.math.maxInt(NodeId);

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
    layout: Layout = Layout.with_order(0),
    children: std.ArrayListUnmanaged(Node) = .empty,
    child_id_list: std.ArrayListUnmanaged(NodeId) = .empty,
    hoisted_children: std.ArrayListUnmanaged(NodeId) = .empty,
    detailed: ?*const anyopaque = null,
    detailed_deinit: ?*const fn (*const anyopaque, std.mem.Allocator) void = null,
    scratch: ?*std.heap.ArenaAllocator = null,
    font_metrics: text.FontMetrics = .{ .char_width = 10.0, .char_height = 10.0 },

    pub const Error = zafi.compute.ComputeError;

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
        self.child_id_list.deinit(self.allocator);
        self.hoisted_children.deinit(self.allocator);
        self.cached_oof_candidates.deinit(self.allocator);
        if (self.detailed) |info| {
            if (self.detailed_deinit) |release| release(info, self.allocator);
        }
    }

    pub fn appendChild(self: *Node, child: Node) !void {
        const index: NodeId = @intCast(self.children.items.len);
        try self.children.append(self.allocator, child);
        try self.child_id_list.append(self.allocator, index);
    }

    pub fn computeLayout(self: *Node, available_space: zafi.Size(zafi.AvailableSpace)) !void {
        var scratch_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_arena.deinit();
        self.scratch = &scratch_arena;
        defer self.scratch = null;
        _ = try zafi.compute_root_layout(Node, self, self_id, available_space);
    }

    pub fn printTree(self: *const Node) void {
        std.debug.print("TREE\n", .{});
        self.printNode("", false);
    }

    fn printNode(self: *const Node, prefix: []const u8, has_sibling: bool) void {
        const branch = if (has_sibling) "├── " else "└── ";
        std.debug.print("{s}{s}{s}: x={d} y={d} w={d} h={d}\n", .{
            prefix,
            branch,
            self.kind.debugLabel(),
            self.layout.location.x,
            self.layout.location.y,
            self.layout.size.width,
            self.layout.size.height,
        });
        var buf: [256]u8 = undefined;
        const ext = if (has_sibling) "│   " else "    ";
        const next_prefix = if (prefix.len + ext.len <= buf.len) blk: {
            @memcpy(buf[0..prefix.len], prefix);
            @memcpy(buf[prefix.len .. prefix.len + ext.len], ext);
            break :blk buf[0 .. prefix.len + ext.len];
        } else prefix;

        for (self.children.items, 0..) |*child, idx| {
            child.printNode(next_prefix, idx + 1 < self.children.items.len);
        }
    }

    /// Access either the node itself (`self_id`) or a direct child by index.
    inline fn nodeFromId(self: *const Node, id: NodeId) *const Node {
        return if (id == self_id) self else &self.children.items[@intCast(id)];
    }

    inline fn nodeFromIdMut(self: *Node, id: NodeId) *Node {
        return if (id == self_id) self else &self.children.items[@intCast(id)];
    }

    // -- LayoutTree implementation -------------------------------------------

    pub fn child_count(self: *const Node, id: NodeId) Error!usize {
        return self.nodeFromId(id).children.items.len;
    }

    pub fn child_at(self: *const Node, id: NodeId, index: usize) Error!NodeId {
        const node = self.nodeFromId(id);
        if (index >= node.children.items.len) return error.ChildIndexOutOfBounds;
        return @intCast(index);
    }

    pub fn child_ids(self: *const Node, id: NodeId) Error![]const NodeId {
        return self.nodeFromId(id).child_id_list.items;
    }

    pub fn scratch_allocator(self: *Node) std.mem.Allocator {
        return self.scratch.?.allocator();
    }

    pub fn begin_layout_pass(_: *Node) void {}
    pub fn end_layout_pass(_: *Node) void {}

    pub fn get_style(self: *const Node, id: NodeId) *const zafi.Style {
        return &self.nodeFromId(id).style;
    }

    pub fn calc(_: *const Node, _: ?*const anyopaque, _: f32) ?f32 {
        return 0.0;
    }

    pub fn compute_child_layout(self: *Node, id: NodeId, input: LayoutInput) Error!LayoutOutput {
        // Delegate into the target node as its own local partial tree (`self_id`),
        // sharing the pass-scoped scratch arena down the recursion.
        const target = self.nodeFromIdMut(id);
        target.scratch = self.scratch;
        return zafi.compute_cached_layout(Node, target, self_id, input);
    }

    pub fn compute_leaf_layout(self: *Node, id: NodeId, input: LayoutInput) Error!LayoutOutput {
        const node = self.nodeFromId(id);
        return switch (node.kind) {
            .text => blk: {
                const MeasureCtx = struct {
                    text_data: *const text.TextContext,
                    font_metrics: *const text.FontMetrics,
                };
                var ctx = MeasureCtx{
                    .text_data = &node.text_data.?,
                    .font_metrics = &node.font_metrics,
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

    pub fn cache_get(self: *Node, id: NodeId, input: *const LayoutInput) ?LayoutOutput {
        const node = self.nodeFromIdMut(id);
        var output = node.cache.get(input.*) orelse return null;
        if (input.run_mode == .perform_layout and node.cached_oof_candidates.items.len != 0) {
            var candidates: OofCandidates = .empty;
            candidates.appendSlice(self.scratch_allocator(), node.cached_oof_candidates.items) catch return null;
            output.oof_candidates = candidates;
        }
        return output;
    }

    pub fn cache_store(self: *Node, id: NodeId, input: *const LayoutInput, output: LayoutOutput) Error!void {
        const node = self.nodeFromIdMut(id);
        if (input.run_mode == .perform_layout) {
            node.cached_oof_candidates.clearRetainingCapacity();
            try node.cached_oof_candidates.appendSlice(node.allocator, output.oof_candidates.items);
        }
        node.cache.store(input.*, output);
    }

    pub fn cache_clear(self: *Node, id: NodeId) Error!void {
        _ = self.nodeFromIdMut(id).cache.clear();
    }

    pub fn set_unrounded_layout(self: *Node, id: NodeId, value: Layout) Error!void {
        self.nodeFromIdMut(id).layout = value;
    }

    pub fn unrounded_layout(self: *const Node, id: NodeId) Error!Layout {
        return self.nodeFromId(id).layout;
    }

    pub fn set_final_layout(self: *Node, id: NodeId, value: Layout) Error!void {
        self.nodeFromIdMut(id).layout = value;
    }

    pub fn is_out_of_flow(self: *const Node, id: NodeId) bool {
        const s = &self.nodeFromId(id).style;
        return s.position.is_out_of_flow() and s.display != .none;
    }

    pub fn clear_hoisted_children(self: *Node, id: NodeId) Error!void {
        self.nodeFromIdMut(id).hoisted_children.clearRetainingCapacity();
    }

    pub fn add_hoisted_children(self: *Node, id: NodeId, hoisted: []const NodeId) Error!void {
        const node = self.nodeFromIdMut(id);
        try node.hoisted_children.appendSlice(node.allocator, hoisted);
    }

    pub fn hoisted_child_count(self: *const Node, id: NodeId) Error!usize {
        return self.nodeFromId(id).hoisted_children.items.len;
    }

    pub fn get_hoisted_child_id(self: *const Node, id: NodeId, index: usize) Error!NodeId {
        const hoisted = self.nodeFromId(id).hoisted_children.items;
        if (index >= hoisted.len) return error.ChildIndexOutOfBounds;
        return hoisted[index];
    }

    pub fn get_detailed_layout_info(self: *const Node, id: NodeId) ?*const anyopaque {
        return self.nodeFromId(id).detailed;
    }

    pub fn clear_detailed_layout_info(self: *Node, id: NodeId) Error!void {
        const node = self.nodeFromIdMut(id);
        if (node.detailed) |info| {
            if (node.detailed_deinit) |release| release(info, node.allocator);
        }
        node.detailed = null;
        node.detailed_deinit = null;
    }

    pub fn set_detailed_layout_info(
        self: *Node,
        id: NodeId,
        info: *const anyopaque,
        deinit_fn: *const fn (*const anyopaque, std.mem.Allocator) void,
    ) Error!void {
        try self.clear_detailed_layout_info(id);
        const node = self.nodeFromIdMut(id);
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

    try root.computeLayout(.{ .width = .max_content, .height = .max_content });
    root.printTree();
}
