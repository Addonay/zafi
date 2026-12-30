//! Computes size using styles and measure functions.
//!
//! Direct port of Taffy's `src/compute/leaf.rs`. Keep the order of operations
//! visible: resolve edge values, select sizing mode, reserve scroll gutters,
//! build available_space-space constraints, invoke the measure callback, then clamp
//! and apply aspect ratio. Do not move style resolution into the caller: the
//! same leaf function is used by flex, grid, block and absolute layout.

const std = @import("std");
const geometry = @import("../geometry.zig");
const style = @import("../style/root.zig");
const AvailableSpace = @import("../style/available_space.zig").AvailableSpace;
const layout = @import("../tree/layout.zig");
const scrollable_overflow = @import("common/scrollable_overflow.zig");
const math = @import("../util/math.zig");

/// Rust's measure closure `FnOnce(Size<Option<f32>>, Size<AvailableSpace>) -> Size<f32>`
/// expressed as a context pointer plus function pointer.
pub const SizeMeasureFunc = *const fn (
    context: ?*anyopaque,
    known_dimensions: geometry.Size(?f32),
    available_space: geometry.Size(AvailableSpace),
) geometry.Size(f32);

const F32Size = geometry.Size(f32);
const OptionalSize = geometry.Size(?f32);

const zero_length_bits: u64 = style.compact_length.CompactLength.length(0).bits;

inline fn rectIsAllZero(r: geometry.Rect(style.dimension.LengthPercentage)) bool {
    return ((r.left.value.bits ^ zero_length_bits) |
        (r.right.value.bits ^ zero_length_bits) |
        (r.top.value.bits ^ zero_length_bits) |
        (r.bottom.value.bits ^ zero_length_bits)) == 0;
}

/// Compute a leaf's output from a Taffy-style input and a size callback.
pub inline fn compute_leaf_layout(
    inputs: layout.LayoutInput,
    node_style: anytype,
    context: ?*anyopaque,
    measure_function: ?SizeMeasureFunc,
) layout.LayoutOutput {
    return computeLeafLayout(inputs, style.view.of(node_style), context, measure_function, true);
}

/// Specialised leaf layout when no measure callback is installed (common case).
pub fn compute_leaf_layout_unmeasured(
    inputs: layout.LayoutInput,
    node_style: anytype,
) layout.LayoutOutput {
    return computeLeafLayout(inputs, style.view.of(node_style), null, null, false);
}

/// Resolved constraints for the preferred and used sizes of a leaf.
const LeafSizing = struct {
    /// Minimum border-box size.
    min_size: OptionalSize,
    /// Maximum border-box size.
    max_size: OptionalSize,
    /// Padding and border floor, even if it exceeds the maximum.
    padding_border: F32Size,
    /// Inset to the box that the aspect ratio applies to.
    box_sizing_adjustment: F32Size,
    /// Preferred width-to-height ratio.
    aspect_ratio: ?f32,

    /// Merge caller and style dimensions, then transfer a styled size to an unresolved axis.
    inline fn preferred_size(self: *const LeafSizing, known_dimensions: OptionalSize, style_size: OptionalSize) OptionalSize {
        var size = optionalOr(known_dimensions, style_size);
        const ratio = self.aspect_ratio orelse return size;
        if (size.height == null and style_size.width != null) {
            size.height = self.height_from_width(self.clamp_width(size.width.?), ratio);
        } else if (size.width == null and style_size.height != null) {
            const height = self.clamp_height(size.height.?) - self.box_sizing_adjustment.height;
            size.width = height * ratio + self.box_sizing_adjustment.width;
        }
        return size;
    }

    /// Resolve the final border-box size, including a ratio floor for measured height.
    inline fn used_size(self: *const LeafSizing, preferred: OptionalSize, measured: F32Size) F32Size {
        const width = self.clamp_width(preferred.width orelse measured.width);
        var height = preferred.height orelse measured.height;
        if (self.aspect_ratio) |ratio| {
            if (preferred.height == null) height = math.f32_max(height, self.height_from_width(width, ratio));
        }
        return .{ .width = width, .height = self.clamp_height(height) };
    }

    inline fn clamp_width(self: *const LeafSizing, width: f32) f32 {
        return math.f32_max(math.f32_maybe_clamp(width, self.min_size.width, self.max_size.width), self.padding_border.width);
    }

    inline fn clamp_height(self: *const LeafSizing, height: f32) f32 {
        return math.f32_max(math.f32_maybe_clamp(height, self.min_size.height, self.max_size.height), self.padding_border.height);
    }

    /// Transfer width to height in the box-sizing basis.
    inline fn height_from_width(self: *const LeafSizing, width: f32, ratio: f32) f32 {
        return (width - self.box_sizing_adjustment.width) / ratio + self.box_sizing_adjustment.height;
    }
};

inline fn computeLeafLayout(
    inputs: layout.LayoutInput,
    node_style: anytype,
    context: ?*anyopaque,
    measure_function: ?SizeMeasureFunc,
    comptime has_measure: bool,
) layout.LayoutOutput {
    const known_dimensions = inputs.known_dimensions;
    const parent_size = inputs.parent_size;
    const raw_padding = node_style.get(.padding);
    const raw_border = node_style.get(.border);
    const pb_zero = rectIsAllZero(raw_padding) and rectIsAllZero(raw_border);

    // Fast path for unmeasured content-sized leaves with zero padding/border
    // (hits both measure and final-layout passes for flex items).
    if (comptime !has_measure) {
        if (inputs.sizing_mode == .content_size and pb_zero) {
            const overflow = node_style.get(.overflow);
            const is_scroll_container = overflow.x.is_scroll_container() or overflow.y.is_scroll_container();
            const is_rtl = node_style.get(.direction) == .rtl;
            if (!is_scroll_container and !is_rtl) {
                const clamped_w = math.f32_max(known_dimensions.width orelse 0, 0);
                const clamped_h = math.f32_max(known_dimensions.height orelse 0, 0);
                const collapses = node_style.is_block() and
                    !node_style.get(.position).is_out_of_flow() and
                    !node_style.get(.contain).establishes_independent_formatting_context() and
                    clamped_h == 0;
                return .{
                    .size = .{ .width = clamped_w, .height = clamped_h },
                    .scrollable_overflow_rect = .ZERO,
                    .baselines = .none,
                    .top_margin = .zero,
                    .bottom_margin = .zero,
                    .margins_can_collapse_through = collapses,
                };
            }
        }
    }

    // Both horizontal and vertical percentage padding/borders resolve against
    // the container's inline size (i.e. width), per CSS.
    const padding = if (pb_zero) geometry.RECT_F32_ZERO else resolveLengthEdges(raw_padding, parent_size.width);
    const border = if (pb_zero) geometry.RECT_F32_ZERO else resolveLengthEdges(raw_border, parent_size.width);
    const padding_border = if (pb_zero) geometry.RECT_F32_ZERO else addRect(padding, border);
    const pb_sum = if (pb_zero) F32Size{ .width = 0, .height = 0 } else F32Size{ .width = padding_border.horizontal_axis_sum(), .height = padding_border.vertical_axis_sum() };
    const box_sizing_adjustment = if (!pb_zero and node_style.get(.box_sizing) == .content_box) pb_sum else F32Size{ .width = 0, .height = 0 };

    // Resolve preferred/min/max sizes. In ContentSize mode size styles are ignored.
    var style_size: OptionalSize = .{ .width = null, .height = null };
    var node_min_size: OptionalSize = undefined;
    var node_max_size: OptionalSize = undefined;
    var aspect_ratio: ?f32 = null;
    switch (inputs.sizing_mode) {
        .content_size => {
            node_min_size = .{ .width = null, .height = null };
            node_max_size = .{ .width = null, .height = null };
        },
        .inherent_size => {
            aspect_ratio = node_style.get(.aspect_ratio);
            style_size = addSize(resolveDimensionSize(node_style.get(.size), parent_size), box_sizing_adjustment);
            const style_min_size = addSize(applyAspectRatio(resolveAutoSize(node_style.get(.min_size), parent_size), aspect_ratio), box_sizing_adjustment);
            const style_max_size = addSize(resolveAutoSize(node_style.get(.max_size), parent_size), box_sizing_adjustment);
            node_min_size = style_min_size;
            node_max_size = style_max_size;
        },
    }
    const sizing = LeafSizing{
        .min_size = node_min_size,
        .max_size = node_max_size,
        .padding_border = pb_sum,
        .box_sizing_adjustment = box_sizing_adjustment,
        .aspect_ratio = aspect_ratio,
    };
    const node_size = sizing.preferred_size(known_dimensions, style_size);

    // Scrollbar gutters reserve transposed space: a vertical scrollbar needs
    // horizontal room, and vice versa.
    const scrollbar_gutter = geometry.Point(f32){
        .x = if (node_style.get(.overflow).y == .scroll) node_style.get(.scrollbar_width) else 0,
        .y = if (node_style.get(.overflow).x == .scroll) node_style.get(.scrollbar_width) else 0,
    };
    var content_box_inset = padding_border;
    content_box_inset.right += scrollbar_gutter.x;
    content_box_inset.bottom += scrollbar_gutter.y;

    const has_styles_preventing_being_collapsed_through = !node_style.is_block() or
        node_style.get(.overflow).x.is_scroll_container() or
        node_style.get(.overflow).y.is_scroll_container() or
        node_style.get(.position).is_out_of_flow() or
        node_style.get(.contain).establishes_independent_formatting_context() or
        padding.top > 0 or
        padding.bottom > 0 or
        border.top > 0 or
        border.bottom > 0 or
        (node_size.height orelse 0) > 0 or
        (node_min_size.height orelse 0) > 0;

    // Return early if both width and height are known.
    if (inputs.run_mode == .compute_size and has_styles_preventing_being_collapsed_through) {
        if (node_size.width != null and node_size.height != null) {
            return layout.LayoutOutput.from_sizes(sizing.used_size(node_size, .{ .width = 0, .height = 0 }));
        }
    }

    const measured_size: F32Size = if (comptime has_measure) blk: {
        if (measure_function) |function| {
            const content_inset_sum = F32Size{ .width = content_box_inset.horizontal_axis_sum(), .height = content_box_inset.vertical_axis_sum() };
            const available_space = geometry.Size(AvailableSpace){
                .width = availableForAxis(node_size.width, inputs.available_space.width, node_min_size.width, node_max_size.width, content_inset_sum.width),
                .height = availableForAxis(node_size.height, inputs.available_space.height, node_min_size.height, node_max_size.height, content_inset_sum.height),
            };
            const measure_known = if (inputs.run_mode == .compute_size) known_dimensions else OptionalSize{ .width = null, .height = null };
            break :blk function(context, measure_known, available_space);
        }
        break :blk .{ .width = 0, .height = 0 };
    } else .{ .width = 0, .height = 0 };

    const maxed_size = sizing.used_size(node_size, .{
        .width = measured_size.width + content_box_inset.horizontal_axis_sum(),
        .height = measured_size.height + content_box_inset.vertical_axis_sum(),
    });

    const is_scroll_container = node_style.get(.overflow).x.is_scroll_container() or node_style.get(.overflow).y.is_scroll_container();
    const is_rtl = node_style.get(.direction) == .rtl;
    const start_padding = if (is_rtl) padding.right else padding.left;
    const end_padding = if (is_rtl) padding.left else padding.right;
    // Physical coordinates in the client area; RTL content ends at the right edge (Taffy c256056)
    const client_width = @max(maxed_size.width - border.left - border.right - scrollbar_gutter.x, 0);
    const content_end = start_padding + measured_size.width + (if (is_scroll_container) end_padding else 0);
    const scrollable_overflow_rect = scrollable_overflow.finalize_scrollable_overflow(.{
        .left = if (is_rtl) @min(client_width - content_end, 0) else 0,
        .right = if (is_rtl) client_width else content_end,
        .top = 0,
        .bottom = padding.top + measured_size.height + (if (is_scroll_container) padding.bottom else 0),
    }, .{
        .width = maxed_size.width - border.left - border.right - scrollbar_gutter.x,
        .height = maxed_size.height - border.top - border.bottom - scrollbar_gutter.y,
    }, .{ .x = is_rtl, .y = false }, is_scroll_container);

    return .{
        .size = maxed_size,
        .scrollable_overflow_rect = scrollable_overflow_rect,
        .baselines = .none,
        .top_margin = .zero,
        .bottom_margin = .zero,
        .margins_can_collapse_through = !has_styles_preventing_being_collapsed_through and maxed_size.height == 0 and measured_size.height == 0,
    };
}

/// A definite `space` is the space available to the node's border box: the
/// caller has already subtracted the node's margins from it.
fn availableForAxis(preferred: ?f32, space: AvailableSpace, minimum: ?f32, maximum: ?f32, inset_sum: f32) AvailableSpace {
    return mapDefinite(if (preferred) |value| .{ .definite = value } else space, minimum, maximum, inset_sum);
}

fn mapDefinite(space: AvailableSpace, minimum: ?f32, maximum: ?f32, inset_sum: f32) AvailableSpace {
    return switch (space) {
        .definite => |value| .{ .definite = math.f32_maybe_clamp(value, minimum, maximum) - inset_sum },
        .min_content => .min_content,
        .max_content => .max_content,
    };
}

inline fn resolveLengthEdges(value: geometry.Rect(style.dimension.LengthPercentage), basis: ?f32) geometry.Rect(f32) {
    const resolved_basis = basis orelse 0;
    return .{ .left = value.left.resolve(resolved_basis), .right = value.right.resolve(resolved_basis), .top = value.top.resolve(resolved_basis), .bottom = value.bottom.resolve(resolved_basis) };
}

inline fn resolveAutoEdges(value: geometry.Rect(style.dimension.LengthPercentageAuto), basis: ?f32) geometry.Rect(?f32) {
    return .{ .left = value.left.resolve_to_option(basis), .right = value.right.resolve_to_option(basis), .top = value.top.resolve_to_option(basis), .bottom = value.bottom.resolve_to_option(basis) };
}

inline fn resolveDimensionSize(value: geometry.Size(style.dimension.Dimension), parent: geometry.Size(?f32)) OptionalSize {
    return .{ .width = value.width.resolve(parent.width), .height = value.height.resolve(parent.height) };
}

inline fn resolveAutoSize(value: geometry.Size(style.dimension.LengthPercentageAuto), parent: geometry.Size(?f32)) OptionalSize {
    return .{ .width = value.width.resolve_to_option(parent.width), .height = value.height.resolve_to_option(parent.height) };
}

inline fn resolveOrZero(value: geometry.Rect(style.dimension.LengthPercentageAuto), basis: ?f32) geometry.Rect(f32) {
    return .{
        .left = value.left.resolve_to_option(basis orelse 0) orelse 0,
        .right = value.right.resolve_to_option(basis orelse 0) orelse 0,
        .top = value.top.resolve_to_option(basis orelse 0) orelse 0,
        .bottom = value.bottom.resolve_to_option(basis orelse 0) orelse 0,
    };
}

fn optionalOr(a: OptionalSize, b: OptionalSize) OptionalSize {
    return .{ .width = a.width orelse b.width, .height = a.height orelse b.height };
}

fn addSize(value: OptionalSize, add: F32Size) OptionalSize {
    return .{ .width = if (value.width) |v| v + add.width else null, .height = if (value.height) |v| v + add.height else null };
}

fn applyAspectRatio(value: OptionalSize, ratio: ?f32) OptionalSize {
    if (ratio) |r| {
        if (value.width) |width| {
            if (value.height == null) return .{ .width = width, .height = width / r };
        }
        if (value.height) |height| {
            if (value.width == null) return .{ .width = height * r, .height = height };
        }
    }
    return value;
}

fn addRect(a: geometry.Rect(f32), b: geometry.Rect(f32)) geometry.Rect(f32) {
    return .{ .left = a.left + b.left, .right = a.right + b.right, .top = a.top + b.top, .bottom = a.bottom + b.bottom };
}

test "leaf sizing resolves known and measured axes" {
    const testing = std.testing;
    const input = layout.LayoutInput{
        .run_mode = .perform_layout,
        .sizing_mode = .inherent_size,
        .axis = .both,
        .known_dimensions = .{ .width = null, .height = null },
        .known_dimensions_are_definite = .{ .width = true, .height = true },
        .parent_size = .{ .width = 100, .height = 100 },
        .available_space = .{ .width = .{ .definite = 100 }, .height = .{ .definite = 100 } },
        .vertical_margins_are_collapsible = .{ .start = false, .end = false },
    };
    const node_style = style.Style{ .size = .{ .width = style.dimension.Dimension.length(30), .height = style.dimension.Dimension.length(20) } };
    const result = compute_leaf_layout(input, &node_style, null, null);
    try testing.expectEqual(@as(f32, 30), result.size.width);
    try testing.expectEqual(@as(f32, 20), result.size.height);
}

test "leaf min overrides max and respects padding floor" {
    const testing = std.testing;
    const input = layout.LayoutInput{
        .run_mode = .perform_layout,
        .sizing_mode = .inherent_size,
        .axis = .both,
        .known_dimensions = .{ .width = null, .height = null },
        .known_dimensions_are_definite = .{ .width = true, .height = true },
        .parent_size = .{ .width = 100, .height = 100 },
        .available_space = .{ .width = .{ .definite = 100 }, .height = .{ .definite = 100 } },
        .vertical_margins_are_collapsible = .{ .start = false, .end = false },
    };
    const node_style = style.Style{
        .size = .{ .width = style.dimension.Dimension.length(20), .height = style.dimension.Dimension.length(20) },
        .min_size = .{ .width = style.dimension.LengthPercentageAuto.length(100), .height = style.dimension.LengthPercentageAuto.auto() },
        .max_size = .{ .width = style.dimension.LengthPercentageAuto.length(10), .height = style.dimension.LengthPercentageAuto.auto() },
    };
    const result = compute_leaf_layout(input, &node_style, null, null);
    try testing.expectEqual(@as(f32, 100), result.size.width);
}

test "zero-height block leaves expose collapsible margins" {
    const testing = std.testing;
    const input = layout.LayoutInput{
        .run_mode = .perform_layout,
        .sizing_mode = .inherent_size,
        .axis = .both,
        .known_dimensions = .{ .width = null, .height = null },
        .known_dimensions_are_definite = .{ .width = true, .height = true },
        .parent_size = .{ .width = 100, .height = 100 },
        .available_space = .{ .width = .{ .definite = 100 }, .height = .{ .definite = 100 } },
        .vertical_margins_are_collapsible = .{ .start = true, .end = true },
    };
    const node_style = style.Style{
        .display = .block,
        .margin = .{ .left = style.dimension.LengthPercentageAuto.zero(), .right = style.dimension.LengthPercentageAuto.zero(), .top = style.dimension.LengthPercentageAuto.length(5), .bottom = style.dimension.LengthPercentageAuto.length(7) },
    };
    const result = compute_leaf_layout(input, &node_style, null, null);
    try testing.expect(result.margins_can_collapse_through);
    try testing.expectEqual(@as(f32, 0), result.top_margin.resolve());
    try testing.expectEqual(@as(f32, 0), result.bottom_margin.resolve());
}
