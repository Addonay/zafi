//! Direct port of Taffy's `compute/grid/types/grid_item.rs`.
//!
//! A `GridItem` captures the parts of a grid child's style that the track
//! sizing algorithm needs, plus the per-run intrinsic contribution caches.
//! The intrinsic contribution methods call back into the layout tree_ref through
//! the same measure APIs used by Taffy's `LayoutPartialTreeExt`.

const std = @import("std");
const geometry = @import("../../../geometry.zig");
const style = @import("../../../style/root.zig");
const AvailableSpace = @import("../../../style/available_space.zig").AvailableSpace;
const math = @import("../../../util/math.zig");
const sizing_keyword = @import("../../common/sizing_keyword.zig");
const NodeId = @import("../../../tree/node.zig").NodeId;
const layout = @import("../../../tree/layout.zig");
const tree_layout = layout;
const coordinates = @import("coordinates.zig");
const grid_track = @import("grid_track.zig");
const LayoutTree = @import("../../../tree/interfaces.zig").LayoutTree;

pub const OriginZeroLine = coordinates.OriginZeroLine;
pub const GridTrack = grid_track.GridTrack;

/// Comptime selector for the other-axis track size estimate passed into track
/// sizing (replaces a runtime function pointer per track in inner loops).
pub const TrackSizeEstimateMode = enum {
    max_definite,
    base_size,

    pub inline fn estimate(comptime self: TrackSizeEstimateMode, track: *const GridTrack, parent_size: ?f32) ?f32 {
        return switch (self) {
            .max_definite => track.max_track_sizing_function.definite_value(parent_size),
            .base_size => track.base_size,
        };
    }
};

const zero_length_bits: u64 = style.compact_length.CompactLength.length(0).bits;
const auto_lpa_bits: u64 = style.compact_length.CompactLength.auto().bits;

inline fn lpRectIsZero(r: geometry.Rect(style.dimension.LengthPercentage)) bool {
    return ((r.left.value.bits ^ zero_length_bits) |
        (r.right.value.bits ^ zero_length_bits) |
        (r.top.value.bits ^ zero_length_bits) |
        (r.bottom.value.bits ^ zero_length_bits)) == 0;
}

inline fn lpaRectIsZero(r: geometry.Rect(style.dimension.LengthPercentageAuto)) bool {
    return ((r.left.value.bits ^ zero_length_bits) |
        (r.right.value.bits ^ zero_length_bits) |
        (r.top.value.bits ^ zero_length_bits) |
        (r.bottom.value.bits ^ zero_length_bits)) == 0;
}

pub const TrackRange = struct { start: usize, end: usize };

/// An in-flow grid child together with its index in the container's full child list.
///
/// `source_order` is the document child index (not the index within the filtered
/// in-flow list), so `GridItem.source_order` can be matched against `child_count`
/// iterations when interleaving out-of-flow candidates in document order.
pub const InFlowChild = struct {
    node: NodeId,
    source_order: u32,
};

/// The known_dimensions computed for a grid item for a given grid area size.
pub const KnownDimensionsCacheEntry = struct {
    grid_area_size: geometry.Size(?f32),
    known_dimensions: geometry.Size(?f32),
};

pub const GridItem = struct {
    /// The id of the node that this item represents
    node: NodeId,

    /// The order of the item in the children array. Track sizing sorts items;
    /// this field allows sorting back to original order for final positioning.
    source_order: u32,

    /// The item's definite row-start and row-end in origin-zero coordinates
    row: geometry.Line(OriginZeroLine),
    /// The item's definite column-start and column-end in origin-zero coordinates
    column: geometry.Line(OriginZeroLine),

    /// Is it a compressible replaced element (replaced element or form control)?
    is_compressible_replaced: bool,
    /// Is it a replaced element proper? `normal` alignment does not stretch it.
    is_replaced: bool,
    /// The item's overflow style
    overflow: geometry.Point(style.Overflow),
    /// The item's box_sizing style
    box_sizing: style.BoxSizing,
    /// The item's size style
    size: geometry.Size(style.dimension.Dimension),
    /// The item's min_size style
    min_size: geometry.Size(style.dimension.LengthPercentageAuto),
    /// The item's max_size style
    max_size: geometry.Size(style.dimension.LengthPercentageAuto),
    /// The item's aspect_ratio style
    aspect_ratio: ?f32,
    /// The item's padding style
    padding: geometry.Rect(style.dimension.LengthPercentage),
    /// The item's border style
    border: geometry.Rect(style.dimension.LengthPercentage),
    /// The item's margin style
    margin: geometry.Rect(style.dimension.LengthPercentageAuto),
    /// The item's align_self property, or the parent's align_items property if not set
    align_self: style.alignment.AlignSelf,
    /// The item's justify_self property, or the parent's justify_items property if not set
    justify_self: style.alignment.JustifySelf,
    /// The item's first baseline (horizontal)
    baseline: ?f32 = null,
    /// Shim for baseline alignment that acts like an extra top margin
    baseline_shim: f32 = 0,
    /// Whether any of the item's box lengths above (size, min/max size, padding,
    /// border, margin) is a `calc()` value. The hot sizing methods are
    /// specialised on it so calc-free items run calc-free code.
    has_calc: bool = false,
    /// True when all four margins are literal `0px` (used to skip margin
    /// resolution when `baseline_shim == 0`).
    has_zero_margins: bool = false,
    /// True when both width and height are fixed `px` lengths, min/max sizes
    /// are `auto`, padding/border are `0px`, and `aspect_ratio == null`.
    /// `known_dimensions` and `minimum_contribution` then reduce to a direct
    /// load of `size`.
    fixed_border_box_size: bool = false,

    /// The item's definite row-start and row-end as indexes into the GridTrackVec
    row_indexes: geometry.Line(u16),
    /// The item's definite column-start and column-end as indexes into the GridTrackVec
    column_indexes: geometry.Line(u16),

    /// Whether the item crosses a flexible row
    crosses_flexible_row: bool = false,
    /// Whether the item crosses a flexible column
    crosses_flexible_column: bool = false,
    /// Whether the item crosses an intrinsic row
    crosses_intrinsic_row: bool = false,
    /// Whether the item crosses an intrinsic column
    crosses_intrinsic_column: bool = false,

    // Caches for intrinsic size computation. These caches are only valid for
    // a single run of the track-sizing algorithm.
    grid_area_size_cache: ?geometry.Size(?f32) = null,
    /// The known_dimensions passed to the child when computing its intrinsic
    /// contributions, with the grid area size they were computed for. Must be
    /// cleared whenever `baseline_shim` changes.
    known_dimensions_cache: ?KnownDimensionsCacheEntry = null,
    min_content_contribution_cache: geometry.Size(?f32) = .{ .width = null, .height = null },
    minimum_contribution_cache: geometry.Size(?f32) = .{ .width = null, .height = null },
    max_content_contribution_cache: geometry.Size(?f32) = .{ .width = null, .height = null },

    /// Final y position. Used to compute baseline alignment for the container.
    y_position: f32 = 0,
    /// Final height. Used to compute baseline alignment for the container.
    height: f32 = 0,

    /// Out-of-flow candidates bubbled out of this item's subtree (anchors relative
    /// to the container's border box).
    oof_candidates: tree_layout.OofCandidates = .empty,

    pub inline fn initInPlace(
        self: *GridItem,
        node: NodeId,
        col_span: geometry.Line(OriginZeroLine),
        row_span: geometry.Line(OriginZeroLine),
        item_style: anytype,
        parent_align_items: style.alignment.AlignItems,
        parent_justify_items: style.alignment.AlignItems,
        source_order: u32,
    ) void {
        const size_val = item_style.get(.size);
        const min_val = item_style.get(.min_size);
        const max_val = item_style.get(.max_size);
        const padding_val = item_style.get(.padding);
        const border_val = item_style.get(.border);
        const margin_val = item_style.get(.margin);
        const ar_val = item_style.get(.aspect_ratio);
        const pb_zero = lpRectIsZero(padding_val) and lpRectIsZero(border_val);
        const min_max_auto = ((min_val.width.value.bits ^ auto_lpa_bits) |
            (min_val.height.value.bits ^ auto_lpa_bits) |
            (max_val.width.value.bits ^ auto_lpa_bits) |
            (max_val.height.value.bits ^ auto_lpa_bits)) == 0;
        const both_px = size_val.width.value.tag() == .length and size_val.height.value.tag() == .length;

        self.node = node;
        self.source_order = source_order;
        self.row = row_span;
        self.column = col_span;
        self.is_compressible_replaced = item_style.is_compressible_replaced();
        self.is_replaced = item_style.is_replaced();
        self.overflow = item_style.get(.overflow);
        self.box_sizing = item_style.get(.box_sizing);
        self.size = size_val;
        self.min_size = min_val;
        self.max_size = max_val;
        self.aspect_ratio = ar_val;
        self.padding = padding_val;
        self.border = border_val;
        self.margin = margin_val;
        self.align_self = item_style.get(.align_self) orelse parent_align_items;
        self.justify_self = item_style.get(.justify_self) orelse parent_justify_items;
        self.baseline = null;
        self.baseline_shim = 0;
        self.has_calc = style.compact_length.CompactLength.any_calc(.{
            size_val.width.value,     size_val.height.value,     min_val.width.value, min_val.height.value,
            max_val.width.value,      max_val.height.value,      padding_val.left.value, padding_val.right.value,
            padding_val.top.value,    padding_val.bottom.value,  border_val.left.value,  border_val.right.value,
            border_val.top.value,     border_val.bottom.value,   margin_val.left.value,  margin_val.right.value,
            margin_val.top.value,     margin_val.bottom.value,
        });
        self.has_zero_margins = lpaRectIsZero(margin_val);
        self.fixed_border_box_size = both_px and min_max_auto and pb_zero and ar_val == null;
        self.row_indexes = .{ .start = 0, .end = 0 };
        self.column_indexes = .{ .start = 0, .end = 0 };
        self.crosses_flexible_row = false;
        self.crosses_flexible_column = false;
        self.crosses_intrinsic_row = false;
        self.crosses_intrinsic_column = false;
        self.grid_area_size_cache = null;
        self.known_dimensions_cache = null;
        self.min_content_contribution_cache = .{ .width = null, .height = null };
        self.minimum_contribution_cache = .{ .width = null, .height = null };
        self.max_content_contribution_cache = .{ .width = null, .height = null };
        self.y_position = 0;
        self.height = 0;
        self.oof_candidates = .empty;
    }

    pub fn new_with_placement_style_and_order(
        node: NodeId,
        col_span: geometry.Line(OriginZeroLine),
        row_span: geometry.Line(OriginZeroLine),
        item_style: anytype,
        parent_align_items: style.alignment.AlignItems,
        parent_justify_items: style.alignment.AlignItems,
        source_order: u32) GridItem {
        var result: GridItem = undefined;
        result.initInPlace(node, col_span, row_span, item_style, parent_align_items, parent_justify_items, source_order);
        return result;
    }

    /// Whether the item has an auto margin in the block axis
    pub inline fn has_auto_block_margin(self: *const GridItem) bool {
        return self.margin.top.is_auto() or self.margin.bottom.is_auto();
    }

    /// Whether the item's block size depends on the size of its row(s), creating a cyclic
    /// dependency with baseline alignment.
    pub inline fn has_cyclic_block_size_dependency(self: *const GridItem) bool {
        return self.size.height.into_raw().uses_percentage() and (self.crosses_intrinsic_row or self.crosses_flexible_row);
    }

    /// Returns true if the item participates in baseline alignment.
    pub inline fn participates_in_baseline_alignment(self: *const GridItem) bool {
        return self.align_self.keyword == .baseline and !self.has_auto_block_margin() and !self.has_cyclic_block_size_dependency();
    }

    /// This item's placement in the specified axis in OriginZero coordinates
    pub inline fn placement(self: *const GridItem, axis: geometry.AbstractAxis) geometry.Line(OriginZeroLine) {
        return if (axis == .block) self.row else self.column;
    }

    /// This item's placement in the specified axis as GridTrackVec indices
    pub inline fn placement_indexes(self: *const GridItem, axis: geometry.AbstractAxis) geometry.Line(u16) {
        return if (axis == .block) self.row_indexes else self.column_indexes;
    }

    /// A range indexing into the GridTrackVec in the specified axis covering
    /// all the tracks that this item spans, excluding the bounding lines.
    pub inline fn track_range_excluding_lines(self: *const GridItem, axis: geometry.AbstractAxis) TrackRange {
        const indexes = self.placement_indexes(axis);
        return .{ .start = @as(usize, indexes.start) + 1, .end = @as(usize, indexes.end) };
    }

    /// Whether any track spanned by this item in the specified axis satisfies `predicate`
    pub fn spans_track_matching(self: *const GridItem, axis: geometry.AbstractAxis, axis_tracks: []const GridTrack, predicate: *const fn (GridTrack) bool) bool {
        const range = self.track_range_excluding_lines(axis);
        if (range.end > axis_tracks.len or range.start >= range.end) return false;
        for (axis_tracks[range.start..range.end]) |track| {
            if (predicate(track)) return true;
        }
        return false;
    }

    /// The number of tracks that this item spans in the specified axis
    pub inline fn span(self: *const GridItem, axis: geometry.AbstractAxis) u16 {
        const placement_value = self.placement(axis);
        return coordinates.line_origin_zero_span(placement_value);
    }

    /// Whether the item crosses a flexible track in the specified axis
    pub inline fn crosses_flexible_track(self: *const GridItem, axis: geometry.AbstractAxis) bool {
        return if (axis == .inline_axis) self.crosses_flexible_column else self.crosses_flexible_row;
    }

    /// Whether the item crosses an intrinsic track in the specified axis
    pub inline fn crosses_intrinsic_track(self: *const GridItem, axis: geometry.AbstractAxis) bool {
        return if (axis == .inline_axis) self.crosses_intrinsic_column else self.crosses_intrinsic_row;
    }

    /// The upper limit used to calculate an item's limited min-/max-content
    /// contribution: the sum of the fixed max track sizing functions of the
    /// spanned tracks, or null if any spanned track is not fixed.
    pub fn spanned_track_limit(self: *const GridItem, axis: geometry.AbstractAxis, axis_tracks: []const GridTrack, axis_parent_size: ?f32) ?f32 {
        const range = self.track_range_excluding_lines(axis);
        if (range.end > axis_tracks.len or range.start >= range.end) return null;
        const spanned_tracks = axis_tracks[range.start..range.end];
        var limit: f32 = 0;
        for (spanned_tracks) |*track| {
            const value = track.max_track_sizing_function.definite_limit(axis_parent_size) orelse return null;
            limit += value;
        }
        return limit;
    }

    /// Similar to `spanned_track_limit`, but excludes FitContent arguments.
    pub fn spanned_fixed_track_limit(self: *const GridItem, axis: geometry.AbstractAxis, axis_tracks: []const GridTrack, axis_parent_size: ?f32) ?f32 {
        const range = self.track_range_excluding_lines(axis);
        if (range.end > axis_tracks.len or range.start >= range.end) return null;
        const spanned_tracks = axis_tracks[range.start..range.end];
        var limit: f32 = 0;
        for (spanned_tracks) |*track| {
            const value = track.max_track_sizing_function.definite_value(axis_parent_size) orelse return null;
            limit += value;
        }
        return limit;
    }

    /// Compute the known_dimensions to be passed to the child sizing functions,
    /// applying stretch alignment so percentage sizes further down the tree_ref
    /// resolve properly.
    inline fn known_dimensions(self: *const GridItem, comptime Tree: type, tree_ref: *Tree, area_size: geometry.Size(?f32)) geometry.Size(?f32) {
        if (self.fixed_border_box_size) {
            return .{
                .width = math.f32_max(self.size.width.value.value(), 0),
                .height = math.f32_max(self.size.height.value.value(), 0),
            };
        }
        return if (self.has_calc)
            self.known_dimensions_impl(Tree, tree_ref, area_size, true)
        else
            self.known_dimensions_impl(Tree, tree_ref, area_size, false);
    }

    fn known_dimensions_impl(self: *const GridItem, comptime Tree: type, tree_ref: *Tree, area_size: geometry.Size(?f32), comptime calc: bool) geometry.Size(?f32) {
        _ = tree_ref;
        const margins = self.margins_axis_sums_with(area_size.width, calc);

        const aspect_ratio = self.aspect_ratio;
        const pb_zero = lpRectIsZero(self.padding) and lpRectIsZero(self.border);
        const padding_border_size = if (pb_zero)
            geometry.F32Size{ .width = 0, .height = 0 }
        else
            resolve_rect_length_percentage_or_zero(self.padding, area_size.width, calc)
                .add(resolve_rect_length_percentage_or_zero(self.border, area_size.width, calc))
                .sum_axes();
        const box_sizing_adjustment = if (!pb_zero and self.box_sizing == .content_box) padding_border_size else geometry.F32Size{ .width = 0, .height = 0 };
        const raw_size = resolve_dimension_size(self.size, area_size, calc);
        const inherent_size = maybe_add_size(
            if (aspect_ratio != null) geometry.optional_f32_size_maybe_apply_aspect_ratio(raw_size, aspect_ratio) else raw_size,
            box_sizing_adjustment);
        const raw_min = resolve_lpa_size(self.min_size, area_size, calc);
        const raw_min_size = maybe_add_size(
            if (aspect_ratio != null) geometry.optional_f32_size_maybe_apply_aspect_ratio(raw_min, aspect_ratio) else raw_min,
            box_sizing_adjustment);
        // The size of the item is floored by its padding and border
        const min_size = geometry.Size(?f32){
            .width = @max(raw_min_size.width orelse padding_border_size.width, padding_border_size.width),
            .height = @max(raw_min_size.height orelse padding_border_size.height, padding_border_size.height),
        };
        const raw_max = resolve_lpa_size(self.max_size, area_size, calc);
        const max_size = maybe_add_size(
            if (aspect_ratio != null) geometry.optional_f32_size_maybe_apply_aspect_ratio(raw_max, aspect_ratio) else raw_max,
            box_sizing_adjustment);

        const grid_area_minus_item_margins_size = maybe_max_size(
            maybe_sub_size(area_size, geometry.F32Size{ .width = margins.width, .height = margins.height }),
            geometry.F32Size{ .width = 0, .height = 0 });

        // If node is absolutely positioned and width is not set explicitly, then deduce it
        // from left, right and container_content_box if both are set.
        var width = inherent_size.width;
        if (width == null) {
            // A width that is a sizing keyword is not auto, so it does not stretch. The stretch
            // keyword resolves to an exact width; the others resolve during content measurement.
            if (self.size.width.is_sizing_keyword()) {
                if (sizing_keyword.resolve_sizing_keyword(self.size.width, grid_area_minus_item_margins_size.width, area_size.width)) |resolution| {
                    if (resolution == .exact) width = resolution.exact;
                }
            } else if (!self.margin.left.is_auto() and !self.margin.right.is_auto() and align_is_stretch(self.justify_self, self.is_replaced)) {
                width = grid_area_minus_item_margins_size.width;
            }
        }
        // Reapply aspect ratio after stretch and absolute position width adjustments
        var size: geometry.Size(?f32) = .{ .width = width, .height = inherent_size.height };
        if (aspect_ratio != null) size = geometry.optional_f32_size_maybe_apply_aspect_ratio(size, aspect_ratio);

        var height = size.height;
        if (height == null) {
            if (self.size.height.is_sizing_keyword()) {
                if (sizing_keyword.resolve_sizing_keyword(self.size.height, grid_area_minus_item_margins_size.height, area_size.height)) |resolution| {
                    if (resolution == .exact) height = resolution.exact;
                }
            } else if (!self.margin.top.is_auto() and !self.margin.bottom.is_auto() and align_is_stretch(self.align_self, self.is_replaced)) {
                height = grid_area_minus_item_margins_size.height;
            }
        }
        // Reapply aspect ratio after stretch and absolute position height adjustments
        size = .{ .width = width, .height = height };
        if (aspect_ratio != null) size = geometry.optional_f32_size_maybe_apply_aspect_ratio(size, aspect_ratio);

        // Clamp size by min and max width/height
        return optional_size_maybe_clamp(size, min_size, max_size);
    }

    /// `known_dimensions` for the given grid area size, from the cache when the
    /// area size matches. Min- and max-content contributions share it.
    inline fn known_dimensions_cached(self: *GridItem, comptime Tree: type, tree_ref: *Tree, area_size: geometry.Size(?f32)) geometry.Size(?f32) {
        if (self.fixed_border_box_size) {
            return .{
                .width = math.f32_max(self.size.width.value.value(), 0),
                .height = math.f32_max(self.size.height.value.value(), 0),
            };
        }
        if (self.known_dimensions_cache) |entry| {
            if (entry.grid_area_size.width == area_size.width and entry.grid_area_size.height == area_size.height)
                return entry.known_dimensions;
        }
        const known = self.known_dimensions(Tree, tree_ref, area_size);
        self.known_dimensions_cache = .{ .grid_area_size = area_size, .known_dimensions = known };
        return known;
    }

    /// Returns the grid area's size in the specified axis when every spanned
    /// track has a definite fixed size.
    pub fn grid_area_size(self: *const GridItem,
        axis: geometry.AbstractAxis,
        axis_tracks: []const GridTrack,
        other_axis_tracks: []const GridTrack,
        available_space: geometry.Size(?f32),
        comptime estimate_mode: TrackSizeEstimateMode) geometry.Size(?f32) {
        var size = geometry.Size(?f32){ .width = null, .height = null };
        const axis_range = self.track_range_excluding_lines(axis);
        if (axis_range.end <= axis_tracks.len and axis_range.start < axis_range.end) {
            const avail_axis = available_space.get(axis);
            if (axis_range.end - axis_range.start == 1) {
                const track = &axis_tracks[axis_range.start];
                const min_size = track.min_track_sizing_function.definite_value(avail_axis);
                const max_size = track.max_track_sizing_function.definite_value(avail_axis);
                if (min_size != null and max_size != null and min_size.? == max_size.?) {
                    size.set(axis, track.base_size);
                }
            } else {
                var total: f32 = 0;
                var definite = true;
                for (axis_tracks[axis_range.start..axis_range.end]) |*track| {
                    const min_size = track.min_track_sizing_function.definite_value(avail_axis);
                    const max_size = track.max_track_sizing_function.definite_value(avail_axis);
                    if (min_size != null and max_size != null and min_size.? == max_size.?) {
                        total += track.base_size;
                    } else {
                        definite = false;
                        break;
                    }
                }
                if (definite) size.set(axis, total);
            }
        }

        const other_axis = axis.other();
        const other_range = self.track_range_excluding_lines(other_axis);
        if (other_range.end <= other_axis_tracks.len and other_range.start < other_range.end) {
            const avail_other = available_space.get(other_axis);
            if (other_range.end - other_range.start == 1) {
                const track = &other_axis_tracks[other_range.start];
                if (estimate_mode.estimate(track, avail_other)) |track_size| {
                    size.set(other_axis, track_size + track.content_alignment_adjustment);
                }
            } else {
                var total: f32 = 0;
                var definite = true;
                for (other_axis_tracks[other_range.start..other_range.end]) |*track| {
                    if (estimate_mode.estimate(track, avail_other)) |track_size| {
                        total += track_size + track.content_alignment_adjustment;
                    } else {
                        definite = false;
                        break;
                    }
                }
                if (definite) size.set(other_axis, total);
            }
        }
        return size;
    }

    /// Retrieve the grid area size from the cache or compute it using the passed parameters
    pub inline fn grid_area_size_cached(self: *GridItem,
        axis: geometry.AbstractAxis,
        axis_tracks: []const GridTrack,
        other_axis_tracks: []const GridTrack,
        available_space: geometry.Size(?f32),
        comptime estimate_mode: TrackSizeEstimateMode) geometry.Size(?f32) {
        if (self.grid_area_size_cache) |cached| return cached;
        const result = self.grid_area_size(axis, axis_tracks, other_axis_tracks, available_space, estimate_mode);
        self.grid_area_size_cache = result;
        return result;
    }

    /// Compute the item's resolved margins for size contributions. Horizontal percentage
    /// margins always resolve to zero if the container size is indefinite.
    pub inline fn margins_axis_sums_with_baseline_shims(self: *const GridItem, comptime Tree: type, inner_node_width: ?f32, tree_ref: *Tree) geometry.F32Size {
        _ = tree_ref;
        if (self.has_zero_margins) return .{ .width = 0, .height = self.baseline_shim };
        return if (self.has_calc) self.margins_axis_sums_with(inner_node_width, true) else self.margins_axis_sums_with(inner_node_width, false);
    }

    inline fn margins_axis_sums_with(self: *const GridItem, inner_node_width: ?f32, comptime calc: bool) geometry.F32Size {
        if (self.has_zero_margins) return .{ .width = 0, .height = self.baseline_shim };
        // `auto` margins resolve to zero here.
        const left = self.margin.left.value.resolve_or_with(0, 0, calc);
        const right = self.margin.right.value.resolve_or_with(0, 0, calc);
        const vertical_basis = inner_node_width orelse 0;
        const top = self.margin.top.value.resolve_or_with(vertical_basis, 0, calc);
        const bottom = self.margin.bottom.value.resolve_or_with(vertical_basis, 0, calc);
        return .{
            .width = left + right,
            .height = top + bottom + self.baseline_shim,
        };
    }

    /// Compute the item's min content contribution from the provided parameters
    pub fn min_content_contribution(self: *GridItem, comptime Tree: type,
        axis: geometry.AbstractAxis,
        tree_ref: *Tree,
        grid_area_size_value: geometry.Size(?f32),
        available_space: geometry.Size(?f32)) f32 {
        if (self.fixed_border_box_size) return math.f32_max(self.size.get(axis).value.value(), 0);
        const known = self.known_dimensions_cached(Tree, tree_ref, grid_area_size_value);
        // A size already known in the measured axis is the contribution: no need to call into the child.
        if (known.get(axis)) |size| return size;
        return LayoutTree(Tree).measure_child_size(
            tree_ref,
            self.node,
            known,
            grid_area_size_value,
            self.keyword_adjusted_available_space(Tree, grid_area_size_value, map_available_space(self.available_space_minus_margins(grid_area_size_value, available_space), .min_content), tree_ref),
            .inherent_size,
            axis.as_abs_naive(),
            .{ .start = false, .end = false }) catch @panic("zafi: grid item min content measurement failed");
    }

    /// Retrieve the item's min content contribution from the cache or compute it
    pub inline fn min_content_contribution_cached(self: *GridItem, comptime Tree: type,
        axis: geometry.AbstractAxis,
        tree_ref: *Tree,
        grid_area_size_value: geometry.Size(?f32),
        available_space: geometry.Size(?f32)) f32 {
        if (self.fixed_border_box_size) {
            const size = math.f32_max(self.size.get(axis).value.value(), 0);
            self.min_content_contribution_cache.set(axis, size);
            return size;
        }
        if (self.min_content_contribution_cache.get(axis)) |cached| return cached;
        const size = self.min_content_contribution(Tree, axis, tree_ref, grid_area_size_value, available_space);
        self.min_content_contribution_cache.set(axis, size);
        return size;
    }

    /// Compute the item's max content contribution from the provided parameters
    pub fn max_content_contribution(self: *GridItem, comptime Tree: type,
        axis: geometry.AbstractAxis,
        tree_ref: *Tree,
        grid_area_size_value: geometry.Size(?f32),
        available_space: geometry.Size(?f32)) f32 {
        if (self.fixed_border_box_size) return math.f32_max(self.size.get(axis).value.value(), 0);
        const known = self.known_dimensions_cached(Tree, tree_ref, grid_area_size_value);
        // A size already known in the measured axis is the contribution: no need to call into the child.
        if (known.get(axis)) |size| return size;
        return LayoutTree(Tree).measure_child_size(
            tree_ref,
            self.node,
            known,
            grid_area_size_value,
            self.keyword_adjusted_available_space(Tree, grid_area_size_value, map_available_space(self.available_space_minus_margins(grid_area_size_value, available_space), .max_content), tree_ref),
            .inherent_size,
            axis.as_abs_naive(),
            .{ .start = false, .end = false }) catch @panic("zafi: grid item max content measurement failed");
    }

    /// Retrieve the item's max content contribution from the cache or compute it
    pub inline fn max_content_contribution_cached(self: *GridItem, comptime Tree: type,
        axis: geometry.AbstractAxis,
        tree_ref: *Tree,
        grid_area_size_value: geometry.Size(?f32),
        available_space: geometry.Size(?f32)) f32 {
        if (self.fixed_border_box_size) return math.f32_max(self.size.get(axis).value.value(), 0);
        if (self.max_content_contribution_cache.get(axis)) |cached| return cached;
        const size = self.max_content_contribution(Tree, axis, tree_ref, grid_area_size_value, available_space);
        self.max_content_contribution_cache.set(axis, size);
        return size;
    }

    /// Subtract the item's margins (and baseline shim) from the definite axes of
    /// the space available to its margin box. As in final layout, margins resolve
    /// against the grid area's width and `auto` margins count as zero.
    inline fn available_space_minus_margins(self: *const GridItem, area_size: geometry.Size(?f32), available_space: geometry.Size(?f32)) geometry.Size(?f32) {
        if (available_space.width == null and available_space.height == null) return available_space;
        const basis = area_size.width orelse 0;
        const left = self.margin.left.resolve(basis) orelse 0;
        const right = self.margin.right.resolve(basis) orelse 0;
        const top = self.margin.top.resolve(basis) orelse 0;
        const bottom = self.margin.bottom.resolve(basis) orelse 0;
        return .{
            .width = if (available_space.width) |w| @max(w - left - right, 0) else null,
            .height = if (available_space.height) |h| @max(h - top - bottom - self.baseline_shim, 0) else null,
        };
    }

    /// Override the available_space space in each axis whose size style is a sizing
    /// keyword that measures the item under a specific available_space space constraint.
    fn keyword_adjusted_available_space(self: *const GridItem, comptime Tree: type,
        grid_area_size_value: geometry.Size(?f32),
        available_space: geometry.Size(AvailableSpace),
        tree_ref: *Tree) geometry.Size(AvailableSpace) {
        if (!self.size.width.is_sizing_keyword() and !self.size.height.is_sizing_keyword()) return available_space;
        const margins = self.margins_axis_sums_with_baseline_shims(Tree, grid_area_size_value.width, tree_ref);
        var adjusted = available_space;
        const axes = [_]geometry.AbstractAxis{ .inline_axis, .block };
        for (axes) |axis| {
            const size_style = self.size.get(axis);
            if (!size_style.is_sizing_keyword()) continue;
            const area = grid_area_size_value.get(axis);
            const stretch_size: ?f32 = if (area) |value| @max(value - margins.get(axis), 0) else null;
            if (sizing_keyword.resolve_sizing_keyword(size_style, stretch_size, area)) |resolution| {
                if (resolution == .measure) adjusted.set(axis, resolution.measure);
            }
        }
        return adjusted;
    }

    /// The minimum contribution of an item is the smallest outer size it can have.
    pub fn minimum_contribution(self: *GridItem, comptime Tree: type,
        tree_ref: *Tree,
        axis: geometry.AbstractAxis,
        axis_tracks: []const GridTrack,
        grid_area_size_value: geometry.Size(?f32),
        inner_node_size: geometry.Size(?f32)) f32 {
        if (self.fixed_border_box_size) return self.size.get(axis).value.value();
        return if (self.has_calc)
            self.minimum_contribution_impl(Tree, tree_ref, axis, axis_tracks, grid_area_size_value, inner_node_size, true)
        else
            self.minimum_contribution_impl(Tree, tree_ref, axis, axis_tracks, grid_area_size_value, inner_node_size, false);
    }

    fn minimum_contribution_impl(self: *GridItem, comptime Tree: type,
        tree_ref: *Tree,
        axis: geometry.AbstractAxis,
        axis_tracks: []const GridTrack,
        grid_area_size_value: geometry.Size(?f32),
        inner_node_size: geometry.Size(?f32),
        comptime calc: bool) f32 {
        const padding_border = self.padding_border_size_with(grid_area_size_value, calc);
        if (self.explicit_minimum_contribution_with(Tree, tree_ref, axis, grid_area_size_value, padding_border, calc)) |value| return value;

        // Automatic minimum size. See https://www.w3.org/TR/css-grid-1/#min-size-auto
        const item_range = self.track_range_excluding_lines(axis);
        const item_axis_tracks = if (item_range.end <= axis_tracks.len) axis_tracks[item_range.start..item_range.end] else axis_tracks[0..0];

        // It spans at least one track whose min track sizing function behaves as
        // auto (indefinite percentages do, 8409f3f)...
        var spans_auto_min_track = false;
        for (item_axis_tracks) |track| {
            if (track.min_track_sizing_function.behaves_as_auto(inner_node_size.get(axis))) {
                spans_auto_min_track = true;
                break;
            }
        }
        // ...and if it spans more than one track, none of them is flexible.
        const use_content_based_minimum = spans_auto_min_track and (item_axis_tracks.len == 1 or blk: {
            for (item_axis_tracks) |track| {
                if (track.max_track_sizing_function.is_fr()) break :blk false;
            }
            break :blk true;
        });
        if (!use_content_based_minimum) return 0;

        var minimum = self.min_content_contribution_cached(Tree, axis, tree_ref, grid_area_size_value, grid_area_size_value);

        // If the item is a compressible replaced element, cap the size suggestion
        // by any definite preferred or maximum size in the relevant axis.
        if (self.is_compressible_replaced) {
            minimum = math.f32_maybe_min(minimum, self.size.get(axis).resolve(0));
            minimum = math.f32_maybe_min(minimum, self.max_size.get(axis).resolve(0));
        }

        // Clamp by the sum of the spanned tracks' fixed max sizing functions, minus
        // the item's margins but floored at its padding + border (654d6d7).
        const limit = self.spanned_fixed_track_limit(axis, axis_tracks, inner_node_size.get(axis));
        const margins = self.margins_axis_sums_with(grid_area_size_value.width, calc);
        return math.f32_maybe_min(minimum, if (limit) |l| @max(l - margins.get(axis), padding_border.get(axis)) else null);
    }

    /// The item's padding + border sums in both axes, resolved against the grid area.
    pub inline fn padding_border_sums(self: *const GridItem, grid_area_size_value: geometry.Size(?f32)) geometry.F32Size {
        return self.padding_border_size_with(grid_area_size_value, true);
    }

    inline fn padding_border_size_with(self: *const GridItem, grid_area_size_value: geometry.Size(?f32), comptime calc: bool) geometry.F32Size {
        const padding = resolve_rect_length_percentage_or_zero(self.padding, grid_area_size_value.width, calc);
        const border = resolve_rect_length_percentage_or_zero(self.border, grid_area_size_value.width, calc);
        return padding.add(border).sum_axes();
    }

    /// The part of the item's minimum contribution that does not depend on the
    /// tracks it spans: its preferred size if definite, else its minimum size if
    /// definite, else zero for scroll containers. Null means the automatic
    /// minimum size applies.
    pub fn explicit_minimum_contribution(self: *GridItem, comptime Tree: type,
        tree_ref: *Tree,
        axis: geometry.AbstractAxis,
        grid_area_size_value: geometry.Size(?f32),
        padding_border: geometry.F32Size) ?f32 {
        if (self.fixed_border_box_size) return self.size.get(axis).value.value();
        return self.explicit_minimum_contribution_with(Tree, tree_ref, axis, grid_area_size_value, padding_border, true);
    }

    inline fn explicit_minimum_contribution_with(self: *GridItem, comptime Tree: type,
        tree_ref: *Tree,
        axis: geometry.AbstractAxis,
        grid_area_size_value: geometry.Size(?f32),
        padding_border_size_value: geometry.F32Size,
        comptime calc: bool) ?f32 {
        const box_sizing_adjustment = if (self.box_sizing == .content_box) padding_border_size_value else geometry.F32Size{ .width = 0, .height = 0 };
        const resolved_size = maybe_add_size(
            geometry.optional_f32_size_maybe_apply_aspect_ratio(resolve_dimension_size(self.size, grid_area_size_value, calc), self.aspect_ratio),
            box_sizing_adjustment);

        // A definite preferred size is the minimum contribution, clamped by the
        // item's min/max sizes (Taffy 9fb6fc2). A replaced element's percentage
        // max size resolves against zero when the basis is indefinite (0daade2).
        if (resolved_size.get(axis)) |size| {
            const min_style = self.min_size.get(axis);
            const max_style = self.max_size.get(axis);
            if (min_style.is_auto() and max_style.is_auto()) return size;
            const basis = grid_area_size_value.get(axis);
            const max_size_basis: ?f32 = if (self.is_replaced) (basis orelse 0) else basis;
            const adjustment = box_sizing_adjustment.get(axis);
            const min_value = math.option_maybe_add(resolve_lpa(min_style, basis, calc), adjustment);
            const max_value = math.option_maybe_add(resolve_lpa(max_style, max_size_basis, calc), adjustment);
            return math.f32_maybe_clamp(size, min_value, max_value);
        }

        // A sizing-keyword preferred size (other than stretch) contributes its
        // min-content contribution (c8b7261).
        const size_style = self.size.get(axis);
        if (size_style.is_sizing_keyword() and !size_style.is_stretch()) {
            return self.min_content_contribution_cached(Tree, axis, tree_ref, grid_area_size_value, grid_area_size_value);
        }

        // Cyclic percentage minimum sizes resolve against zero (4142c9d).
        const zero_basis_area = geometry.Size(?f32){ .width = grid_area_size_value.width orelse 0, .height = grid_area_size_value.height orelse 0 };
        const resolved_min = maybe_add_size(
            geometry.optional_f32_size_maybe_apply_aspect_ratio(resolve_lpa_size(self.min_size, zero_basis_area, calc), self.aspect_ratio),
            box_sizing_adjustment);
        if (resolved_min.get(axis)) |value| return value;
        return self.overflow.get(axis).maybe_into_automatic_min_size();
    }

    /// Retrieve the item's minimum contribution from the cache or compute it
    pub inline fn minimum_contribution_cached(self: *GridItem, comptime Tree: type,
        tree_ref: *Tree,
        axis: geometry.AbstractAxis,
        axis_tracks: []const GridTrack,
        grid_area_size_value: geometry.Size(?f32),
        inner_node_size: geometry.Size(?f32)) f32 {
        if (self.fixed_border_box_size) return self.size.get(axis).value.value();
        if (self.minimum_contribution_cache.get(axis)) |cached| return cached;
        const size = self.minimum_contribution(Tree, tree_ref, axis, axis_tracks, grid_area_size_value, inner_node_size);
        self.minimum_contribution_cache.set(axis, size);
        return size;
    }
};

/// `stretch`, or `normal` (which stretches non-replaced grid items).
fn align_is_stretch(alignment_value: style.alignment.AlignItems, is_replaced: bool) bool {
    return switch (alignment_value.keyword) {
        .stretch => true,
        .normal => !is_replaced,
        else => false,
    };
}

inline fn resolve_dimension_size(value: geometry.Size(style.dimension.Dimension), basis: geometry.Size(?f32), comptime calc: bool) geometry.Size(?f32) {
    return .{ .width = value.width.value.maybe_resolve_with(basis.width, calc), .height = value.height.value.maybe_resolve_with(basis.height, calc) };
}

/// Taffy `MaybeResolve<Option<f32>> for LengthPercentageAuto`: lengths always
/// resolve, percentages (and calc) require a definite basis, auto resolves to null.
inline fn resolve_lpa(value: style.dimension.LengthPercentageAuto, basis: ?f32, comptime calc: bool) ?f32 {
    return value.value.maybe_resolve_with(basis, calc);
}

inline fn resolve_lpa_size(value: geometry.Size(style.dimension.LengthPercentageAuto), basis: geometry.Size(?f32), comptime calc: bool) geometry.Size(?f32) {
    return .{ .width = resolve_lpa(value.width, basis.width, calc), .height = resolve_lpa(value.height, basis.height, calc) };
}

inline fn resolve_rect_length_percentage_or_zero(value: geometry.Rect(style.dimension.LengthPercentage), basis: ?f32, comptime calc: bool) geometry.Rect(f32) {
    const resolved_basis = basis orelse 0;
    return .{
        .left = value.left.value.resolve_or_with(resolved_basis, 0, calc),
        .right = value.right.value.resolve_or_with(resolved_basis, 0, calc),
        .top = value.top.value.resolve_or_with(resolved_basis, 0, calc),
        .bottom = value.bottom.value.resolve_or_with(resolved_basis, 0, calc),
    };
}

/// Whether any box length the hot sizing methods resolve is a `calc()` value.
fn box_lengths_have_calc(item_style: anytype) bool {
    const size = item_style.get(.size);
    const min_size = item_style.get(.min_size);
    const max_size = item_style.get(.max_size);
    const padding = item_style.get(.padding);
    const border = item_style.get(.border);
    const margin = item_style.get(.margin);
    return style.compact_length.CompactLength.any_calc(.{
        size.width.value,     size.height.value,     min_size.width.value, min_size.height.value,
        max_size.width.value, max_size.height.value, padding.left.value,   padding.right.value,
        padding.top.value,    padding.bottom.value,  border.left.value,    border.right.value,
        border.top.value,     border.bottom.value,   margin.left.value,    margin.right.value,
        margin.top.value,     margin.bottom.value,
    });
}

fn maybe_add_size(value: geometry.Size(?f32), add: geometry.F32Size) geometry.Size(?f32) {
    return .{
        .width = if (value.width) |v| v + add.width else null,
        .height = if (value.height) |v| v + add.height else null,
    };
}

fn maybe_sub_size(value: geometry.Size(?f32), sub: geometry.F32Size) geometry.Size(?f32) {
    return .{
        .width = if (value.width) |v| v - sub.width else null,
        .height = if (value.height) |v| v - sub.height else null,
    };
}

fn maybe_max_size(value: geometry.Size(?f32), floor: geometry.F32Size) geometry.Size(?f32) {
    return .{
        .width = if (value.width) |v| @max(v, floor.width) else null,
        .height = if (value.height) |v| @max(v, floor.height) else null,
    };
}

fn optional_size_maybe_clamp(value: geometry.Size(?f32), minimum: geometry.Size(?f32), maximum: geometry.Size(?f32)) geometry.Size(?f32) {
    return .{
        .width = math.option_maybe_clamp(value.width, minimum.width, maximum.width),
        .height = math.option_maybe_clamp(value.height, minimum.height, maximum.height),
    };
}

/// Map `Size<Option<f32>>` to `Size<AvailableSpace>`, using `intrinsic` when the
/// side is indefinite (Taffy: `available_space.map(|opt| match opt { Some(size) =>
/// AvailableSpace::Definite(size), None => AvailableSpace::MinContent/MaxContent })`).
fn map_available_space(value: geometry.Size(?f32), intrinsic: AvailableSpace) geometry.Size(AvailableSpace) {
    return .{
        .width = if (value.width) |size| .{ .definite = size } else intrinsic,
        .height = if (value.height) |size| .{ .definite = size } else intrinsic,
    };
}

test "grid item retains placement and contribution caches" {
    const testing = @import("std").testing;
    var item = GridItem.new_with_placement_style_and_order(
        7,
        .{ .start = .{ .value = 1 }, .end = .{ .value = 3 } },
        .{ .start = .{ .value = 0 }, .end = .{ .value = 2 } },
        &style.Style{},
        style.alignment.AlignItems.start,
        style.alignment.AlignItems.stretch,
        2);
    try testing.expectEqual(@as(u16, 2), item.span(.inline_axis));
    try testing.expectEqual(@as(u16, 2), item.span(.block));
    try testing.expect(!item.has_auto_block_margin());
    try testing.expect(!item.participates_in_baseline_alignment());
    item.column_indexes = .{ .start = 1, .end = 3 };
    try testing.expectEqual(@as(usize, 2), item.track_range_excluding_lines(.inline_axis).start);
    try testing.expectEqual(@as(usize, 3), item.track_range_excluding_lines(.inline_axis).end);
}
