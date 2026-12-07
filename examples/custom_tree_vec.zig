//! Port of Taffy's `examples/custom_tree_vec.rs`.
//!
//! Demonstrates implementing zafi's `LayoutTree` interface directly on a
//! host-owned flat `ArrayList(Node)` tree, with custom node kinds (Flexbox,
//! Grid, Text, Image), leaf measurement, caching, rounding, and debug printing.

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
    kind: NodeKind = .flexbox,
    style: zafi.Style = .{},
    text_data: ?text.TextContext = null,
    image_data: ?image.ImageContext = null,
    cache: zafi.Cache = .{},
    cached_oof_candidates: std.ArrayListUnmanaged(OofCandidate) = .empty,
    unrounded_layout: Layout = Layout.with_order(0),
    final_layout: Layout = Layout.with_order(0),
    children: std.ArrayListUnmanaged(NodeId) = .empty,
    hoisted_children: std.ArrayListUnmanaged(NodeId) = .empty,
    detailed: ?*const anyopaque = null,
    detailed_deinit: ?*const fn (*const anyopaque, std.mem.Allocator) void = null,

    pub fn newRow(style: zafi.Style) Node {
        var s = style;
        s.display = .flex;
        s.flex_direction = .row;
        return .{ .kind = .flexbox, .style = s };
    }

    pub fn newColumn(style: zafi.Style) Node {
        var s = style;
        s.display = .flex;
        s.flex_direction = .column;
        return .{ .kind = .flexbox, .style = s };
    }

    pub fn newGrid(style: zafi.Style) Node {
        var s = style;
        s.display = .grid;
        return .{ .kind = .grid, .style = s };
    }

    pub fn newText(style: zafi.Style, text_data: text.TextContext) Node {
        return .{ .kind = .text, .style = style, .text_data = text_data };
    }

    pub fn newImage(style: zafi.Style, image_data: image.ImageContext) Node {
        return .{ .kind = .image, .style = style, .image_data = image_data };
    }

    fn deinit(self: *Node, allocator: std.mem.Allocator) void {
        self.children.deinit(allocator);
        self.hoisted_children.deinit(allocator);
        self.cached_oof_candidates.deinit(allocator);
        if (self.detailed) |info| {
            if (self.detailed_deinit) |release| release(info, allocator);
        }
    }
};

const CustomTree = struct {
    allocator: std.mem.Allocator,
    nodes: std.ArrayListUnmanaged(Node) = .empty,
    scratch: std.heap.ArenaAllocator,
    in_pass: bool = false,
    font_metrics: text.FontMetrics = .{ .char_width = 10.0, .char_height = 10.0 },

    pub const Error = zafi.compute.ComputeError;

    pub fn init(allocator: std.mem.Allocator) CustomTree {
        return .{
            .allocator = allocator,
            .scratch = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *CustomTree) void {
        for (self.nodes.items) |*node| node.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.scratch.deinit();
    }

    pub fn addNode(self: *CustomTree, node: Node) !NodeId {
        const id: NodeId = @intCast(self.nodes.items.len);
        try self.nodes.append(self.allocator, node);
        return id;
    }

    pub fn appendChild(self: *CustomTree, parent: NodeId, child: NodeId) !void {
        try self.nodeFromIdMut(parent).children.append(self.allocator, child);
    }

    inline fn nodeFromId(self: *const CustomTree, id: NodeId) *const Node {
        return &self.nodes.items[@intCast(id)];
    }

    inline fn nodeFromIdMut(self: *CustomTree, id: NodeId) *Node {
        return &self.nodes.items[@intCast(id)];
    }

    pub fn computeLayout(
        self: *CustomTree,
        root: NodeId,
        available_space: zafi.Size(zafi.AvailableSpace),
        use_rounding: bool,
    ) !void {
        _ = try zafi.compute_root_layout(CustomTree, self, root, available_space);
        if (use_rounding) {
            try zafi.round_layout(CustomTree, self, root);
        }
    }

    pub fn printTree(self: *const CustomTree, root: NodeId) void {
        std.debug.print("TREE\n", .{});
        self.printNode(root, "", false);
    }

    fn printNode(self: *const CustomTree, id: NodeId, prefix: []const u8, has_sibling: bool) void {
        const node = self.nodeFromId(id);
        const layout = node.final_layout;
        const branch = if (has_sibling) "├── " else "└── ";
        std.debug.print("{s}{s}{s} ({d}): x={d} y={d} w={d} h={d}\n", .{
            prefix,
            branch,
            node.kind.debugLabel(),
            id,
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

        for (node.children.items, 0..) |child_id, idx| {
            self.printNode(child_id, next_prefix, idx + 1 < node.children.items.len);
        }
    }

    // -- LayoutTree implementation -------------------------------------------

    pub fn child_count(self: *const CustomTree, id: NodeId) Error!usize {
        return self.nodeFromId(id).children.items.len;
    }

    pub fn child_at(self: *const CustomTree, id: NodeId, index: usize) Error!NodeId {
        const children = self.nodeFromId(id).children.items;
        if (index >= children.len) return error.ChildIndexOutOfBounds;
        return children[index];
    }

    pub fn child_ids(self: *const CustomTree, id: NodeId) Error![]const NodeId {
        return self.nodeFromId(id).children.items;
    }

    pub fn scratch_allocator(self: *CustomTree) std.mem.Allocator {
        return self.scratch.allocator();
    }

    pub fn begin_layout_pass(self: *CustomTree) void {
        if (self.in_pass) return;
        _ = self.scratch.reset(.retain_capacity);
        self.in_pass = true;
    }

    pub fn end_layout_pass(self: *CustomTree) void {
        self.in_pass = false;
    }

    pub fn get_style(self: *const CustomTree, id: NodeId) *const zafi.Style {
        return &self.nodeFromId(id).style;
    }

    pub fn calc(_: *const CustomTree, _: ?*const anyopaque, _: f32) ?f32 {
        return 0.0;
    }

    pub fn compute_child_layout(self: *CustomTree, id: NodeId, input: LayoutInput) Error!LayoutOutput {
        return zafi.compute_cached_layout(CustomTree, self, id, input);
    }

    pub fn compute_leaf_layout(self: *CustomTree, id: NodeId, input: LayoutInput) Error!LayoutOutput {
        const node = self.nodeFromId(id);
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

    pub fn cache_get(self: *CustomTree, id: NodeId, input: *const LayoutInput) ?LayoutOutput {
        const node = self.nodeFromIdMut(id);
        var output = node.cache.get(input.*) orelse return null;
        if (input.run_mode == .perform_layout and node.cached_oof_candidates.items.len != 0) {
            var candidates: OofCandidates = .empty;
            candidates.appendSlice(self.scratch_allocator(), node.cached_oof_candidates.items) catch return null;
            output.oof_candidates = candidates;
        }
        return output;
    }

    pub fn cache_store(self: *CustomTree, id: NodeId, input: *const LayoutInput, output: LayoutOutput) Error!void {
        const node = self.nodeFromIdMut(id);
        if (input.run_mode == .perform_layout) {
            node.cached_oof_candidates.clearRetainingCapacity();
            try node.cached_oof_candidates.appendSlice(self.allocator, output.oof_candidates.items);
        }
        node.cache.store(input.*, output);
    }

    pub fn cache_clear(self: *CustomTree, id: NodeId) Error!void {
        _ = self.nodeFromIdMut(id).cache.clear();
    }

    pub fn set_unrounded_layout(self: *CustomTree, id: NodeId, value: Layout) Error!void {
        self.nodeFromIdMut(id).unrounded_layout = value;
    }

    pub fn unrounded_layout(self: *const CustomTree, id: NodeId) Error!Layout {
        return self.nodeFromId(id).unrounded_layout;
    }

    pub fn set_final_layout(self: *CustomTree, id: NodeId, value: Layout) Error!void {
        self.nodeFromIdMut(id).final_layout = value;
    }

    pub fn is_out_of_flow(self: *const CustomTree, id: NodeId) bool {
        const s = &self.nodeFromId(id).style;
        return s.position.is_out_of_flow() and s.display != .none;
    }

    pub fn clear_hoisted_children(self: *CustomTree, id: NodeId) Error!void {
        self.nodeFromIdMut(id).hoisted_children.clearRetainingCapacity();
    }

    pub fn add_hoisted_children(self: *CustomTree, id: NodeId, hoisted: []const NodeId) Error!void {
        try self.nodeFromIdMut(id).hoisted_children.appendSlice(self.allocator, hoisted);
    }

    pub fn hoisted_child_count(self: *const CustomTree, id: NodeId) Error!usize {
        return self.nodeFromId(id).hoisted_children.items.len;
    }

    pub fn get_hoisted_child_id(self: *const CustomTree, id: NodeId, index: usize) Error!NodeId {
        const hoisted = self.nodeFromId(id).hoisted_children.items;
        if (index >= hoisted.len) return error.ChildIndexOutOfBounds;
        return hoisted[index];
    }

    pub fn get_detailed_layout_info(self: *const CustomTree, id: NodeId) ?*const anyopaque {
        return self.nodeFromId(id).detailed;
    }

    pub fn clear_detailed_layout_info(self: *CustomTree, id: NodeId) Error!void {
        const node = self.nodeFromIdMut(id);
        if (node.detailed) |info| {
            if (node.detailed_deinit) |release| release(info, self.allocator);
        }
        node.detailed = null;
        node.detailed_deinit = null;
    }

    pub fn set_detailed_layout_info(
        self: *CustomTree,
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

    var tree = CustomTree.init(gpa.allocator());
    defer tree.deinit();

    const root_id = try tree.addNode(Node.newColumn(.{}));

    const text_node_id = try tree.addNode(Node.newText(.{}, .{
        .text_content = text.LOREM_IPSUM,
        .writing_mode = .horizontal,
    }));
    try tree.appendChild(root_id, text_node_id);

    const image_node_id = try tree.addNode(Node.newImage(.{}, .{
        .width = 400.0,
        .height = 300.0,
    }));
    try tree.appendChild(root_id, image_node_id);

    try tree.computeLayout(root_id, .{ .width = .max_content, .height = .max_content }, true);
    tree.printTree(root_id);
}
