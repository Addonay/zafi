//! Port of Taffy's `examples/measure.rs`.
//!
//! Demonstrates measuring custom leaf content (wrapped text and an aspect-ratio
//! image) via `Tree.compute_layout_with_measure` and per-node contexts.

const std = @import("std");
const zafi = @import("zafi");
const p = zafi.prelude;

const image = @import("common/image.zig");
const text = @import("common/text.zig");

const NodeContext = union(enum) {
    text: struct {
        data: text.TextContext,
        font_metrics: *const text.FontMetrics,
    },
    image: image.ImageContext,
};

fn measureSize(
    raw_ctx: ?*anyopaque,
    known_dimensions: zafi.Size(?f32),
    available_space: zafi.Size(zafi.AvailableSpace),
) zafi.Size(f32) {
    if (known_dimensions.width) |width| {
        if (known_dimensions.height) |height| {
            return .{ .width = width, .height = height };
        }
    }

    const ctx: *const NodeContext = @ptrCast(@alignCast(raw_ctx orelse return .{ .width = 0, .height = 0 }));
    return switch (ctx.*) {
        .text => |t| text.text_measure_function(known_dimensions, available_space, &t.data, t.font_metrics),
        .image => |*img| image.image_measure_function(known_dimensions, img),
    };
}

fn measureCallback(
    raw_ctx: ?*anyopaque,
    inputs: zafi.LayoutInput,
    _: zafi.NodeId,
    node_style: *const zafi.Style,
) zafi.LayoutOutput {
    return zafi.compute_leaf_layout(inputs, node_style, raw_ctx, measureSize);
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa.deinit() == .ok);

    var tree = zafi.Tree.init(gpa.allocator());
    defer tree.deinit();

    const font_metrics = text.FontMetrics{ .char_width = 10.0, .char_height = 10.0 };

    var text_ctx = NodeContext{
        .text = .{
            .data = .{
                .text_content = text.LOREM_IPSUM,
                .writing_mode = .horizontal,
            },
            .font_metrics = &font_metrics,
        },
    };
    const text_node = try tree.new_leaf_with_context(.{}, &text_ctx);

    var image_ctx = NodeContext{
        .image = .{ .width = 400.0, .height = 300.0 },
    };
    const image_node = try tree.new_leaf_with_context(.{}, &image_ctx);

    const root = try tree.new_with_children(.{
        .display = .flex,
        .flex_direction = .column,
        .size = .{ .width = p.length(200.0), .height = p.auto() },
    }, &.{ text_node, image_node });

    try tree.compute_layout_with_measure(
        root,
        .{ .width = .max_content, .height = .max_content },
        measureCallback,
    );
    tree.print_tree(root);
}
