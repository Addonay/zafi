//! Port of Taffy's `examples/grid_holy_grail.rs`.
//!
//! Creates a "holy grail" layout using the CSS Grid layout algorithm:
//! https://en.wikipedia.org/wiki/Holy_grail_(web_design)

const std = @import("std");
const zafi = @import("zafi");
const p = zafi.prelude;

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa.deinit() == .ok);

    var tree = zafi.Tree.init(gpa.allocator());
    defer tree.deinit();

    const columns = [_]zafi.GridTemplateComponent{
        .{ .single = zafi.TrackSizingFunction.from_length(250.0) },
        .{ .single = p.fr(1.0) },
        .{ .single = zafi.TrackSizingFunction.from_length(250.0) },
    };
    const rows = [_]zafi.GridTemplateComponent{
        .{ .single = zafi.TrackSizingFunction.from_length(150.0) },
        .{ .single = p.fr(1.0) },
        .{ .single = zafi.TrackSizingFunction.from_length(150.0) },
    };

    // Setup the grid
    const root_style = zafi.Style{
        .display = .grid,
        .size = .{ .width = p.length(800.0), .height = p.length(600.0) },
        .grid_template_columns = &columns,
        .grid_template_rows = &rows,
    };

    // Define the child nodes
    const header = try tree.new_leaf(.{
        .grid_row = .{ .start = p.line(1), .end = .auto },
        .grid_column = .{ .start = p.span(3), .end = .auto },
    });
    const left_sidebar = try tree.new_leaf(.{
        .grid_row = .{ .start = p.line(2), .end = .auto },
        .grid_column = .{ .start = p.line(1), .end = .auto },
    });
    const content_area = try tree.new_leaf(.{
        .grid_row = .{ .start = p.line(2), .end = .auto },
        .grid_column = .{ .start = p.line(2), .end = .auto },
    });
    const right_sidebar = try tree.new_leaf(.{
        .grid_row = .{ .start = p.line(2), .end = .auto },
        .grid_column = .{ .start = p.line(3), .end = .auto },
    });
    const footer = try tree.new_leaf(.{
        .grid_row = .{ .start = p.line(3), .end = .auto },
        .grid_column = .{ .start = p.span(3), .end = .auto },
    });

    // Create the container with the children
    const root = try tree.new_with_children(
        root_style,
        &.{ header, left_sidebar, content_area, right_sidebar, footer },
    );

    // Compute layout and print result
    try tree.compute_layout(root, .{
        .width = .{ .definite = 800.0 },
        .height = .{ .definite = 600.0 },
    });
    tree.print_tree(root);
}
