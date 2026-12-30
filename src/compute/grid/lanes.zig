//! Grid Lanes layout, ported from Taffy's `compute/grid/lanes.rs`:
//! <https://drafts.csswg.org/css-grid-3/>
//!
//! Tracks exist in one axis only (the "grid axis"); items are packed along the
//! other axis (the "stacking axis") by placing each one into the shortest run of
//! tracks it can span. Shares the explicit-grid, track-sizing and
//! item-positioning machinery of `compute_grid_layout`.
//!
//! Current limitation: only first baselines are supported.
//!
//! Every per-pass temporary comes from the tree's scratch allocator, like the
//! grid algorithm's. Unlike Taffy, track sizing runs on its own item list (the
//! definitely placed items plus the virtual ones), so the items themselves are
//! never moved around.

const std = @import("std");
const calc_scope = @import("../common/calc_scope.zig");
const common = @import("../common/root.zig");
const geometry = @import("../../geometry.zig");
const style = @import("../../style/root.zig");
const grid = @import("../../style/grid.zig");
const AvailableSpace = @import("../../style/available_space.zig").AvailableSpace;
const math = @import("../../util/math.zig");
const NodeId = @import("../../tree/node.zig").NodeId;
const layout = @import("../../tree/layout.zig");
const oof = @import("../oof.zig");
const scrollable_overflow = @import("../common/scrollable_overflow.zig");
const LayoutTree = @import("../../tree/interfaces.zig").LayoutTree;

const root = @import("root.zig");
const alignment = @import("alignment.zig");
const explicit_grid = @import("explicit_grid.zig");
const track_sizing = @import("track_sizing.zig");
const coordinates = @import("types/coordinates.zig");
const grid_track_counts = @import("types/grid_track_counts.zig");
const grid_item = @import("types/grid_item.zig");
const grid_track = @import("types/grid_track.zig");
const named = @import("types/named.zig");

const Allocator = std.mem.Allocator;
const AbstractAxis = geometry.AbstractAxis;
const AlignSelf = style.alignment.AlignSelf;
const GridItem = grid_item.GridItem;
const GridTrack = grid_track.GridTrack;
const Line = geometry.Line;
const NamedLineResolver = named.NamedLineResolver;
const OriginZeroLine = coordinates.OriginZeroLine;
const Size = geometry.Size;
const TrackCounts = grid_track_counts.TrackCounts;
const MAX_GRID_TRACKS = explicit_grid.MAX_GRID_TRACKS;

const SIZE_NONE = geometry.SIZE_OPTIONAL_F32_NONE;
const LINE_FALSE = geometry.LINE_BOOL_FALSE;
const inf = std.math.inf(f32);

/// `source_order` of the virtual items used for track sizing.
const VIRTUAL_ITEM: u32 = std.math.maxInt(u32);

/// The stacking axis has a single track.
const STACKING_LINES: Line(OriginZeroLine) = .{ .start = .{ .value = 0 }, .end = .{ .value = 1 } };
const STACKING_INDEXES: Line(u16) = .{ .start = 0, .end = 2 };
const STACKING_COUNTS: TrackCounts = .{ .negative_implicit = 0, .explicit = 1, .positive_implicit = 0 };

/// Grid-axis lane placement of a single in-flow grid lanes item: 1-indexed grid
/// line numbers along `DetailedGridLanesInfo.grid_axis`, as in
/// `DetailedGridItemsInfo`.
pub const DetailedGridLanesItemInfo = struct {
    start: u16,
    end: u16,
};

/// Detailed layout information from computing a grid lanes container.
///
/// Unlike `DetailedGridInfo`, a grid lanes container has tracks in only one axis
/// (`grid_axis`); the perpendicular stacking axis has no tracks or grid lines.
pub const DetailedGridLanesInfo = struct {
    /// Owns all detail allocations; freed by `deinitDetailedGridLanesInfo`.
    arena: std.heap.ArenaAllocator,
    /// The axis that has tracks (`horizontal` for column lanes, `vertical` for row lanes).
    grid_axis: geometry.AbsoluteAxis,
    /// Track positions, counts and line names along `grid_axis`.
    tracks: root.DetailedGridTracksInfo = .{},
    /// Lane placement of each in-flow item, in document order.
    items: []const DetailedGridLanesItemInfo = &.{},
    /// Deep copy of the container's line-name maps, used to resolve the named
    /// placements of absolutely positioned children.
    line_names: ?named.OwnedLineIndex = null,

    /// The row tracks of a row-lanes container, or null for column lanes (whose
    /// vertical axis is the trackless stacking axis).
    pub fn rows(self: *const DetailedGridLanesInfo) ?*const root.DetailedGridTracksInfo {
        return if (self.grid_axis == .vertical) &self.tracks else null;
    }

    /// The column tracks of a column-lanes container, or null for row lanes.
    pub fn columns(self: *const DetailedGridLanesInfo) ?*const root.DetailedGridTracksInfo {
        return if (self.grid_axis == .horizontal) &self.tracks else null;
    }

    /// Write the resolved `grid-template-rows` value: the used track list of row
    /// lanes, or `none` for column lanes. Sizes are divided by `zoom`.
    pub fn write_grid_template_rows(self: *const DetailedGridLanesInfo, writer: anytype, zoom: f32) !void {
        const tracks = self.rows() orelse return writer.writeAll("none");
        return tracks.write_track_list(writer, zoom);
    }

    /// Write the resolved `grid-template-columns` value: the used track list of
    /// column lanes, or `none` for row lanes. Sizes are divided by `zoom`.
    pub fn write_grid_template_columns(self: *const DetailedGridLanesInfo, writer: anytype, zoom: f32) !void {
        const tracks = self.columns() orelse return writer.writeAll("none");
        return tracks.write_track_list(writer, zoom);
    }

    /// Caller owns the returned string.
    pub fn grid_template_rows(self: *const DetailedGridLanesInfo, allocator: Allocator, zoom: f32) ![]u8 {
        const tracks = self.rows() orelse return allocator.dupe(u8, "none");
        return tracks.to_track_list_string(allocator, zoom);
    }

    /// Caller owns the returned string.
    pub fn grid_template_columns(self: *const DetailedGridLanesInfo, allocator: Allocator, zoom: f32) ![]u8 {
        const tracks = self.columns() orelse return allocator.dupe(u8, "none");
        return tracks.to_track_list_string(allocator, zoom);
    }

    /// Resolve the physical grid area for an absolutely positioned box from its grid
    /// placement (<https://drafts.csswg.org/css-grid-3/#abspos>).
    ///
    /// Placements in `grid_axis` resolve against `tracks`; placements in the trackless
    /// stacking axis always resolve to the container's full padding box. The padding box
    /// and the returned area are relative to the container's border box.
    pub fn resolve_absolute_grid_area(
        self: *const DetailedGridLanesInfo,
        grid_row: Line(grid.GridPlacement),
        grid_column: Line(grid.GridPlacement),
        direction: style.Direction,
        padding_box: geometry.Rect(f32),
    ) geometry.Rect(f32) {
        const index: ?*const named.OwnedLineIndex = if (self.line_names) |*value| value else null;
        var area = padding_box;
        switch (self.grid_axis) {
            .horizontal => {
                const lines = self.tracks.resolve_absolute_grid_axis(grid_column, padding_box.left, padding_box.right, direction.is_rtl(), .horizontal, index);
                area.left = lines.start;
                area.right = lines.end;
            },
            .vertical => {
                const lines = self.tracks.resolve_absolute_grid_axis(grid_row, padding_box.top, padding_box.bottom, false, .vertical, index);
                area.top = lines.start;
                area.bottom = lines.end;
            },
        }
        return area;
    }
};

/// Free a `DetailedGridLanesInfo` allocated by `compute_grid_lanes_layout`.
pub fn deinitDetailedGridLanesInfo(pointer: *const anyopaque, allocator: Allocator) void {
    const info: *DetailedGridLanesInfo = @ptrCast(@alignCast(@constCast(pointer)));
    info.arena.deinit();
    allocator.destroy(info);
}

/// Where an item ended up in the grid axis and the stacking axis
const LanePlacement = struct {
    /// Index of the item's first grid-axis track
    start_track: usize = 0,
    /// Number of grid-axis tracks spanned
    span: usize = 0,
    /// Stacking-axis offset of the item's margin box from the container's content box start
    position: f32 = 0,
    /// Stacking-axis size of the item's margin box (floored at zero)
    outer_size: f32 = 0,
    /// Free space after the item's margin box and gutter, up to the next item in every spanned track or the
    /// content box end: the stacking-axis alignment container minus the alignment subject
    /// (<https://drafts.csswg.org/css-grid-3/#stacking-self-alignment>). Infinite until known.
    alignment_space: f32 = inf,
};

/// A candidate start line and the stacking-axis position it offers.
const StartPosition = struct { start: usize, position: f32 };

/// Largest running position among `tracks`
inline fn max_running_position(tracks: []const TrackState) f32 {
    var result: f32 = 0;
    for (tracks) |*track| result = math.f32_max(result, track.running_position);
    return result;
}

/// Collect into `positions` each start line whose `span` tracks are all uncollapsed, along with the largest
/// running position among those tracks.
///
/// `window` is scratch space: the tracks of the current span that no later track has yet matched or exceeded,
/// so that the first of them always holds the span's largest running position. This keeps the cost linear in
/// the number of tracks however wide the span is. Both lists have room for every track.
fn uncollapsed_span_positions(
    tracks: []const TrackState,
    grid_axis_tracks: []const GridTrack,
    span: usize,
    positions: *std.ArrayList(StartPosition),
    window: *std.ArrayList(usize),
) void {
    positions.clearRetainingCapacity();
    window.clearRetainingCapacity();
    var window_start: usize = 0;
    var collapsed_count: usize = 0;
    for (tracks, 0..) |*track, index| {
        while (window.items.len > window_start and
            tracks[window.items[window.items.len - 1]].running_position <= track.running_position)
        {
            window.items.len -= 1;
        }
        window.appendAssumeCapacity(index);
        collapsed_count += @intFromBool(grid_axis_tracks[2 * index + 1].is_collapsed);
        if (index + 1 < span) continue;
        const start = index + 1 - span;
        if (window.items[window_start] < start) window_start += 1;
        if (collapsed_count == 0) {
            positions.appendAssumeCapacity(.{ .start = start, .position = math.f32_max(0, tracks[window.items[window_start]].running_position) });
        }
        collapsed_count -= @intFromBool(grid_axis_tracks[2 * start + 1].is_collapsed);
    }
}

fn any_collapsed(grid_axis_tracks: []const GridTrack, start: usize, span: usize) bool {
    for (start..start + span) |track| {
        if (grid_axis_tracks[2 * track + 1].is_collapsed) return true;
    }
    return false;
}

/// The total base size of the `span` tracks starting at `start` (gutters included, the same for every start line)
fn spanned_track_size(grid_axis_tracks: []const GridTrack, start: usize, span: usize) f32 {
    var sum: f32 = 0;
    for (grid_axis_tracks[2 * start + 1 .. 2 * (start + span)]) |*track| sum += track.base_size;
    return sum;
}

/// The physical extent of the grid area covering the `span` aligned grid-axis tracks starting at `start`
fn grid_axis_area(grid_axis_tracks: []const GridTrack, start: usize, span: usize, reversed: bool) Line(f32) {
    const start_index = 2 * start;
    const end_index = 2 * (start + span);
    return if (reversed)
        .{ .start = grid_axis_tracks[end_index - 1].offset, .end = grid_axis_tracks[start_index].offset }
    else
        .{ .start = grid_axis_tracks[start_index + 1].offset, .end = grid_axis_tracks[end_index].offset };
}

/// Whether the size that an item contributes to a horizontal stacking axis depends on the container's width
fn inline_size_uses_percentage(item: *const GridItem) bool {
    const values = [_]style.compact_length.CompactLength{
        item.size.width.value,    item.min_size.width.value, item.max_size.width.value,
        item.margin.left.value,   item.margin.right.value,   item.margin.top.value,
        item.margin.bottom.value, item.padding.left.value,   item.padding.right.value,
        item.padding.top.value,   item.padding.bottom.value,
    };
    for (values) |value| {
        if (value.uses_percentage()) return true;
    }
    return false;
}

inline fn set_grid_axis_lines(item: *GridItem, grid_axis: AbstractAxis, lines: Line(OriginZeroLine), indexes: Line(u16)) void {
    switch (grid_axis) {
        .inline_axis => {
            item.column = lines;
            item.column_indexes = indexes;
        },
        .block => {
            item.row = lines;
            item.row_indexes = indexes;
        },
    }
}

/// Point an auto-placed item at the `span` grid-axis tracks starting at `start`
fn set_item_grid_axis_lines(item: *GridItem, grid_axis: AbstractAxis, counts: TrackCounts, start: usize, span: usize) void {
    set_grid_axis_lines(item, grid_axis, track_lines(counts, start, span), track_indexes(start, span));
}

inline fn track_lines(counts: TrackCounts, start: usize, span: usize) Line(OriginZeroLine) {
    return .{ .start = counts.track_to_prev_oz_line(@intCast(start)), .end = counts.track_to_prev_oz_line(@intCast(start + span)) };
}

inline fn track_indexes(start: usize, span: usize) Line(u16) {
    return .{ .start = @intCast(2 * start), .end = @intCast(2 * (start + span)) };
}

/// A skipped space in a track and the item placed directly before it, which may align into it
/// (<https://drafts.csswg.org/css-grid-3/#stacking-self-alignment>)
const Opening = struct {
    /// Stacking-axis range of the skipped space
    range: Line(f32),
    /// Index of the item placed directly before the space, if it was placed by normal placement or backfilling
    item_above: ?usize,
    /// Index of the next skipped space in the track that is larger than this one (if any), which lets a search
    /// skip over the spaces in between once this one has proved too small
    next_larger: ?usize = null,

    inline fn size(self: *const Opening) f32 {
        return self.range.end - self.range.start;
    }
};

/// Outcome of carving a backfilled item out of a track's openings
const OccupyOutcome = union(enum) {
    /// Carved out of a bounded skipped space
    skipped: struct {
        /// Item placed directly before the skipped space, if any
        item_above: ?usize,
        /// End of any remaining skipped space below the carved range (null if filled flush)
        below_end: ?f32,
    },
    /// Carved out of the track's open end; the item placed directly before it, if any
    open_end: ?usize,
};

/// A span of tracks has no position before `position` at which an item of size `extent` or larger fits into an
/// opening of every track. Openings only ever shrink as items are placed, so this holds for the rest of placement.
const SearchBound = struct {
    /// The number of tracks in the span
    span: usize,
    /// The smallest item size the bound applies to
    extent: f32,
    /// The position before which no such item fits
    position: f32,
};

/// Per-track stacking-axis placement state (<https://drafts.csswg.org/css-grid-3/#grid-lanes-dense-packing>,
/// <https://drafts.csswg.org/css-grid-3/#grid-lanes-layout-algorithm>,
/// <https://drafts.csswg.org/css-grid-3/#stacking-self-alignment>).
///
/// The track's open end begins at `running_position`, with `last_item` holding the last item placed
/// before the open end. When dense packing is on, bounded skipped spaces left behind earlier
/// placements are recorded in `skipped` in stacking-axis order.
const TrackState = struct {
    /// Start of the open end of the track (the track's running position)
    running_position: f32 = 0,
    /// The item placed last in the track before the open end (may align into the space after it)
    last_item: ?usize = null,
    /// Bounded skipped spaces, in stacking-axis order (populated only when dense packing is on)
    skipped: std.ArrayList(Opening) = .empty,
    /// Indexes of the skipped spaces that have no larger one after them, in stacking-axis order. Only these
    /// can gain a `next_larger` when a space is appended, so appending need not revisit the rest.
    largest_skipped: std.ArrayList(usize) = .empty,
    /// How far dense packing has searched the spans that start at this track
    search_bounds: std.ArrayList(SearchBound) = .empty,

    fn reset(self: *TrackState) void {
        self.running_position = 0;
        self.last_item = null;
        self.skipped.clearRetainingCapacity();
        self.largest_skipped.clearRetainingCapacity();
        self.search_bounds.clearRetainingCapacity();
    }

    /// Index of the first skipped space that ends at or after `position`.
    fn first_ending_at(self: *const TrackState, position: f32) usize {
        var low: usize = 0;
        var high = self.skipped.items.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (self.skipped.items[mid].range.end < position) low = mid + 1 else high = mid;
        }
        return low;
    }

    const Fit = struct { position: f32, is_skipped_space: bool };

    /// The lowest position at or after `position` at which an item of size `extent` fits into one of the track's
    /// openings, and whether that opening is a skipped space (rather than the track's open end)
    fn first_fit(self: *const TrackState, position: f32, extent: f32) Fit {
        var index = self.first_ending_at(position);
        while (index < self.skipped.items.len) {
            const opening = &self.skipped.items[index];
            const start = math.f32_max(opening.range.start, position);
            if (opening.range.end - start >= extent) return .{ .position = start, .is_skipped_space = true };
            // A space that is large enough but begins before `position` says nothing about the ones after it
            index = if (opening.size() >= extent) index + 1 else opening.next_larger orelse break;
        }
        return .{ .position = math.f32_max(self.running_position, position), .is_skipped_space = false };
    }

    /// Record a skipped space that comes after all of the others
    fn push_skipped(self: *TrackState, scratch: Allocator, range: Line(f32), item_above: ?usize) !void {
        try self.skipped.append(scratch, .{ .range = range, .item_above = item_above });
        try self.link_skipped(scratch, self.skipped.items.len - 1);
    }

    /// Point the skipped spaces before `index` that have no larger one after them at the space at `index`,
    /// if it is larger than them. All of the spaces before `index` must already be linked to one another.
    fn link_skipped(self: *TrackState, scratch: Allocator, index: usize) !void {
        const size = self.skipped.items[index].size();
        self.skipped.items[index].next_larger = null;
        while (self.largest_skipped.items.len > 0) {
            const last = self.largest_skipped.items[self.largest_skipped.items.len - 1];
            if (!(self.skipped.items[last].size() < size)) break;
            self.skipped.items[last].next_larger = index;
            self.largest_skipped.items.len -= 1;
        }
        try self.largest_skipped.append(scratch, index);
    }

    /// Point each skipped space at the next larger one. Must be called whenever `skipped` changes other than
    /// by appending to it.
    fn relink_skipped(self: *TrackState, scratch: Allocator) !void {
        self.largest_skipped.clearRetainingCapacity();
        for (0..self.skipped.items.len) |index| try self.link_skipped(scratch, index);
    }

    /// Record the skipped space between the track's running position and `position` (if any) when `dense` is on,
    /// advance the track's running position, and return the previous item placed at the open end
    fn place(self: *TrackState, scratch: Allocator, position: f32, new_running_position: f32, item: usize, dense: bool) !?usize {
        const previous = self.last_item;
        if (dense and self.running_position < position) {
            try self.push_skipped(scratch, .{ .start = self.running_position, .end = position }, previous);
        }
        self.running_position = new_running_position;
        self.last_item = item;
        return previous;
    }

    /// Carve the range `start..start + extent` of `item` out of the opening that contains it (skipped space or open end)
    fn occupy(self: *TrackState, scratch: Allocator, start: f32, extent: f32, item: usize) !OccupyOutcome {
        const end = start + extent;
        const index = self.first_ending_at(end);
        if (index < self.skipped.items.len and self.skipped.items[index].range.start <= start) {
            const opening = self.skipped.items[index];
            const below_end: ?f32 = if (end < opening.range.end) opening.range.end else null;
            if (opening.range.start < start) {
                self.skipped.items[index].range.end = start;
                if (below_end) |below| {
                    try self.skipped.insert(scratch, index + 1, .{ .range = .{ .start = end, .end = below }, .item_above = item });
                }
            } else if (below_end != null) {
                self.skipped.items[index].range.start = end;
                self.skipped.items[index].item_above = item;
            } else {
                _ = self.skipped.orderedRemove(index);
            }
            try self.relink_skipped(scratch);
            return .{ .skipped = .{ .item_above = opening.item_above, .below_end = below_end } };
        }
        const previous = self.last_item;
        if (self.running_position < start) {
            try self.push_skipped(scratch, .{ .start = self.running_position, .end = start }, previous);
        }
        self.running_position = end;
        self.last_item = item;
        return .{ .open_end = previous };
    }
};

/// The lowest stacking-axis position, no further than `max_position`, at which an item of size `extent` fits
/// into an opening of every one of `tracks`. Positions at which every track is at its open end do not count.
///
/// The search resumes from where an earlier search of the same span for an item no larger than this one got to,
/// so that openings which the tracks never share are not walked again for every item.
fn lowest_opening_in_span(scratch: Allocator, tracks: []TrackState, extent: f32, max_position: f32) !?f32 {
    const span = tracks.len;
    const bounds = &tracks[0].search_bounds;
    const bound: ?*SearchBound = for (bounds.items) |*candidate| {
        if (candidate.span == span) break candidate;
    } else null;
    const start: f32 = if (bound) |b| (if (b.extent <= extent) b.position else 0) else 0;

    // Each track moves the position on to the first place the item fits in that track, until all of them agree
    var position = start;
    const result: ?f32 = while (true) {
        var next_position = position;
        var in_skipped_space = false;
        for (tracks) |*track| {
            const fit = track.first_fit(next_position, extent);
            next_position = fit.position;
            in_skipped_space = in_skipped_space or fit.is_skipped_space;
        }
        // NaN never settles; treat it as "no opening" instead of looping forever.
        if (std.math.isNan(next_position)) return null;
        const is_settled = next_position == position;
        position = next_position;
        if (position > max_position) break null;
        if (is_settled) break if (in_skipped_space) position else null;
    };

    // A search that resumed from the bound and got no further has nothing to add to it
    if (position > start or bound == null or extent < bound.?.extent) {
        const new_bound = SearchBound{ .span = span, .extent = extent, .position = position };
        if (bound) |b| b.* = new_bound else try bounds.append(scratch, new_bound);
    }
    return result;
}

/// Step 4 of <https://drafts.csswg.org/css-grid-3/#grid-lanes-layout-algorithm>: the highest skipped space the item
/// fits into whose tracks have the same total size as its normal placement, preferring the start-most of those
/// within the tie threshold.
///
/// `openings` is scratch space (with room for every track), so that its allocation is reused between items.
fn find_dense_placement(
    scratch: Allocator,
    tracks: []TrackState,
    grid_axis_tracks: []const GridTrack,
    normal: StartPosition,
    span: usize,
    is_definite: bool,
    extent: f32,
    tie_threshold: f32,
    openings: *std.ArrayList(StartPosition),
) !?StartPosition {
    const normal_track_size = spanned_track_size(grid_axis_tracks, normal.start, span);
    const first_start = if (is_definite) normal.start else 0;
    const last_start = if (is_definite) normal.start else tracks.len - span;
    // Only openings that improve on the normal placement are of interest, so the search stops there
    openings.clearRetainingCapacity();
    var highest: f32 = inf;
    for (first_start..last_start + 1) |start| {
        if (!is_definite and any_collapsed(grid_axis_tracks, start, span)) continue;
        if (spanned_track_size(grid_axis_tracks, start, span) != normal_track_size) continue;
        const position = try lowest_opening_in_span(scratch, tracks[start .. start + span], extent, normal.position) orelse continue;
        openings.appendAssumeCapacity(.{ .start = start, .position = position });
        highest = math.f32_min(highest, position);
    }
    for (openings.items) |opening| {
        if (opening.position <= highest + tie_threshold and
            (opening.position < normal.position or (opening.position == normal.position and opening.start < normal.start)))
            return opening;
    }
    return null;
}

/// An item placed at `position` bounds the stacking-axis alignment container of the item placed before it
inline fn close_alignment_space(lane_placements: []LanePlacement, previous: ?usize, position: f32, stacking_gap: f32) void {
    const lane = &lane_placements[previous orelse return];
    const space = position - stacking_gap - (lane.position + lane.outer_size);
    lane.alignment_space = math.f32_min(lane.alignment_space, space);
}

/// Measure the first baseline of each item that is baseline-aligned in the block axis, as the distance from the
/// top of its margin box. Items without a baseline use their bottom border edge.
fn measure_margin_box_baselines(comptime Tree: type, tree_ref: *Tree, scratch: Allocator, items: []const GridItem, inner_node_size: Size(?f32)) ![]?f32 {
    const baselines = try scratch.alloc(?f32, items.len);
    errdefer scratch.free(baselines);
    for (items, baselines) |*item, *baseline| {
        baseline.* = null;
        if (!item.participates_in_baseline_alignment()) continue;
        const output = try LayoutTree(Tree).perform_child_layout(
            tree_ref,
            item.node,
            SIZE_NONE,
            inner_node_size,
            .{ .width = .max_content, .height = .max_content },
            .inherent_size,
            LINE_FALSE,
        );
        const height = output.size.height;
        var first = output.baselines.first orelse height;
        // Scroll containers' baselines are clamped to their border box.
        if (item.overflow.y.is_scroll_container()) first = @min(@max(first, 0), height);
        baseline.* = first + (item.margin.top.resolve(inner_node_size.width orelse 0) orelse 0);
    }
    return baselines;
}

/// Shim the baseline-aligned items so that the baselines of those starting in the same track line up.
/// `start_tracks` holds null for an item that has not been placed yet: track sizing assumes such items
/// are in every track, so they are shimmed to the largest baseline of any track, and the items of each track
/// to the larger of their track's baseline and that of the unplaced items.
fn shim_baseline_aligned_items(scratch: Allocator, items: []GridItem, margin_box_baselines: []const ?f32, track_count: usize, start_tracks: []const ?usize) !void {
    const track_baselines = try scratch.alloc(f32, track_count);
    defer scratch.free(track_baselines);
    @memset(track_baselines, -inf);
    var unplaced_baseline: f32 = -inf;
    for (margin_box_baselines, start_tracks) |maybe_baseline, start_track| {
        const baseline = maybe_baseline orelse continue;
        const group_baseline = if (start_track) |track| &track_baselines[track] else &unplaced_baseline;
        group_baseline.* = math.f32_max(group_baseline.*, baseline);
    }
    var any_track_baseline = unplaced_baseline;
    for (track_baselines) |baseline| any_track_baseline = math.f32_max(any_track_baseline, baseline);
    for (items, margin_box_baselines, start_tracks) |*item, maybe_baseline, start_track| {
        const baseline = maybe_baseline orelse continue;
        const group_baseline = if (start_track) |track| math.f32_max(track_baselines[track], unplaced_baseline) else any_track_baseline;
        item.baseline_shim = group_baseline - baseline;
        item.known_dimensions_cache = null;
    }
}

/// Aggregated content-based automatic minimum for a span group before the fixed-track limit clamp.
///
/// For any individual item with content-based minimum `c`, margin `m`, and padding+border `pb`, the
/// clamped outer minimum for a fixed-track limit `L` is `min(c + m, max(L, min(c, pb) + m))`. Because
/// `min(c, pb) + m <= c + m` always holds, the maximum of this clamped expression across all items in
/// the group equals `min(max(c + m), max(L, max(min(c, pb) + m)))` for every `L`.
const ContentMinimum = struct {
    /// Largest outer content-based minimum (`content_minimum + margin`)
    outer_contribution: f32,
    /// Largest effective clamp floor (`min(content_minimum, padding_border) + margin`)
    outer_floor: f32,
};

/// The largest grid-axis size contributions (margins included) of the auto-placed items sharing a span. One virtual
/// item per possible start line stands in for the group during track sizing
/// (<https://drafts.csswg.org/css-grid-3/#track-sizing-performance>).
const ItemGroup = struct {
    /// Node of one of the group's items. Never laid out: the virtual items' contribution caches are pre-filled.
    node: NodeId,
    /// Grid-axis span shared by the items (unique among the groups)
    span: u16,
    /// Largest min-content contribution
    min_content: f32 = 0,
    /// Largest max-content contribution. Zero if track sizing does not use it.
    max_content: f32 = 0,
    /// Largest minimum contribution among items whose minimum does not depend on the spanned tracks
    /// (definite preferred or minimum size, or scroll containers)
    explicit_minimum: f32 = 0,
    /// Largest content-based automatic minimum among items whose minimum depends on the spanned tracks
    content_minimum: ?ContentMinimum = null,

    /// Resolve the group's automatic minimum contribution for a virtual item spanning `item`'s tracks under the
    /// current `inner_node_size` (<https://www.w3.org/TR/css-grid-1/#min-size-auto>).
    fn resolve_minimum(self: *const ItemGroup, item: *const GridItem, grid_axis: AbstractAxis, grid_axis_tracks: []const GridTrack, inner_node_size: Size(?f32)) f32 {
        const content_minimum = self.content_minimum orelse return self.explicit_minimum;
        const range = item.track_range_excluding_lines(grid_axis);
        const spanned_tracks = grid_axis_tracks[range.start..range.end];
        var spans_auto_min_track = false;
        var spans_flexible_track = false;
        for (spanned_tracks) |*track| {
            if (track.min_track_sizing_function.behaves_as_auto(inner_node_size.get(grid_axis))) spans_auto_min_track = true;
            if (track.max_track_sizing_function.is_fr()) spans_flexible_track = true;
        }
        if (!spans_auto_min_track or (spanned_tracks.len != 1 and spans_flexible_track)) return self.explicit_minimum;

        const clamped = if (item.spanned_fixed_track_limit(grid_axis, grid_axis_tracks, inner_node_size.get(grid_axis))) |limit|
            math.f32_min(content_minimum.outer_contribution, math.f32_max(limit, content_minimum.outer_floor))
        else
            content_minimum.outer_contribution;
        return math.f32_max(self.explicit_minimum, clamped);
    }

    /// Synthesize the group's virtual item for the grid-axis tracks starting at `start` (step 3 of
    /// <https://drafts.csswg.org/css-grid-3/#track-sizing-performance>). The item has no styles of its own: the
    /// contribution caches are pre-filled, so track sizing never reaches the tree.
    fn virtual_item(self: *const ItemGroup, grid_axis: AbstractAxis, grid_axis_tracks: []const GridTrack, counts: TrackCounts, start: usize, inner_node_size: Size(?f32)) GridItem {
        const no_length: style.dimension.LengthPercentage = .length(0);
        const no_margin: style.dimension.LengthPercentageAuto = .length(0);
        var item = GridItem{
            .node = self.node,
            .source_order = VIRTUAL_ITEM,
            .row = STACKING_LINES,
            .column = STACKING_LINES,
            .row_indexes = STACKING_INDEXES,
            .column_indexes = STACKING_INDEXES,
            .is_compressible_replaced = false,
            .is_replaced = false,
            .overflow = .{ .x = .visible, .y = .visible },
            .box_sizing = .border_box,
            .size = .{ .width = .auto, .height = .auto },
            .min_size = .{ .width = .auto(), .height = .auto() },
            .max_size = .{ .width = .auto(), .height = .auto() },
            .aspect_ratio = null,
            .padding = .{ .left = no_length, .right = no_length, .top = no_length, .bottom = no_length },
            .border = .{ .left = no_length, .right = no_length, .top = no_length, .bottom = no_length },
            .margin = .{ .left = no_margin, .right = no_margin, .top = no_margin, .bottom = no_margin },
            .has_zero_margins = true,
            .align_self = AlignSelf.START,
            .justify_self = AlignSelf.START,
        };
        set_item_grid_axis_lines(&item, grid_axis, counts, start, self.span);
        item.min_content_contribution_cache.set(grid_axis, self.min_content);
        item.max_content_contribution_cache.set(grid_axis, self.max_content);
        item.minimum_contribution_cache.set(grid_axis, self.resolve_minimum(&item, grid_axis, grid_axis_tracks, inner_node_size));
        return item;
    }
};

/// Whether sizing the grid-axis tracks uses the items' max-content contributions. Tracks with a fixed or flexible
/// maximum are sized from minimum and min-content contributions alone unless they have a max-content minimum, the
/// container is sized under a max-content constraint, or its grid-axis size is indefinite.
fn track_sizing_uses_max_content_contributions(grid_axis_tracks: []const GridTrack, axis_available_grid_space: AvailableSpace, axis_inner_node_size: ?f32) bool {
    const size_indefinite = axis_inner_node_size == null;
    const max_content_constraint = axis_available_grid_space == .max_content;
    for (grid_axis_tracks) |*track| {
        if (track.min_track_sizing_function.is_max_content() or
            track.max_track_sizing_function.is_max_content_alike() or
            (max_content_constraint and track.min_track_sizing_function.is_auto()) or
            (size_indefinite and (track.uses_percentage() or track.is_flexible())))
            return true;
    }
    return false;
}

/// Group the auto-placed items by span and measure their grid-axis contributions (steps 1 and 2 of
/// <https://drafts.csswg.org/css-grid-3/#track-sizing-performance>). Items are measured with an indefinite grid
/// area, as they would be when contributing to intrinsic tracks.
fn collect_item_groups(
    comptime Tree: type,
    tree_ref: *Tree,
    scratch: Allocator,
    items: []GridItem,
    grid_axis: AbstractAxis,
    inner_node_size: Size(?f32),
    measure_max_content: bool,
) !std.ArrayList(ItemGroup) {
    var groups: std.ArrayList(ItemGroup) = .empty;
    // Contributions are measured under min-/max-content in the grid axis, as in the shared track sizing, and at
    // the stacking-axis content-box size when it is definite, as the definitely placed items are
    const area = inner_node_size.with(grid_axis, null);
    for (items) |*item| {
        const span = item.span(grid_axis);
        const margin = item.margins_axis_sums_with_baseline_shims(Tree, area.width, tree_ref).get(grid_axis);
        const min_content = item.min_content_contribution_cached(Tree, grid_axis, tree_ref, area, area);
        const max_content = if (measure_max_content)
            item.max_content_contribution_cached(Tree, grid_axis, tree_ref, area, area) + margin
        else
            0;
        const padding_border = item.padding_border_sums(area);
        const explicit_minimum = item.explicit_minimum_contribution(Tree, tree_ref, grid_axis, area, padding_border);

        const group = for (groups.items) |*candidate| {
            if (candidate.span == span) break candidate;
        } else blk: {
            try groups.append(scratch, .{ .node = item.node, .span = span });
            break :blk &groups.items[groups.items.len - 1];
        };
        group.min_content = math.f32_max(group.min_content, min_content + margin);
        group.max_content = math.f32_max(group.max_content, max_content);
        if (explicit_minimum) |minimum| {
            group.explicit_minimum = math.f32_max(group.explicit_minimum, minimum + margin);
            continue;
        }

        // Compressible replaced elements cap their content-based minimum at their definite preferred and
        // maximum sizes, with indefinite percentages resolved against zero
        var content = min_content;
        if (item.is_compressible_replaced) {
            content = math.f32_maybe_min(content, item.size.get(grid_axis).resolve(0));
            content = math.f32_maybe_min(content, item.max_size.get(grid_axis).resolve(0));
        }
        const contribution = content + margin;
        const floor = math.f32_min(content, padding_border.get(grid_axis)) + margin;
        group.content_minimum = if (group.content_minimum) |largest| .{
            .outer_contribution = math.f32_max(largest.outer_contribution, contribution),
            .outer_floor = math.f32_max(largest.outer_floor, floor),
        } else .{ .outer_contribution = contribution, .outer_floor = floor };
    }
    return groups;
}

const LineResolver = struct { names: NamedLineResolver, explicit_track_count: u16 };

/// Create the resolver for the line names of the grid axis, along with the number of explicit tracks in that axis
fn grid_axis_line_resolver(allocator: Allocator, node_style: anytype, grid_axis: AbstractAxis, auto_repetition_count: u16, template_track_count: u16) !LineResolver {
    const is_inline = grid_axis == .inline_axis;
    var names = try NamedLineResolver.init(
        allocator,
        node_style,
        if (is_inline) auto_repetition_count else 0,
        if (is_inline) 0 else auto_repetition_count,
    );
    const area_count = if (is_inline) names.area_column_count() else names.area_row_count();
    const explicit_track_count = @min(@max(template_track_count, area_count), MAX_GRID_TRACKS);
    if (is_inline) names.set_explicit_column_count(explicit_track_count) else names.set_explicit_row_count(explicit_track_count);
    return .{ .names = names, .explicit_track_count = explicit_track_count };
}

inline fn is_in_flow(child_style: anytype) bool {
    return child_style.box_generation_mode() != .none and !child_style.get(.position).is_out_of_flow();
}

/// The child's grid-axis placement, with names resolved, in origin-zero coordinates.
inline fn grid_axis_placement(child_style: anytype, grid_axis: AbstractAxis, names: ?*const NamedLineResolver, explicit_track_count: u16) Line(grid.GridPlacement) {
    var placement = if (grid_axis == .inline_axis) child_style.get(.grid_column) else child_style.get(.grid_row);
    if (placement.start == .auto and placement.end == .auto) return placement;
    // An unresolved name converts to `auto`.
    if (names) |resolver| placement = resolver.resolve_line_names(placement, grid_axis.as_abs_naive());
    return .{
        .start = grid.into_origin_zero_placement(placement.start, explicit_track_count),
        .end = grid.into_origin_zero_placement(placement.end, explicit_track_count),
    };
}

inline fn placement_span(placement: Line(grid.GridPlacement)) u16 {
    if (grid.origin_zero_line_is_definite(placement)) {
        const lines = grid.origin_zero_line_resolve_definite_grid_lines(placement);
        return @intCast(@as(i32, lines.end) - lines.start);
    }
    return grid.origin_zero_line_indefinite_span(placement);
}

/// A `GridItem` for `child`, at `lines` in the grid axis. Items are not stretched in the stacking axis when
/// measured: they take their max-content size.
fn new_item(child: NodeId, child_style: anytype, constants: *const root.ContainerConstants, grid_axis: AbstractAxis, lines: Line(OriginZeroLine), source_order: u32) GridItem {
    const is_inline = grid_axis == .inline_axis;
    var item = GridItem.new_with_placement_style_and_order(
        child,
        if (is_inline) lines else STACKING_LINES,
        if (is_inline) STACKING_LINES else lines,
        child_style,
        constants.align_items,
        constants.justify_items,
        source_order,
    );
    const stacking_self_alignment = if (is_inline) &item.align_self else &item.justify_self;
    if (stacking_self_alignment.is_stretch_or_normal()) stacking_self_alignment.* = AlignSelf.START;
    return item;
}

fn stacking_axis_auto_tracks() [3]GridTrack {
    return .{ GridTrack.gutter(.length(0)), GridTrack.new(.auto, .auto), GridTrack.gutter(.length(0)) };
}

/// The tracks with items in them, for `auto-fit` collapsing. Tracks past the end are occupied.
const OccupiedTracks = struct {
    occupied: []const bool,

    fn has_items(context: ?*const anyopaque, index: usize) bool {
        const self: *const OccupiedTracks = @ptrCast(@alignCast(context.?));
        return index >= self.occupied.len or self.occupied[index];
    }
};

/// The shared inputs of the grid axis' track sizing runs.
const GridAxisSizing = struct {
    grid_axis: AbstractAxis,
    constants: *const root.ContainerConstants,

    fn determine_crossed_tracks(self: GridAxisSizing, items: []GridItem, grid_axis_tracks: []const GridTrack, stacking_axis_tracks: []const GridTrack) void {
        if (self.grid_axis == .inline_axis)
            track_sizing.determine_if_item_crosses_flexible_or_intrinsic_tracks(items, grid_axis_tracks, stacking_axis_tracks)
        else
            track_sizing.determine_if_item_crosses_flexible_or_intrinsic_tracks(items, stacking_axis_tracks, grid_axis_tracks);
    }

    fn size_tracks(
        self: GridAxisSizing,
        comptime Tree: type,
        tree_ref: *Tree,
        inner_node_size: Size(?f32),
        grid_axis_tracks: []GridTrack,
        stacking_axis_tracks: []GridTrack,
        items: []GridItem,
        comptime estimate_mode: grid_item.TrackSizeEstimateMode,
        sort_scratch: *track_sizing.SortScratch,
    ) void {
        const c = self.constants;
        const is_inline = self.grid_axis == .inline_axis;
        track_sizing.track_sizing_algorithm(
            Tree,
            tree_ref,
            self.grid_axis,
            c.inner_min_size.get(self.grid_axis),
            c.inner_max_size.get(self.grid_axis),
            if (is_inline) c.justify_content else c.align_content,
            if (is_inline) c.align_content else c.justify_content,
            c.available_grid_space,
            inner_node_size,
            grid_axis_tracks,
            stacking_axis_tracks,
            items,
            estimate_mode,
            false,
            sort_scratch,
        );
    }
};

/// Append a virtual item for each group at each start line whose tracks are all uncollapsed.
fn append_virtual_items(scratch: Allocator, items: *std.ArrayList(GridItem), groups: []const ItemGroup, grid_axis: AbstractAxis, grid_axis_tracks: []const GridTrack, counts: TrackCounts, inner_node_size: Size(?f32)) !void {
    const track_count = counts.len();
    for (groups) |*group| {
        const start_count = track_count + 1 - group.span;
        try items.ensureUnusedCapacity(scratch, start_count);
        for (0..start_count) |start| {
            if (any_collapsed(grid_axis_tracks, start, group.span)) continue;
            items.appendAssumeCapacity(group.virtual_item(grid_axis, grid_axis_tracks, counts, start, inner_node_size));
        }
    }
}

/// Resolve the hypothetical size of each track of an auto-repeat that has intrinsically sized tracks, from which
/// the number of repetitions is computed (<https://drafts.csswg.org/css-grid-3/#intrinsic-auto-repeat>).
///
/// Which tracks an item ends up in is not known until the number of repetitions is, so the tracks are sized as
/// if every item were auto-placed, with the repeat expanded far enough to hold each item at each of its possible
/// positions relative to the repeated tracks. The sizes are indexed by the track's position within the repeat.
fn intrinsic_auto_repeat_track_sizes(comptime Tree: type, tree_ref: *Tree, scratch: Allocator, node: NodeId, constants: *const root.ContainerConstants, grid_axis: AbstractAxis, single_repetition_track_count: u16) ![]f32 {
    const TreeApi = LayoutTree(Tree);
    const node_style = TreeApi.get_style(tree_ref, node);
    const inner_node_size = constants.inner_node_size;

    const template: []const grid.GridTemplateComponent = if (grid_axis == .inline_axis) node_style.get(.grid_template_columns) else node_style.get(.grid_template_rows);
    var tracks_before_repeat: usize = 0;
    var repeat_track_count: usize = 0;
    for (template) |track_def| {
        switch (track_def) {
            .single => tracks_before_repeat += 1,
            .repeat => |repeat| switch (repeat.count) {
                .count => |count| tracks_before_repeat += @as(usize, count) * repeat.track_count(),
                .auto_fit, .auto_fill => {
                    repeat_track_count = repeat.track_count();
                    break;
                },
            },
        }
    }

    const children = try TreeApi.child_ids(tree_ref, node);

    // The largest span decides the number of repetitions, but a span between named lines can itself depend on
    // that number. Such spans are counted as a single track here.
    var largest_span: usize = 0;
    for (children) |child| {
        const child_style = TreeApi.get_style(tree_ref, child);
        if (!is_in_flow(child_style)) continue;
        largest_span = @max(largest_span, placement_span(grid_axis_placement(child_style, grid_axis, null, single_repetition_track_count)));
    }
    const repetition_count = 2 + (largest_span -| 2) / repeat_track_count;
    const track_count: u16 = @intCast(@min(@as(usize, single_repetition_track_count) + (repetition_count - 1) * repeat_track_count, MAX_GRID_TRACKS));

    const counts = TrackCounts.from_raw(0, track_count, 0);
    var items: std.ArrayList(GridItem) = .empty;
    defer items.deinit(scratch);
    try items.ensureTotalCapacity(scratch, children.len);
    {
        var resolver = try grid_axis_line_resolver(TreeApi.general_allocator(tree_ref), node_style, grid_axis, @intCast(repetition_count), track_count);
        defer resolver.names.deinit();
        for (children, 0..) |child, index| {
            const child_style = TreeApi.get_style(tree_ref, child);
            if (!is_in_flow(child_style)) continue;
            const span = @min(placement_span(grid_axis_placement(child_style, grid_axis, &resolver.names, track_count)), track_count);
            items.appendAssumeCapacity(new_item(child, child_style, constants, grid_axis, track_lines(counts, 0, span), @intCast(index)));
        }
    }

    var grid_axis_tracks: std.ArrayList(GridTrack) = .empty;
    defer grid_axis_tracks.deinit(scratch);
    const all_occupied = OccupiedTracks{ .occupied = &.{} };
    try explicit_grid.initialize_grid_tracks(&grid_axis_tracks, scratch, counts, node_style, grid_axis.as_abs_naive(), @intCast(repetition_count), &all_occupied, OccupiedTracks.has_items);

    const measure_max_content = track_sizing_uses_max_content_contributions(grid_axis_tracks.items, constants.available_grid_space.get(grid_axis), inner_node_size.get(grid_axis));
    var groups = try collect_item_groups(Tree, tree_ref, scratch, items.items, grid_axis, inner_node_size, measure_max_content);
    defer groups.deinit(scratch);
    items.clearRetainingCapacity();
    try append_virtual_items(scratch, &items, groups.items, grid_axis, grid_axis_tracks.items, counts, inner_node_size);

    const sizing = GridAxisSizing{ .grid_axis = grid_axis, .constants = constants };
    var stacking_axis_tracks = stacking_axis_auto_tracks();
    sizing.determine_crossed_tracks(items.items, grid_axis_tracks.items, &stacking_axis_tracks);
    var sort_scratch = track_sizing.SortScratch.init(scratch);
    defer sort_scratch.deinit();
    sizing.size_tracks(Tree, tree_ref, inner_node_size, grid_axis_tracks.items, &stacking_axis_tracks, items.items, .max_definite, &sort_scratch);

    // The size of a track of the repeat is the largest growth limit among its repetitions. Sizes are floored so
    // that zero-sized tracks cannot repeat without limit.
    const sizes = try scratch.alloc(f32, repeat_track_count);
    @memset(sizes, 1);
    for (0..repeat_track_count * repetition_count) |index| {
        const track_index = tracks_before_repeat + index;
        if (track_index >= track_count) break;
        const size = &sizes[index % repeat_track_count];
        size.* = math.f32_max(size.*, grid_axis_tracks.items[2 * track_index + 1].fit_content_limited_growth_limit(inner_node_size.get(grid_axis)));
    }
    return sizes;
}

/// Grid lanes layout algorithm
pub fn compute_grid_lanes_layout(comptime Tree: type, tree_ref: *Tree, node_id: NodeId, inputs: layout.LayoutInput) !layout.LayoutOutput {
    const TreeApi = LayoutTree(Tree);
    const previous_calc = calc_scope.bind(Tree, tree_ref);
    defer calc_scope.restore(previous_calc);
    const node_style = TreeApi.get_style(tree_ref, node_id);
    const direction = node_style.get(.direction);
    const constants = root.compute_container_constants(node_style, inputs);
    const padding = constants.padding;
    const border = constants.border;
    const padding_border_size = constants.padding_border_size;
    const min_size = constants.min_size;
    const max_size = constants.max_size;
    const scrollbar_gutter = constants.scrollbar_gutter;
    const content_box_inset = constants.content_box_inset;
    const outer_node_size = constants.outer_node_size;
    var inner_node_size = constants.inner_node_size;

    const grid_axis: AbstractAxis = switch (node_style.get(.grid_lanes_direction)) {
        .row => .block,
        .column => .inline_axis,
        .normal => if (node_style.get(.grid_template_columns).len == 0 and node_style.get(.grid_template_rows).len != 0) .block else .inline_axis,
    };
    const stacking_axis = grid_axis.other();
    const is_inline = grid_axis == .inline_axis;
    const dense = grid.is_dense(node_style.get(.grid_auto_flow));
    const stacking_gap_style = node_style.get(.gap).get(stacking_axis);
    const grid_axis_alignment = if (is_inline) constants.justify_content else constants.align_content;
    const stacking_axis_alignment = if (is_inline) constants.align_content else constants.justify_content;

    // Short-circuit if the requested size is already known
    if (inputs.run_mode == .compute_size) {
        const wants_width = inputs.axis != .vertical;
        const wants_height = inputs.axis != .horizontal;
        if ((!wants_width or outer_node_size.width != null) and (!wants_height or outer_node_size.height != null)) {
            return layout.LayoutOutput.from_outer_size(.{ .width = outer_node_size.width orelse 0, .height = outer_node_size.height orelse 0 });
        }
    }

    const scratch = TreeApi.scratch_allocator(tree_ref);
    const allocator = TreeApi.general_allocator(tree_ref);

    // 1. Resolve the explicit grid in the grid axis
    // The stacking axis has a single implicit track.
    const auto_fit_container_size = root.maybe_sub_size(
        root.maybe_max_size(
            root.maybe_clamp_size(root.or_size(root.or_size(outer_node_size, max_size), min_size), min_size, max_size),
            padding_border_size),
        content_box_inset.sum_axes()).get(grid_axis);

    // The strategy for the number of repetitions depends on whether the size or max size is definite, as in a grid
    const auto_repeat_strategy: explicit_grid.AutoRepeatStrategy = if (root.or_size(outer_node_size, max_size).get(grid_axis) != null)
        .max_repetitions_that_do_not_overflow
    else
        .min_repetitions_that_do_overflow;

    const abs_grid_axis = grid_axis.as_abs_naive();
    var template_size = explicit_grid.compute_explicit_grid_size_in_axis(node_style, auto_fit_container_size, auto_repeat_strategy, abs_grid_axis, null);
    // A template that is only valid if its auto-repeat may have intrinsically sized tracks repeats as many times
    // as fit once those tracks are given hypothetical sizes
    if (template_size.track_count == 0) {
        const single = explicit_grid.compute_explicit_grid_size_in_axis(node_style, null, auto_repeat_strategy, abs_grid_axis, &.{});
        if (single.auto_repetitions == 1) {
            // The track list repeats once when there is no size to fill, whatever the size of its tracks
            const track_sizes: []f32 = if (auto_fit_container_size != null)
                try intrinsic_auto_repeat_track_sizes(Tree, tree_ref, scratch, node_id, &constants, grid_axis, single.track_count)
            else
                &.{};
            defer scratch.free(track_sizes);
            template_size = explicit_grid.compute_explicit_grid_size_in_axis(node_style, auto_fit_container_size, auto_repeat_strategy, abs_grid_axis, track_sizes);
        }
    }
    const auto_repetition_count = template_size.auto_repetitions;
    var line_resolver = try grid_axis_line_resolver(allocator, node_style, grid_axis, auto_repetition_count, template_size.track_count);
    defer line_resolver.names.deinit();
    const explicit_track_count = line_resolver.explicit_track_count;

    // 2. Resolve the placements
    // Items with a definite grid-axis position come first so that they alone can be passed to the track sizing
    // algorithm.
    const children = try TreeApi.child_ids(tree_ref, node_id);
    const child_count = children.len;
    const InFlowItem = struct { index: u32, placement: Line(grid.GridPlacement) };
    const in_flow = try scratch.alloc(InFlowItem, child_count);
    defer scratch.free(in_flow);
    var item_count: usize = 0;
    var definite_count: usize = 0;
    for (children, 0..) |child, index| {
        const child_style = TreeApi.get_style(tree_ref, child);
        if (!is_in_flow(child_style)) continue;
        const placement = grid_axis_placement(child_style, grid_axis, &line_resolver.names, explicit_track_count);
        in_flow[item_count] = .{ .index = @intCast(index), .placement = placement };
        item_count += 1;
        if (grid.origin_zero_line_is_definite(placement)) definite_count += 1;
    }

    // 3. Estimate grid-axis track counts
    // Definitely placed items and auto-placed items whose span exceeds the current grid size may create implicit
    // tracks.
    var min_line: i16 = 0;
    var max_line: i16 = @intCast(explicit_track_count);
    var max_auto_span: u16 = 0;
    var auto_span_sum: usize = 0;
    for (in_flow[0..item_count]) |entry| {
        if (grid.origin_zero_line_is_definite(entry.placement)) {
            const lines = grid.origin_zero_line_resolve_definite_grid_lines(entry.placement);
            min_line = @min(min_line, lines.start);
            max_line = @max(max_line, lines.end);
        } else {
            const span = @min(@max(grid.origin_zero_line_indefinite_span(entry.placement), 1), MAX_GRID_TRACKS);
            max_auto_span = @max(max_auto_span, span);
            auto_span_sum += span;
        }
    }
    if (max_auto_span > 0) max_line = @max(max_line, min_line +| @as(i16, @intCast(max_auto_span)));
    const grid_axis_counts = TrackCounts.from_raw(
        @intCast(-@as(i32, min_line)),
        explicit_track_count,
        @intCast(@as(i32, max_line) - explicit_track_count),
    );
    const track_count = grid_axis_counts.len();

    // Create the grid items. Definite items get their resolved grid-axis lines; auto items a provisional
    // placement at the first line, overwritten once they are placed below.
    const items = try scratch.alloc(GridItem, item_count);
    defer scratch.free(items);
    // Items are placed in document order (the definite-first order of `items` only serves track sizing)
    const document_order = try scratch.alloc(usize, item_count);
    defer scratch.free(document_order);
    {
        var next_definite: usize = 0;
        var next_auto = definite_count;
        for (in_flow[0..item_count], document_order) |entry, *order| {
            const is_definite = grid.origin_zero_line_is_definite(entry.placement);
            const next = if (is_definite) &next_definite else &next_auto;
            const lines = if (is_definite) blk: {
                const lines = grid.origin_zero_line_resolve_definite_grid_lines(entry.placement);
                break :blk Line(OriginZeroLine){ .start = .{ .value = lines.start }, .end = .{ .value = lines.end } };
            } else track_lines(grid_axis_counts, 0, std.math.clamp(grid.origin_zero_line_indefinite_span(entry.placement), 1, @max(track_count, 1)));
            const child = children[entry.index];
            items[next.*] = new_item(child, TreeApi.get_style(tree_ref, child), &constants, grid_axis, lines, entry.index);
            order.* = next.*;
            next.* += 1;
        }
    }
    const definite_items = items[0..definite_count];
    const auto_items = items[definite_count..];
    const column_counts = if (is_inline) grid_axis_counts else STACKING_COUNTS;
    const row_counts = if (is_inline) STACKING_COUNTS else grid_axis_counts;
    track_sizing.resolve_item_track_indexes(items, column_counts, row_counts);

    // 4. Initialize tracks
    // The stacking axis gets one auto track so that items see an indefinite stacking-axis grid area during track
    // sizing. For `auto-fit` collapsing (https://drafts.csswg.org/css-grid-3/#repeat-auto-fit), tracks occupied
    // by definitely placed items plus the first `auto_span_sum` tracks are considered occupied; remaining
    // `auto-fit` tracks collapse.
    const occupied_tracks = try scratch.alloc(bool, if (auto_repetition_count > 0) track_count else 0);
    defer scratch.free(occupied_tracks);
    for (occupied_tracks, 0..) |*slot, index| slot.* = index < auto_span_sum;
    if (occupied_tracks.len > 0) {
        for (definite_items) |*item| {
            const indexes = item.placement_indexes(grid_axis);
            @memset(occupied_tracks[indexes.start / 2 .. indexes.end / 2], true);
        }
    }
    var grid_axis_track_list: std.ArrayList(GridTrack) = .empty;
    defer grid_axis_track_list.deinit(scratch);
    try grid_axis_track_list.ensureTotalCapacity(scratch, 2 * track_count + 1);
    const occupied_context = OccupiedTracks{ .occupied = occupied_tracks };
    try explicit_grid.initialize_grid_tracks(&grid_axis_track_list, scratch, grid_axis_counts, node_style, abs_grid_axis, auto_repetition_count, &occupied_context, OccupiedTracks.has_items);
    const grid_axis_tracks = grid_axis_track_list.items;
    var stacking_axis_tracks = stacking_axis_auto_tracks();

    // Whether an item participates in baseline alignment depends on whether it crosses an intrinsic or flexible track
    const sizing = GridAxisSizing{ .grid_axis = grid_axis, .constants = &constants };
    sizing.determine_crossed_tracks(items, grid_axis_tracks, &stacking_axis_tracks);

    // Baseline alignment works in the grid axis as it does in a grid
    // (https://drafts.csswg.org/css-grid-3/#grid-lanes-baseline-alignment), and only horizontal baselines are
    // supported. The shims go in before track sizing so that the tracks grow to fit the aligned items.
    var margin_box_baselines: []?f32 = &.{};
    defer scratch.free(margin_box_baselines);
    var start_tracks: []?usize = &.{};
    defer scratch.free(start_tracks);
    if (!is_inline) {
        const has_baseline_item = for (items) |*item| {
            if (item.align_self.keyword == .baseline) break true;
        } else false;
        if (has_baseline_item) {
            margin_box_baselines = try measure_margin_box_baselines(Tree, tree_ref, scratch, items, inner_node_size);
            start_tracks = try scratch.alloc(?usize, items.len);
            for (items, start_tracks, 0..) |*item, *start_track, index| {
                start_track.* = if (index < definite_count) item.row_indexes.start / 2 else null;
            }
            try shim_baseline_aligned_items(scratch, items, margin_box_baselines, track_count, start_tracks);
        }
    }

    // Auto-placed items are assumed to be placed at every possible start line for track sizing
    // (https://drafts.csswg.org/css-grid-3/#track-sizing). Rather than copying every item, one virtual item per
    // span group stands in for the group at each start line
    // (https://drafts.csswg.org/css-grid-3/#track-sizing-performance). Virtual items matter if some grid-axis
    // track is intrinsically sized, or while the container's grid-axis size is indefinite if any track uses
    // percentages (treated as auto) or flex units (sized from item contributions in step 5 of track sizing).
    const grid_axis_size_indefinite = inner_node_size.get(grid_axis) == null;
    const needs_virtual_items = track_count > 0 and for (grid_axis_tracks) |*track| {
        if (track.has_intrinsic_sizing_function() or
            (grid_axis_size_indefinite and (track.uses_percentage() or track.is_flexible()))) break true;
    } else false;
    var virtual_groups: std.ArrayList(ItemGroup) = .empty;
    defer virtual_groups.deinit(scratch);
    if (needs_virtual_items) {
        const measure_max_content = track_sizing_uses_max_content_contributions(
            grid_axis_tracks,
            constants.available_grid_space.get(grid_axis),
            inner_node_size.get(grid_axis));
        virtual_groups = try collect_item_groups(Tree, tree_ref, scratch, auto_items, grid_axis, inner_node_size, measure_max_content);
    }
    // Track sizing takes the definitely placed items and the virtual items (and may reorder them)
    var sizing_items: std.ArrayList(GridItem) = .empty;
    defer sizing_items.deinit(scratch);
    try sizing_items.appendSlice(scratch, definite_items);
    try append_virtual_items(scratch, &sizing_items, virtual_groups.items, grid_axis, grid_axis_tracks, grid_axis_counts, inner_node_size);
    sizing.determine_crossed_tracks(sizing_items.items, grid_axis_tracks, &stacking_axis_tracks);

    // 5. Size the grid-axis tracks from the definitely placed items and the virtual items
    // Items are measured at the stacking-axis content-box size when it is definite, as grid items are measured at
    // their column sizes once those are known
    var sort_scratch = track_sizing.SortScratch.init(scratch);
    defer sort_scratch.deinit();
    const stacking_axis_inner_size = inner_node_size.get(stacking_axis);
    if (stacking_axis_inner_size) |size| {
        stacking_axis_tracks[1].base_size = size;
        sizing.size_tracks(Tree, tree_ref, inner_node_size, grid_axis_tracks, &stacking_axis_tracks, sizing_items.items, .base_size, &sort_scratch);
    } else {
        sizing.size_tracks(Tree, tree_ref, inner_node_size, grid_axis_tracks, &stacking_axis_tracks, sizing_items.items, .max_definite, &sort_scratch);
    }
    var track_size_sum: f32 = 0;
    for (grid_axis_tracks) |*track| track_size_sum += track.base_size;

    // The container's grid-axis size is now final
    const resolved_style_size = root.or_size(inputs.known_dimensions, constants.preferred_size);
    const grid_axis_inset = content_box_inset.sum_axes().get(grid_axis);
    const grid_axis_border_box = root.maybe_clamp_and_max(
        resolved_style_size.get(grid_axis) orelse (track_size_sum + grid_axis_inset),
        min_size.get(grid_axis),
        max_size.get(grid_axis),
        padding_border_size.get(grid_axis));
    const grid_axis_content_box = math.f32_max(0, grid_axis_border_box - grid_axis_inset);
    inner_node_size.set(grid_axis, grid_axis_content_box);

    // Percentage track sizes and gaps resolve against the now-definite content box, so track sizing is re-run once
    // when the container's grid-axis size was indefinite, as the grid algorithm does.
    // Flexible tracks whose flex factors sum to less than one fill only that fraction of the content box, which is
    // narrower than the space they were sized from, so they are also re-run.
    if (outer_node_size.get(grid_axis) == null) {
        var has_percentage_track = false;
        var flex_factor_sum: f32 = 0;
        for (grid_axis_tracks) |*track| {
            if (track.uses_percentage()) has_percentage_track = true;
            flex_factor_sum += track.flex_factor();
        }
        if (has_percentage_track or (flex_factor_sum > 0 and flex_factor_sum < 1)) {
            for (sizing_items.items) |*item| {
                item.grid_area_size_cache = null;
                if (item.source_order == VIRTUAL_ITEM) {
                    const span = item.span(grid_axis);
                    const group = for (virtual_groups.items) |*group| {
                        if (group.span == span) break group;
                    } else unreachable;
                    item.minimum_contribution_cache.set(grid_axis, group.resolve_minimum(item, grid_axis, grid_axis_tracks, inner_node_size));
                } else {
                    item.min_content_contribution_cache.set(grid_axis, null);
                    item.max_content_contribution_cache.set(grid_axis, null);
                    item.minimum_contribution_cache.set(grid_axis, null);
                }
            }
            if (stacking_axis_inner_size != null)
                sizing.size_tracks(Tree, tree_ref, inner_node_size, grid_axis_tracks, &stacking_axis_tracks, sizing_items.items, .base_size, &sort_scratch)
            else
                sizing.size_tracks(Tree, tree_ref, inner_node_size, grid_axis_tracks, &stacking_axis_tracks, sizing_items.items, .max_definite, &sort_scratch);
        }
    }

    if (inputs.run_mode == .compute_size and inputs.axis == @as(layout.RequestedAxis, if (is_inline) .horizontal else .vertical)) {
        var size = geometry.SIZE_F32_ZERO;
        size.set(grid_axis, grid_axis_border_box);
        return layout.LayoutOutput.from_outer_size(size);
    }

    // Content distribution widens the gutters, and so the grid areas of spanning items, so the tracks are
    // aligned before the items are measured against their grid areas.
    if (is_inline) {
        const size_without_scrollbar = math.f32_max(grid_axis_border_box - padding_border_size.width, 0);
        const gutter = math.f32_min(scrollbar_gutter.x, size_without_scrollbar);
        alignment.align_tracks(
            grid_axis_content_box,
            .{
                .start = padding.left + (if (direction.is_rtl()) gutter else 0),
                .end = padding.right + (if (direction.is_rtl()) 0 else gutter),
            },
            .{ .start = border.left, .end = border.right },
            grid_axis_tracks,
            grid_axis_alignment,
            direction.is_rtl());
    } else {
        alignment.align_tracks(
            grid_axis_content_box,
            .{ .start = padding.top, .end = padding.bottom },
            .{ .start = border.top, .end = border.bottom },
            grid_axis_tracks,
            grid_axis_alignment,
            false);
    }

    // 6. Place items along the stacking axis
    // Each item is measured as it is placed: https://drafts.csswg.org/css-grid-3/#grid-lanes-layout-algorithm
    const tie_threshold = node_style.get(.fit_tolerance).into_length_percentage().resolve(grid_axis_content_box);
    const grid_axis_reversed = is_inline and direction.is_rtl();
    const track_states = try scratch.alloc(TrackState, track_count);
    defer scratch.free(track_states);
    @memset(track_states, .{});
    defer {
        var index = track_states.len;
        while (index > 0) {
            index -= 1;
            track_states[index].search_bounds.deinit(scratch);
            track_states[index].largest_skipped.deinit(scratch);
            track_states[index].skipped.deinit(scratch);
        }
    }
    var dense_openings = try std.ArrayList(StartPosition).initCapacity(scratch, if (dense) track_count else 0);
    defer dense_openings.deinit(scratch);
    var span_positions = try std.ArrayList(StartPosition).initCapacity(scratch, track_count);
    defer span_positions.deinit(scratch);
    var span_window = try std.ArrayList(usize).initCapacity(scratch, track_count);
    defer span_window.deinit(scratch);
    const lane_placements = try scratch.alloc(LanePlacement, items.len);
    defer scratch.free(lane_placements);

    // Percentages that resolve against the container's width are treated as `auto` while that width is being
    // determined from the items, and then resolve against it. So if any item has such a percentage, the items
    // are placed a second time once a horizontal stacking axis has been sized. (A percentage of an indefinite
    // height stays `auto`.)
    const stacking_axis_size_was_indefinite = stacking_axis_inner_size == null;
    const stacking_axis_inset = content_box_inset.sum_axes().get(stacking_axis);
    var container_border_box = geometry.SIZE_F32_ZERO;
    var stacking_axis_content_box: f32 = 0;
    var stacking_range_end: f32 = 0;
    var is_second_pass = false;
    while (true) {
        const stacking_gap = stacking_gap_style.resolve(inner_node_size.get(stacking_axis) orelse 0);
        for (track_states) |*track| track.reset();
        @memset(lane_placements, .{});
        var cursor: usize = 0;
        stacking_range_end = 0;
        for (document_order) |index| {
            const item = &items[index];
            const is_definite = index < definite_count;
            const indexes = item.placement_indexes(grid_axis);
            const span: usize = (indexes.end - indexes.start) / 2;
            var start_track: usize = if (is_definite) indexes.start / 2 else blk: {
                // Candidate start lines are those within the tie threshold of the lowest running position
                // whose tracks are not collapsed; the first candidate at or after the cursor wins,
                // otherwise the first candidate.
                uncollapsed_span_positions(track_states, grid_axis_tracks, span, &span_positions, &span_window);
                var lowest: f32 = inf;
                for (span_positions.items) |candidate| lowest = math.f32_min(lowest, candidate.position);
                var first_candidate: ?usize = null;
                const start = for (span_positions.items) |candidate| {
                    if (!(candidate.position <= lowest + tie_threshold)) continue;
                    if (first_candidate == null) first_candidate = candidate.start;
                    if (candidate.start >= cursor) break candidate.start;
                } else first_candidate orelse 0;
                set_item_grid_axis_lines(item, grid_axis, grid_axis_counts, start, span);
                break :blk start;
            };
            var position = max_running_position(track_states[start_track .. start_track + span]);

            // The item's containing block is its grid area in the grid axis and the container's content box in the
            // stacking axis
            const area_lines = grid_axis_area(grid_axis_tracks, start_track, span, grid_axis_reversed);
            const area_size = inner_node_size.with(grid_axis, area_lines.end - area_lines.start);
            const margins = item.margins_axis_sums_with_baseline_shims(Tree, area_size.width, tree_ref);
            const margin_box_size = item.max_content_contribution(Tree, stacking_axis, tree_ref, area_size, area_size) + margins.get(stacking_axis);
            const outer_size = math.f32_max(0, margin_box_size);
            // A negative margin box eats into the gap that follows it, as in Chrome. (The spec floors the outer
            // size at zero before adding the gap.)
            const extent = math.f32_max(0, margin_box_size + stacking_gap);

            // Dense packing backfills a skipped space of the same track size instead, leaving the cursor as it
            // was while updating any open-end track's running position (step 4 of
            // https://drafts.csswg.org/css-grid-3/#grid-lanes-layout-algorithm)
            const backfill = if (dense)
                try find_dense_placement(scratch, track_states, grid_axis_tracks, .{ .start = start_track, .position = position }, span, is_definite, extent, tie_threshold, &dense_openings)
            else
                null;
            var alignment_space: f32 = inf;
            if (backfill) |found| {
                if (found.start != start_track) set_item_grid_axis_lines(item, grid_axis, grid_axis_counts, found.start, span);
                for (track_states[found.start .. found.start + span]) |*track| {
                    switch (try track.occupy(scratch, found.position, extent, index)) {
                        .skipped => |outcome| {
                            close_alignment_space(lane_placements, outcome.item_above, found.position, stacking_gap);
                            const space = if (outcome.below_end) |end| end - stacking_gap - (found.position + outer_size) else 0;
                            alignment_space = math.f32_min(alignment_space, space);
                        },
                        .open_end => |item_above| close_alignment_space(lane_placements, item_above, found.position, stacking_gap),
                    }
                }
                start_track = found.start;
                position = found.position;
            } else {
                if (!is_definite) cursor = start_track + span;
                for (track_states[start_track .. start_track + span]) |*track| {
                    const previous = try track.place(scratch, position, position + extent, index, dense);
                    close_alignment_space(lane_placements, previous, position, stacking_gap);
                }
            }
            stacking_range_end = math.f32_max(stacking_range_end, position + outer_size);
            lane_placements[index] = .{ .start_track = start_track, .span = span, .position = position, .outer_size = outer_size, .alignment_space = alignment_space };
        }
        if (is_second_pass) break;

        // 7. Resolve the container's stacking-axis size
        // When indefinite, this is the stacking range: https://drafts.csswg.org/css-grid-3/#intrinsic-sizes
        const stacking_axis_border_box = root.maybe_clamp_and_max(
            resolved_style_size.get(stacking_axis) orelse (stacking_range_end + stacking_axis_inset),
            min_size.get(stacking_axis),
            max_size.get(stacking_axis),
            padding_border_size.get(stacking_axis));
        container_border_box.set(grid_axis, grid_axis_border_box);
        container_border_box.set(stacking_axis, stacking_axis_border_box);
        if (inputs.run_mode == .compute_size) return layout.LayoutOutput.from_outer_size(container_border_box);
        stacking_axis_content_box = math.f32_max(0, stacking_axis_border_box - stacking_axis_inset);

        const needs_second_pass = stacking_axis_size_was_indefinite and !is_inline and
            (stacking_gap_style.value.uses_percentage() or for (items) |*item| {
                if (inline_size_uses_percentage(item)) break true;
            } else false);
        inner_node_size.set(stacking_axis, stacking_axis_content_box);
        if (!needs_second_pass) break;
        is_second_pass = true;
    }

    // The last item in each track may align into the space up to the content box end
    // (https://drafts.csswg.org/css-grid-3/#stacking-self-alignment)
    for (track_states) |*track| {
        const lane = &lane_placements[track.last_item orelse continue];
        lane.alignment_space = math.f32_min(lane.alignment_space, stacking_axis_content_box - (lane.position + lane.outer_size));
    }
    // Now that every item has a track, its baseline is shared with the items of that track only
    if (margin_box_baselines.len != 0) {
        for (start_tracks, lane_placements) |*start_track, *lane| start_track.* = lane.start_track;
        try shim_baseline_aligned_items(scratch, items, margin_box_baselines, track_count, start_tracks);
    }
    // Content distribution moves the stacking range as a whole
    // (https://drafts.csswg.org/css-grid-3/#stacking-content-alignment)
    var stacking_free_space = stacking_axis_content_box - stacking_range_end;
    if (stacking_axis_alignment.safety == .safe) stacking_free_space = math.f32_max(0, stacking_free_space);
    const stacking_content_offset: f32 = switch (stacking_axis_alignment.keyword) {
        .center, .space_around, .space_evenly => stacking_free_space / 2,
        .end, .flex_end => stacking_free_space,
        .normal, .start, .flex_start, .stretch, .space_between => 0,
    };

    // 8. Position the items
    // Items stack from the content box's start edge; a horizontal stacking axis follows the container's direction.
    // In RTL, the vertical scrollbar gutter is on the physical left, so the physical right content edge is
    // `width - border.right - padding.right`.
    const stacking_reversed = !is_inline and direction.is_rtl();
    const stacking_origin = if (is_inline)
        border.top + padding.top + stacking_content_offset
    else if (stacking_reversed)
        container_border_box.width - border.right - padding.right - stacking_content_offset
    else
        border.left + padding.left + stacking_content_offset;

    const padding_box_inset = border.add(geometry.Rect(f32){
        .left = if (direction.is_rtl()) scrollbar_gutter.x else 0,
        .right = if (direction.is_rtl()) 0 else scrollbar_gutter.x,
        .top = 0,
        .bottom = scrollbar_gutter.y,
    });
    const overflow_container = scrollable_overflow.ScrollableOverflowContainer{
        .parent_is_scroll_container = constants.is_scroll_container,
        .parent_size = .{ .width = container_border_box.width - padding_box_inset.horizontal_axis_sum(), .height = 0 },
        .reversed = .{ .x = direction.is_rtl(), .y = false },
        .padding = padding,
    };

    var item_overflow_rect = geometry.RECT_F32_ZERO;
    const container_alignment_styles = geometry.InBothAbsAxis(style.alignment.AlignItems){
        .horizontal = constants.justify_items,
        .vertical = constants.align_items,
    };
    const stacking_containing_block_size: ?f32 = if (is_inline and stacking_axis_size_was_indefinite) null else stacking_axis_content_box;
    for (document_order, 0..) |index, order| {
        const item = &items[index];
        const lane = &lane_placements[index];
        const grid_area_lines = grid_axis_area(grid_axis_tracks, lane.start_track, lane.span, grid_axis_reversed);
        // The stacking-axis alignment container is the item's margin box plus the free space after it
        // (https://drafts.csswg.org/css-grid-3/#stacking-self-alignment)
        const stacking_extent = lane.outer_size + math.f32_max(0, lane.alignment_space);
        const stacking_area_lines: Line(f32) = if (stacking_reversed)
            .{ .start = stacking_origin - lane.position - stacking_extent, .end = stacking_origin - lane.position }
        else
            .{ .start = stacking_origin + lane.position, .end = stacking_origin + lane.position + stacking_extent };
        // The item's containing block is its grid area in the grid axis and the container's content box in the
        // stacking axis
        var containing_block_size = SIZE_NONE;
        containing_block_size.set(grid_axis, grid_area_lines.end - grid_area_lines.start);
        containing_block_size.set(stacking_axis, stacking_containing_block_size);
        const horizontal = if (is_inline) grid_area_lines else stacking_area_lines;
        const vertical = if (is_inline) stacking_area_lines else grid_area_lines;
        const result = try alignment.align_and_position_item(
            Tree,
            tree_ref,
            item.node,
            @intCast(order),
            .{ .left = horizontal.start, .right = horizontal.end, .top = vertical.start, .bottom = vertical.end },
            containing_block_size,
            container_alignment_styles,
            // `normal` self-alignment behaves as `start` in the stacking axis
            // (https://drafts.csswg.org/css-grid-3/#stacking-self-alignment), not as `stretch`
            .{ .horizontal = !is_inline, .vertical = is_inline },
            item.baseline_shim,
            direction,
            padding_box_inset,
            &overflow_container,
            &item.oof_candidates);
        item.y_position = result.y;
        item.height = result.height;
        item.baseline = result.baseline;
        item_overflow_rect = item_overflow_rect.@"union"(result.contribution);
    }

    // 9. Record the detailed grid lanes info and collect hidden and absolutely positioned children
    // The info is stored before the out-of-flow positioning pass so that the pass can resolve the grid areas of
    // out-of-flow boxes whose containing block is this container
    const detailed = try allocator.create(DetailedGridLanesInfo);
    detailed.* = .{ .arena = std.heap.ArenaAllocator.init(allocator), .grid_axis = abs_grid_axis };
    {
        errdefer deinitDetailedGridLanesInfo(detailed, allocator);
        const detail_alloc = detailed.arena.allocator();
        const line_names = try line_resolver.names.detailed_line_names(detail_alloc, abs_grid_axis);
        detailed.tracks = try root.DetailedGridTracksInfo.from_grid_tracks_and_track_count(detail_alloc, grid_axis_counts, grid_axis_tracks, line_names);
        const item_infos = try detail_alloc.alloc(DetailedGridLanesItemInfo, items.len);
        for (document_order, item_infos) |index, *info| {
            const indexes = items[index].placement_indexes(grid_axis);
            info.* = .{ .start = indexes.start / 2 + 1, .end = indexes.end / 2 + 1 };
        }
        detailed.items = item_infos;
        detailed.line_names = try line_resolver.names.toOwnedIndex(detail_alloc);
        try TreeApi.set_detailed_grid_lanes_info(tree_ref, node_id, @ptrCast(detailed), deinitDetailedGridLanesInfo);
    }
    const padding_box = geometry.Rect(f32){
        .left = padding_box_inset.left,
        .right = container_border_box.width - padding_box_inset.right,
        .top = padding_box_inset.top,
        .bottom = container_border_box.height - padding_box_inset.bottom,
    };

    var oof_candidates: layout.OofCandidates = .empty;
    const containing_block_claims = node_style.is_containing_block();
    var order: u32 = @intCast(items.len);
    var next_in_flow: usize = 0;
    for (0..child_count) |index| {
        if (next_in_flow < items.len and items[document_order[next_in_flow]].source_order == index) {
            try oof.appendCandidates(scratch, &oof_candidates, &items[document_order[next_in_flow]].oof_candidates);
            next_in_flow += 1;
            continue;
        }

        const child = try TreeApi.child_at(tree_ref, node_id, index);
        const child_style = TreeApi.get_style(tree_ref, child);
        if (child_style.box_generation_mode() == .none) {
            try TreeApi.set_unrounded_layout(tree_ref, child, layout.Layout.with_order(order));
            _ = try TreeApi.perform_child_layout(
                tree_ref,
                child,
                SIZE_NONE,
                SIZE_NONE,
                .{ .width = .max_content, .height = .max_content },
                .inherent_size,
                LINE_FALSE);
            order += 1;
            continue;
        }

        const position = child_style.get(.position);
        const item_direction = child_style.get(.direction);
        const justify_self = common.alignment.resolve_self_relative(child_style.get(.justify_self) orelse constants.justify_items, item_direction, direction, true);
        const align_self = common.alignment.resolve_self_relative(child_style.get(.align_self) orelse constants.align_items, item_direction, direction, false);

        const area = if (containing_block_claims.for_position(position))
            detailed.resolve_absolute_grid_area(child_style.get(.grid_row), child_style.get(.grid_column), direction, padding_box)
        else
            geometry.Rect(f32){
                .left = padding_box.left + padding.left,
                .right = padding_box.right - padding.right,
                .top = padding_box.top + padding.top,
                .bottom = padding_box.bottom - padding.bottom,
            };

        try oof_candidates.append(scratch, .{
            .node = child,
            .order = order,
            .position = position,
            .static_position = .{
                .x = root.static_position_for_axis(justify_self, .{ .start = area.left, .end = area.right }, direction.is_rtl()),
                .y = root.static_position_for_axis(align_self, .{ .start = area.top, .end = area.bottom }, false),
            },
        });
        order += 1;
    }

    return .{
        .size = container_border_box,
        .scrollable_overflow_rect = root.gridFinalizeOverflow(item_overflow_rect, container_border_box, border, scrollbar_gutter, padding, direction, constants.is_scroll_container),
        .baselines = layout.Baselines.from_first(if (node_style.get(.contain).suppresses_baseline())
            null
        else
            try container_baseline(scratch, items, lane_placements, document_order, grid_axis, track_count)),
        .oof_candidates = oof_candidates,
        .oof_positioning_area = .{
            .size = container_border_box.sub(padding_box_inset.sum_axes()),
            .offset = .{ .x = padding_box_inset.left, .y = padding_box_inset.top },
        },
    };
}

/// <https://drafts.csswg.org/css-grid-3/#grid-lanes-baseline-alignment>
fn container_baseline(scratch: Allocator, items: []const GridItem, lane_placements: []const LanePlacement, document_order: []const usize, grid_axis: AbstractAxis, track_count: usize) !?f32 {
    if (items.len == 0) return null;
    if (grid_axis == .block) {
        // As for a grid: a baseline-aligned item of the first occupied row, or else that row's first item
        var first_row: u16 = std.math.maxInt(u16);
        for (items) |*item| first_row = @min(first_row, item.row_indexes.start);
        var first_item: ?*const GridItem = null;
        const item = for (document_order) |index| {
            const candidate = &items[index];
            if (candidate.row_indexes.start != first_row) continue;
            if (candidate.participates_in_baseline_alignment()) break candidate;
            if (first_item == null) first_item = candidate;
        } else first_item.?;
        return item.y_position + (item.baseline orelse item.height);
    }
    // The highest baseline among the items placed first in each track. Only if none of those items has
    // a baseline is one synthesized from their bottom edges.
    const first_items = try scratch.alloc(?usize, track_count);
    defer scratch.free(first_items);
    @memset(first_items, null);
    for (document_order) |index| {
        const lane = &lane_placements[index];
        for (first_items[lane.start_track .. lane.start_track + lane.span]) |*first_item| {
            if (first_item.* == null or lane.position < lane_placements[first_item.*.?].position) first_item.* = index;
        }
    }
    var baseline: f32 = inf;
    var synthesized_baseline: f32 = inf;
    for (first_items) |first_item| {
        const item = &items[first_item orelse continue];
        if (item.baseline) |item_baseline|
            baseline = math.f32_min(baseline, item.y_position + item_baseline)
        else
            synthesized_baseline = math.f32_min(synthesized_baseline, item.y_position + item.height);
    }
    return if (std.math.isFinite(baseline)) baseline else synthesized_baseline;
}
