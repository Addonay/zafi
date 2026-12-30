//! Ports of the hand-written Taffy tests added between v0.16.1 and 6552ae5
//! (`tests/hand_written/{baseline,caching,detailed_grid_info,fit_content_calc,floats,measure}.rs`)
//! and of the unit tests in Taffy's `src/compute/leaf.rs` and `src/util/resolve.rs`.

const std = @import("std");
const zafi = @import("root.zig");

const testing = std.testing;
const geometry = zafi.geometry;
const Style = zafi.Style;
const NodeId = zafi.NodeId;
const Tree = zafi.Tree;
const LayoutInput = zafi.tree.layout.LayoutInput;
const LayoutOutput = zafi.tree.layout.LayoutOutput;
const RequestedAxis = zafi.tree.layout.RequestedAxis;
const TestNodeContext = zafi.testing.TestNodeContext;
const Track = zafi.style.grid.GridTemplateComponent;
const TrackSize = zafi.style.grid.TrackSizingFunction;
const LanesInfo = zafi.compute.grid.DetailedGridLanesInfo;

const MAX_CONTENT: geometry.Size(zafi.AvailableSpace) = .{ .width = .max_content, .height = .max_content };
const NONE: geometry.Size(?f32) = .{ .width = null, .height = null };

fn px(value: f32) Track {
    return .{ .single = TrackSize.from_length(value) };
}

fn fr(value: f32) Track {
    return .{ .single = TrackSize.from_fr(value) };
}

fn expectPoint(x: f32, y: f32, actual: geometry.Point(f32)) !void {
    try testing.expectEqual(geometry.Point(f32){ .x = x, .y = y }, actual);
}

fn expectSize(width: f32, height: f32, actual: geometry.Size(f32)) !void {
    try testing.expectEqual(geometry.Size(f32){ .width = width, .height = height }, actual);
}

fn lanesInfo(tree: *const Tree, id: NodeId) !*const LanesInfo {
    return switch (try tree.detailed_layout_info(id)) {
        .grid_lanes => |info| @ptrCast(@alignCast(info)),
        else => error.TestExpectedGridLanesInfo,
    };
}

// ---------------------------------------------------------------------------
// baseline.rs
// ---------------------------------------------------------------------------

const BaselineContext = struct {
    size: geometry.Size(f32),
    baseline_y: ?f32,

    fn measure(context: ?*anyopaque, _: LayoutInput, _: NodeId, _: *const Style) LayoutOutput {
        const self: *const BaselineContext = @ptrCast(@alignCast(context orelse return .default));
        return LayoutOutput.from_sizes_and_baselines(self.size, .from_first(self.baseline_y));
    }
};

// The first item of a grid lanes track supplies the track's baseline even when it has none of its own:
// a later item of the same track is never used instead.
test "grid lanes container baseline is synthesized from first items without baselines" {
    var tree = Tree.init(testing.allocator);
    defer tree.deinit();
    var contexts = [_]BaselineContext{
        .{ .size = .{ .width = 20, .height = 60 }, .baseline_y = null },
        .{ .size = .{ .width = 20, .height = 20 }, .baseline_y = null },
        .{ .size = .{ .width = 20, .height = 30 }, .baseline_y = 10 },
        .{ .size = .{ .width = 20, .height = 50 }, .baseline_y = 40 },
    };
    var leaves: [4]NodeId = undefined;
    for (&leaves, &contexts) |*leaf, *context| leaf.* = try tree.new_leaf_with_context(.{}, context);
    const lanes = try tree.new_with_children(.{ .display = .grid_lanes, .grid_template_columns = &.{ px(50), px(50) } }, leaves[0..3]);
    const root = try tree.new_with_children(.{ .display = .flex, .align_items = zafi.AlignItems.BASELINE }, &.{ lanes, leaves[3] });
    try tree.compute_layout_with_measure(root, MAX_CONTENT, BaselineContext.measure);

    // The text is placed below the short item, whose bottom edge at 20px is the baseline
    try expectPoint(50, 20, (try tree.layout_of(leaves[2])).location);
    try testing.expectEqual(@as(f32, 20), (try tree.layout_of(lanes)).location.y);
    try testing.expectEqual(@as(f32, 0), (try tree.layout_of(leaves[3])).location.y);
}

// ---------------------------------------------------------------------------
// caching.rs
// ---------------------------------------------------------------------------

// Flexible tracks in a definite-width grid lanes container are sized from the items' minimum and
// min-content contributions only, so the items must not be measured for their max-content contribution.
test "measure count of a grid lanes item in definite flexible tracks" {
    var tree = Tree.init(testing.allocator);
    defer tree.deinit();
    var text = TestNodeContext.ahem_text("HH\u{200B}HH\u{200B}HH\u{200B}HH", .horizontal);
    const leaf = try tree.new_leaf_with_context(.{}, &text);
    const lanes = try tree.new_with_children(.{
        .display = .grid_lanes,
        .size = .{ .width = .length(100), .height = .auto },
        .grid_template_columns = &.{ fr(1), fr(1) },
    }, &.{leaf});
    try tree.compute_layout_with_measure(lanes, MAX_CONTENT, zafi.testing.fixture_measure_function);
    try expectSize(50, 20, (try tree.layout_of(leaf)).size);
    try testing.expectEqual(@as(usize, 3), text.count);
}

// ---------------------------------------------------------------------------
// detailed_grid_info.rs
// ---------------------------------------------------------------------------

// `Layout.order` reflects document order even when auto-placed items precede definitely placed items,
// and so do the recorded items (not the internal definite-first order).
test "grid lanes layout order and item info follow document order" {
    var tree = Tree.init(testing.allocator);
    defer tree.deinit();
    const auto_item = try tree.new_leaf(.{ .size = .{ .width = .auto, .height = .length(20) } });
    const definite_item = try tree.new_leaf(.{ .grid_column = .{ .start = .{ .line = 2 }, .end = .{ .line = 3 } }, .size = .{ .width = .auto, .height = .length(20) } });
    const root = try tree.new_with_children(.{
        .display = .grid_lanes,
        .size = .{ .width = .length(100), .height = .auto },
        .grid_template_columns = &.{ px(50), px(50) },
    }, &.{ auto_item, definite_item });
    try tree.compute_layout(root, MAX_CONTENT);
    try testing.expectEqual(@as(u32, 0), (try tree.layout_of(auto_item)).order);
    try testing.expectEqual(@as(u32, 1), (try tree.layout_of(definite_item)).order);
    const items = (try lanesInfo(&tree, root)).items;
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqual(zafi.compute.grid.DetailedGridLanesItemInfo{ .start = 1, .end = 2 }, items[0]);
    try testing.expectEqual(zafi.compute.grid.DetailedGridLanesItemInfo{ .start = 2, .end = 3 }, items[1]);
}

test "grid lanes keep document order beyond 65535 children" {
    var tree = Tree.init(testing.allocator);
    defer tree.deinit();
    const child_count = std.math.maxInt(u16) + 2;
    const children = try testing.allocator.alloc(NodeId, child_count);
    defer testing.allocator.free(children);
    for (children) |*child| child.* = try tree.new_leaf(.{ .size = .{ .width = .auto, .height = .length(1) } });
    const root = try tree.new_with_children(.{
        .display = .grid_lanes,
        .size = .{ .width = .length(10), .height = .auto },
        .grid_template_columns = &.{px(10)},
    }, children);
    try tree.compute_layout(root, MAX_CONTENT);
    for ([_]usize{ 0, 1, child_count - 2, child_count - 1 }) |index| {
        const l = try tree.layout_of(children[index]);
        try testing.expectEqual(@as(u32, @intCast(index)), l.order);
        try testing.expectEqual(@as(f32, @floatFromInt(index)), l.location.y);
    }
}

/// Lay out a grid lanes container holding a single 100px wide item that spans two columns,
/// and count its resolved columns.
fn intrinsicAutoRepeatColumnCount(width: f32, columns: []const Track) !usize {
    var tree = Tree.init(testing.allocator);
    defer tree.deinit();
    const item = try tree.new_leaf(.{ .grid_column = .{ .start = .{ .span = 2 }, .end = .auto }, .size = .{ .width = .length(100), .height = .length(20) } });
    const root = try tree.new_with_children(.{
        .display = .grid_lanes,
        .size = .{ .width = .length(width), .height = .auto },
        .grid_template_columns = columns,
    }, &.{item});
    try tree.compute_layout(root, MAX_CONTENT);
    const text = try (try lanesInfo(&tree, root)).grid_template_columns(testing.allocator, 1);
    defer testing.allocator.free(text);
    return std.mem.count(u8, text, " ") + 1;
}

// Each track of an intrinsic auto-repeat gets its own hypothetical size, even when another track of the
// repeat has the same sizing function. Here the item only makes the first track of the repeat 90px wide
// (when it also spans the 10px track), so two repetitions of 90px + 50px fit.
test "grid lanes intrinsic auto-repeat sizes tracks per repeat index" {
    const auto_track: TrackSize = .auto;
    try testing.expectEqual(@as(usize, 5), try intrinsicAutoRepeatColumnCount(300, &.{ px(10), .{ .repeat = .{ .count = .auto_fill, .tracks = &.{ auto_track, auto_track } } } }));
}

// The last track of the hypothetical track listing counts towards the size of its track of the repeat.
// Here it is the only one that the item makes 90px wide (when it also spans the 10px track), so only
// one repetition of 50px + 90px fits.
test "grid lanes intrinsic auto-repeat includes the last hypothetical track" {
    const tracks = [_]TrackSize{ TrackSize.from_min_max(.min_content, .min_content), TrackSize.from_min_max(.max_content, .max_content) };
    try testing.expectEqual(@as(usize, 3), try intrinsicAutoRepeatColumnCount(260, &.{ .{ .repeat = .{ .count = .auto_fill, .tracks = &tracks } }, px(10) }));
}

test "grid lanes info exposes only grid-axis tracks" {
    var tree = Tree.init(testing.allocator);
    defer tree.deinit();
    const item = try tree.new_leaf(.{ .size = .{ .width = .length(20), .height = .length(30) } });
    const column_root = try tree.new_with_children(.{
        .display = .grid_lanes,
        .size = .{ .width = .length(100), .height = .length(200) },
        .grid_template_columns = &.{ px(40), px(40) },
    }, &.{item});
    const row_item = try tree.new_leaf(.{ .size = .{ .width = .length(30), .height = .length(20) } });
    const row_root = try tree.new_with_children(.{
        .display = .grid_lanes,
        .grid_lanes_direction = .row,
        .size = .{ .width = .length(200), .height = .length(100) },
        .grid_template_rows = &.{ px(40), px(40) },
    }, &.{row_item});

    for ([_]NodeId{ column_root, row_root }, [_]geometry.AbsoluteAxis{ .horizontal, .vertical }) |root, axis| {
        try tree.compute_layout(root, MAX_CONTENT);
        const info = try lanesInfo(&tree, root);
        try testing.expectEqual(axis, info.grid_axis);
        try testing.expectEqual(axis == .vertical, info.rows() != null);
        try testing.expectEqual(axis == .horizontal, info.columns() != null);
        const rows = try info.grid_template_rows(testing.allocator, 1);
        defer testing.allocator.free(rows);
        const columns = try info.grid_template_columns(testing.allocator, 1);
        defer testing.allocator.free(columns);
        try testing.expectEqualStrings(if (axis == .vertical) "40px 40px" else "none", rows);
        try testing.expectEqualStrings(if (axis == .horizontal) "40px 40px" else "none", columns);
    }
}

// ---------------------------------------------------------------------------
// fit_content_calc.rs
// ---------------------------------------------------------------------------

/// `calc(10% + 100px)`
const calc_value: u64 align(8) = 0;

fn resolveCalc(_: ?*anyopaque, _: *const anyopaque, basis: f32) f32 {
    return 100 + 0.1 * basis;
}

// Chrome-verified: root width 150; the percentage resolves as 0 for the intrinsic size.
test "calc() margins and paddings keep their length part in intrinsic sizes" {
    const Case = struct { display: zafi.Display, child: Style };
    const calc_padding: @FieldType(Style, "padding") = .{ .left = .calc(&calc_value), .right = .length(0), .top = .length(0), .bottom = .length(0) };
    const cases = [_]Case{
        .{ .display = .block, .child = .{ .display = .block, .margin = .{ .left = .calc(&calc_value), .right = .length(0), .top = .length(0), .bottom = .length(0) } } },
        .{ .display = .block, .child = .{ .display = .block, .padding = calc_padding } },
        .{ .display = .flex, .child = .{ .display = .block, .padding = calc_padding } },
    };
    for (cases) |case| {
        var tree = Tree.init(testing.allocator);
        defer tree.deinit();
        tree.set_calc_resolver(.{ .func = resolveCalc });
        const leaf = try tree.new_leaf(.{ .display = .block, .size = .{ .width = .length(50), .height = .length(10) } });
        const child = try tree.new_with_children(case.child, &.{leaf});
        const root = try tree.new_with_children(.{ .display = case.display }, &.{child});
        try tree.compute_layout(root, MAX_CONTENT);
        try testing.expectEqual(@as(f32, 150), (try tree.layout_of(root)).size.width);
    }
}

// `src/util/resolve.rs`: calc_indefinite_basis
test "an indefinite basis resolves calc() as null or as its length part" {
    const resolve = zafi.util.resolve;
    var tree = Tree.init(testing.allocator);
    defer tree.deinit();
    tree.set_calc_resolver(.{ .func = resolveCalc });
    const scope = @import("compute/common/calc_scope.zig");
    const bound = scope.bind(Tree, &tree);
    defer scope.restore(bound);

    const lp = zafi.LengthPercentage.calc(&calc_value);
    const lpa = zafi.LengthPercentageAuto.calc(&calc_value);
    try testing.expectEqual(@as(?f32, null), resolve.maybe_resolve_length(lp, null));
    try testing.expectEqual(@as(?f32, null), resolve.maybe_resolve_auto(lpa, null));
    try testing.expectEqual(@as(f32, 100), resolve.resolve_or_zero_length(lp, null));
    try testing.expectEqual(@as(f32, 100), resolve.resolve_or_zero_auto(lpa, null));
    try testing.expectEqual(@as(f32, 0), resolve.resolve_or_zero_length(.percent(0.1), null));
    try testing.expectEqual(@as(f32, 0), resolve.resolve_or_zero_auto(.percent(0.1), null));
}

// ---------------------------------------------------------------------------
// floats.rs
// ---------------------------------------------------------------------------

fn blockStyle(width: f32, height: f32, float: zafi.Float) Style {
    return .{ .display = .block, .float = float, .size = .{ .width = .length(width), .height = .length(height) } };
}

// https://github.com/DioxusLabs/taffy/issues/1456: a box that resolves its own width (a table) only goes
// beside a float if its laid-out width fits there.
test "taffy#1456: a table only sits beside a float that leaves room for it" {
    const Case = struct { float_width: f32, x: f32, y: f32 };
    for ([_]Case{ .{ .float_width = 270, .x = 0, .y = 25 }, .{ .float_width = 300, .x = 0, .y = 25 }, .{ .float_width = 250, .x = 250, .y = 0 } }) |case| {
        var tree = Tree.init(testing.allocator);
        defer tree.deinit();
        const float = try tree.new_leaf(blockStyle(case.float_width, 25, .left));
        const cell = try tree.new_leaf(blockStyle(50, 20, .none));
        const table = try tree.new_with_children(.{ .display = .block, .item_is_table = true }, &.{cell});
        const root = try tree.new_with_children(.{ .display = .block, .size = .{ .width = .length(300), .height = .auto } }, &.{ float, table });
        try tree.compute_layout(root, MAX_CONTENT);
        const l = try tree.layout_of(table);
        try expectPoint(case.x, case.y, l.location);
        try testing.expectEqual(@as(f32, 50), l.size.width);
    }
}

test "a content slot after the last float segment is below the floats" {
    var context = zafi.compute.float.FloatContext.init(testing.allocator);
    defer context.deinit();
    context.set_width(200);
    _ = context.place_floated_box(1, .{ .width = 40, .height = 40 }, 0, .{ 0, 0 }, .left, .none);

    const beside = context.find_content_slot_with_height(0, 16, .{ 0, 0 }, .none, null);
    try testing.expectEqual([3]f32{ 40, 0, 160 }, [3]f32{ beside.x, beside.y, beside.width });
    const after_last = context.find_content_slot_with_height(0, 16, .{ 0, 0 }, .none, beside.segment_id);
    try testing.expect(after_last.segment_id == null);
    try testing.expectEqual([3]f32{ 0, 40, 200 }, [3]f32{ after_last.x, after_last.y, after_last.width });
}

// https://wpt.live/css/CSS2/floats-clear/floats-039.xht: a block-level replaced element sits beside a float
// if it fits and moves below it otherwise.
test "a replaced block avoids floats" {
    const Case = struct { width: f32, x: f32, y: f32 };
    for ([_]Case{ .{ .width = 50, .x = 100, .y = 0 }, .{ .width = 150, .x = 0, .y = 100 } }) |case| {
        var tree = Tree.init(testing.allocator);
        defer tree.deinit();
        const float = try tree.new_leaf(blockStyle(100, 100, .left));
        var replaced_style = blockStyle(case.width, 50, .none);
        replaced_style.item_is_replaced = true;
        const replaced = try tree.new_leaf(replaced_style);
        const root = try tree.new_with_children(.{ .display = .block, .size = .{ .width = .length(200), .height = .auto } }, &.{ float, replaced });
        try tree.compute_layout(root, MAX_CONTENT);
        try expectPoint(case.x, case.y, (try tree.layout_of(replaced)).location);
    }
}

// ---------------------------------------------------------------------------
// measure.rs: size-only flex runs agree with full layouts
// ---------------------------------------------------------------------------

fn expectFlexSize(node_style: Style, known: geometry.Size(?f32), axis: RequestedAxis, expected: geometry.Size(f32)) !void {
    for ([_]bool{ false, true }) |empty| {
        for ([_]zafi.tree.layout.RunMode{ .perform_layout, .compute_size }) |run_mode| {
            var tree = Tree.init(testing.allocator);
            defer tree.deinit();
            const child = try tree.new_leaf(.{});
            const root = try tree.new_with_children(node_style, if (empty) &.{} else &.{child});
            var inputs = LayoutInput.HIDDEN;
            inputs.run_mode = run_mode;
            inputs.known_dimensions = known;
            if (run_mode == .compute_size) inputs.axis = axis;
            var size = (try zafi.compute_flexbox_layout(Tree, &tree, root, inputs)).size;
            switch (axis) {
                .both => {},
                .horizontal => size.height = 0,
                .vertical => size.width = 0,
            }
            try testing.expectEqual(expected, size);
        }
    }
}

test "a known flex cross size obeys min, max and the padding + border floor" {
    const scroll_x: @FieldType(Style, "overflow") = .{ .x = .scroll, .y = .visible };
    const Case = struct { style: Style, known: f32, expected: f32 };
    const zero = zafi.LengthPercentage.length(0);
    const top: f32 = 2.1;
    const bottom: f32 = 10.2;
    const cases = [_]Case{
        .{ .style = .{ .min_size = .{ .width = .auto(), .height = .length(30) } }, .known = 20, .expected = 30 },
        .{ .style = .{ .max_size = .{ .width = .auto(), .height = .length(30) } }, .known = 40, .expected = 30 },
        .{ .style = .{
            .padding = .{ .left = zero, .right = zero, .top = .length(15), .bottom = zero },
            .border = .{ .left = zero, .right = zero, .top = zero, .bottom = .length(10) },
            .overflow = scroll_x,
            .scrollbar_width = 6,
        }, .known = 20, .expected = 25 },
        .{ .style = .{
            .padding = .{ .left = zero, .right = zero, .top = .length(top), .bottom = zero },
            .border = .{ .left = zero, .right = zero, .top = zero, .bottom = .length(bottom) },
            .overflow = scroll_x,
            .scrollbar_width = 6,
        }, .known = 10, .expected = top + bottom },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |empty| for ([_]zafi.tree.layout.RunMode{ .perform_layout, .compute_size }) |run_mode| {
            var tree = Tree.init(testing.allocator);
            defer tree.deinit();
            const child = try tree.new_leaf(.{});
            const root = try tree.new_with_children(case.style, if (empty) &.{} else &.{child});
            var inputs = LayoutInput.HIDDEN;
            inputs.run_mode = run_mode;
            inputs.known_dimensions = .{ .width = 100, .height = case.known };
            const size = (try zafi.compute_flexbox_layout(Tree, &tree, root, inputs)).size;
            try testing.expectEqual(@as(f32, 100), size.width);
            // Taffy asserts its own rounding, `2.1 + (10.2 + 6) - 6`; the last bits are not significant.
            try testing.expectApproxEqAbs(case.expected, size.height, 1e-5);
        };
    }
}

test "a horizontal-only flex cross size obeys its constraints" {
    try expectFlexSize(
        .{ .flex_direction = .column, .min_size = .{ .width = .length(30), .height = .auto() } },
        .{ .width = 20, .height = null },
        .horizontal,
        .{ .width = 30, .height = 0 },
    );
}

test "a known fractional flex main size is not reconstructed from the inner size" {
    const padding: @FieldType(Style, "padding") = .{ .left = .length(2.1), .right = .length(0), .top = .length(2.1), .bottom = .length(0) };
    try expectFlexSize(
        .{ .flex_direction = .row, .size = .{ .width = .length(12.3), .height = .length(100) }, .padding = padding },
        NONE,
        .both,
        .{ .width = 12.3, .height = 100 },
    );
    try expectFlexSize(
        .{ .flex_direction = .column, .size = .{ .width = .length(100), .height = .length(12.3) }, .padding = padding },
        NONE,
        .both,
        .{ .width = 100, .height = 12.3 },
    );
}

// ---------------------------------------------------------------------------
// src/compute/leaf.rs unit tests
// ---------------------------------------------------------------------------

const LeafMeasure = struct {
    size: geometry.Size(f32),
    called: bool = false,

    fn measure(context: ?*anyopaque, _: geometry.Size(?f32), _: geometry.Size(zafi.AvailableSpace)) geometry.Size(f32) {
        const self: *LeafMeasure = @ptrCast(@alignCast(context.?));
        self.called = true;
        return self.size;
    }
};

fn expectLeafSize(node_style: Style, known: geometry.Size(?f32), measured: geometry.Size(f32), expected: geometry.Size(f32), measure_for_size: bool) !void {
    for ([_]zafi.tree.layout.RunMode{ .compute_size, .perform_layout }) |run_mode| {
        var inputs = LayoutInput.HIDDEN;
        inputs.run_mode = run_mode;
        inputs.known_dimensions = known;
        var context = LeafMeasure{ .size = measured };
        const output = zafi.compute_leaf_layout(inputs, &node_style, &context, LeafMeasure.measure);
        try testing.expectEqual(expected, output.size);
        try testing.expectEqual(run_mode == .perform_layout or measure_for_size, context.called);
    }
}

fn wh(width: f32, height: f32) geometry.Size(f32) {
    return .{ .width = width, .height = height };
}

test "leaf aspect ratio preserves independently definite axes" {
    const sized = Style{ .size = .{ .width = .length(100), .height = .length(20) }, .aspect_ratio = 2 };
    try expectLeafSize(sized, NONE, wh(0, 0), wh(100, 20), false);
    try expectLeafSize(sized, .{ .width = 120, .height = null }, wh(0, 0), wh(120, 20), false);
    try expectLeafSize(.{ .aspect_ratio = 2 }, .{ .width = 100, .height = 20 }, wh(0, 0), wh(100, 20), false);
}

test "leaf aspect ratio uses the clamped source and the content box for an auto height" {
    const zero = zafi.LengthPercentage.length(0);
    var s = Style{
        .box_sizing = .content_box,
        .size = .{ .width = .length(80), .height = .auto },
        .padding = .{ .left = zero, .right = .length(20), .top = zero, .bottom = zero },
        .border = .{ .left = zero, .right = zero, .top = .length(4), .bottom = zero },
        .aspect_ratio = 2,
    };
    try expectLeafSize(s, NONE, wh(0, 0), wh(100, 44), false);
    try expectLeafSize(s, .{ .width = 140, .height = null }, wh(0, 0), wh(140, 64), false);
    s.max_size = .{ .width = .length(60), .height = .auto() };
    try expectLeafSize(s, NONE, wh(0, 0), wh(80, 34), false);
}

test "leaf aspect ratio respects max-height on either side of the transfer" {
    var s = Style{ .size = .{ .width = .auto, .height = .length(100) }, .max_size = .{ .width = .auto(), .height = .length(25) }, .aspect_ratio = 2 };
    try expectLeafSize(s, NONE, wh(0, 0), wh(50, 25), false);
    s.size = .{ .width = .length(100), .height = .auto };
    try expectLeafSize(s, NONE, wh(0, 0), wh(100, 25), false);
}

test "leaf aspect ratio accounts for content when both style axes are auto" {
    var s = Style{ .aspect_ratio = 2 };
    try expectLeafSize(s, NONE, wh(100, 10), wh(100, 50), true);
    try expectLeafSize(s, .{ .width = 100, .height = null }, wh(120, 80), wh(100, 80), true);
    s.max_size = .{ .width = .auto(), .height = .length(25) };
    try expectLeafSize(s, .{ .width = 100, .height = null }, wh(0, 0), wh(100, 25), true);
}

// Not from Taffy: zafi ignored fixed top margins here while the grid's width was indefinite.
test "grid baseline shims count length margins when the container width is indefinite" {
    var tree = Tree.init(testing.allocator);
    defer tree.deinit();
    var contexts = [_]BaselineContext{
        .{ .size = .{ .width = 20, .height = 20 }, .baseline_y = 10 },
        .{ .size = .{ .width = 20, .height = 20 }, .baseline_y = 10 },
    };
    const zero = zafi.LengthPercentageAuto.length(0);
    const a = try tree.new_leaf_with_context(.{ .margin = .{ .left = zero, .right = zero, .top = .length(15), .bottom = zero } }, &contexts[0]);
    const b = try tree.new_leaf_with_context(.{}, &contexts[1]);
    const root = try tree.new_with_children(.{
        .display = .grid,
        .align_items = zafi.AlignItems.BASELINE,
        .grid_template_columns = &.{ px(20), px(20) },
    }, &.{ a, b });
    try tree.compute_layout_with_measure(root, MAX_CONTENT, BaselineContext.measure);
    try testing.expectEqual(@as(f32, 15), (try tree.layout_of(a)).location.y);
    try testing.expectEqual(@as(f32, 15), (try tree.layout_of(b)).location.y);
    try testing.expectEqual(@as(f32, 35), (try tree.layout_of(root)).size.height);
}

// Not from Taffy (which shares the bug): the relayout reused a cached block that had placed a float,
// so the float was missing from the flow root's context and its sibling moved up under it.
test "relayout keeps floats placed by a cached block child" {
    var tree = Tree.init(testing.allocator);
    defer tree.deinit();
    const zero = zafi.LengthPercentage.length(0);
    const float = try tree.new_leaf(.{ .display = .block, .float = .left, .padding = .{ .left = .length(14), .right = zero, .top = .length(12), .bottom = zero } });
    const block = try tree.new_with_children(.{ .display = .block, .aspect_ratio = 2 }, &.{float});
    const avoids_float = try tree.new_leaf(.{ .padding = .{ .left = .length(5), .right = zero, .top = zero, .bottom = zero } });
    const flow_root = try tree.new_with_children(.{ .display = .flow_root }, &.{ block, avoids_float });
    const other = try tree.new_leaf(.{ .size = .{ .width = .length(3), .height = .auto } });
    const root = try tree.new_with_children(.{}, &.{ other, flow_root });
    try tree.compute_layout(root, .{ .width = .max_content, .height = .min_content });

    try tree.set_style(other, .{});
    const space: geometry.Size(zafi.AvailableSpace) = .{ .width = .{ .definite = 500 }, .height = .max_content };
    try tree.compute_layout(root, space);
    const incremental = (try tree.layout_of(avoids_float)).location;
    tree.mark_all_dirty();
    try tree.compute_layout(root, space);
    try testing.expectEqual((try tree.layout_of(avoids_float)).location, incremental);
    try expectPoint(0, 12, incremental);
}
