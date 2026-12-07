//! Port of Taffy's `examples/flexbox_gap.rs`.
//!
//! Creates three 20px x 20px children, evenly spaced 10px apart from each other.
//! Thus the container is 80px x 20px.

const std = @import("std");
const zafi = @import("zafi");
const p = zafi.prelude;

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa.deinit() == .ok);

    var tree = zafi.Tree.init(gpa.allocator());
    defer tree.deinit();

    const child_style = zafi.Style{
        .size = .{ .width = p.length(20.0), .height = p.length(20.0) },
    };
    const child0 = try tree.new_leaf(child_style);
    const child1 = try tree.new_leaf(child_style);
    const child2 = try tree.new_leaf(child_style);

    const root = try tree.new_with_children(.{
        .gap = .{
            .width = zafi.LengthPercentage.length(10.0),
            .height = zafi.LengthPercentage.zero(),
        },
    }, &.{ child0, child1, child2 });

    // Compute layout and print result
    try tree.compute_layout(root, .{ .width = .max_content, .height = .max_content });
    tree.print_tree(root);
}
