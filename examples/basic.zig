//! Port of Taffy's `examples/basic.rs`.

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

    const child = try tree.new_leaf(.{
        .size = .{ .width = p.percent(0.5), .height = p.auto() },
    });

    const node = try tree.new_with_children(.{
        .size = .{ .width = p.length(100.0), .height = p.length(100.0) },
        .justify_content = .center,
    }, &.{child});

    std.debug.print("Compute layout with 100x100 viewport:\n", .{});
    try tree.compute_layout(node, .{
        .width = .{ .definite = 100.0 },
        .height = .{ .definite = 100.0 },
    });
    printLayout("node", try tree.layout_of(node));
    printLayout("child", try tree.layout_of(child));

    std.debug.print("Compute layout with undefined (infinite) viewport:\n", .{});
    try tree.compute_layout(node, .{ .width = .max_content, .height = .max_content });
    printLayout("node", try tree.layout_of(node));
    printLayout("child", try tree.layout_of(child));
}
