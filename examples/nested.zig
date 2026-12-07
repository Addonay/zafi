//! Port of Taffy's `examples/nested.rs`.

const std = @import("std");
const zafi = @import("zafi");
const p = zafi.prelude;

fn printLayout(label: []const u8, layout: zafi.Layout) void {
    std.debug.print("{s}: location=({d}, {d}) size=({d} x {d})\n", .{
        label,
        layout.location.x,
        layout.location.y,
        layout.size.width,
        layout.size.height,
    });
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa.deinit() == .ok);

    var tree = zafi.Tree.init(gpa.allocator());
    defer tree.deinit();

    // left
    const child_t1 = try tree.new_leaf(.{
        .size = .{ .width = p.length(5.0), .height = p.length(5.0) },
    });

    const div1 = try tree.new_with_children(.{
        .size = .{ .width = p.percent(0.5), .height = p.percent(1.0) },
        // .justify_content = .center,
    }, &.{child_t1});

    // right
    const child_t2 = try tree.new_leaf(.{
        .size = .{ .width = p.length(5.0), .height = p.length(5.0) },
    });

    const div2 = try tree.new_with_children(.{
        .size = .{ .width = p.percent(0.5), .height = p.percent(1.0) },
        // .justify_content = .center,
    }, &.{child_t2});

    const container = try tree.new_with_children(.{
        .size = .{ .width = p.percent(1.0), .height = p.percent(1.0) },
    }, &.{ div1, div2 });

    try tree.compute_layout(container, .{
        .width = .{ .definite = 100.0 },
        .height = .{ .definite = 100.0 },
    });

    printLayout("node", try tree.layout_of(container));
    printLayout("div1", try tree.layout_of(div1));
    printLayout("div2", try tree.layout_of(div2));
    printLayout("child1", try tree.layout_of(child_t1));
    printLayout("child2", try tree.layout_of(child_t2));
}
