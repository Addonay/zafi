//! Port of Taffy's `examples/parley/` text-shaping integration example.
//!
//! Taffy's Rust example integrates the `parley` crate using a two-phase
//! stateful text layout object (`calculate_content_widths` -> `break_all_lines`
//! -> `height`). To keep zafi dependency-free, this Zig port models the same
//! stateful text-layout lifecycle with a self-contained proportional-width
//! word-wrapper using the same font size (14px), line height (16px), text,
//! image (400x300), and 200px column flex container.

const std = @import("std");
const zafi = @import("zafi");
const p = zafi.prelude;

const image = @import("common/image.zig");
const text = @import("common/text.zig");

const ContentWidths = struct {
    min: f32,
    max: f32,
};

/// Minimal self-contained analogue of a stateful text layout engine (such as
/// Parley / HarfBuzz + line breaker): shaped once at node creation, queried for
/// min/max content widths, and line-broken against the width chosen by zafi.
const TextLayout = struct {
    source: []const u8,
    font_size: f32,
    line_height: f32,
    line_count: usize = 0,

    fn build(source: []const u8, font_size: f32, line_height: f32) TextLayout {
        return .{
            .source = source,
            .font_size = font_size,
            .line_height = line_height,
        };
    }

    /// Approximate glyph advance width for ASCII characters at `font_size`.
    fn glyphAdvance(self: *const TextLayout, ch: u8) f32 {
        const factor: f32 = switch (ch) {
            ' ', 'i', 'l', 't', 'I', '.', ',' => 0.32,
            'f', 'j', 'r' => 0.40,
            'm', 'w', 'M', 'W' => 0.80,
            'A'...'H', 'J'...'L', 'N'...'V', 'X'...'Z' => 0.65,
            else => 0.55,
        };
        return self.font_size * factor;
    }

    fn wordWidth(self: *const TextLayout, word: []const u8) f32 {
        var total: f32 = 0.0;
        for (word) |ch| total += self.glyphAdvance(ch);
        return total;
    }

    fn calculateContentWidths(self: *const TextLayout) ContentWidths {
        const space_w = self.glyphAdvance(' ');
        var min_w: f32 = 0.0;
        var max_w: f32 = 0.0;
        var first = true;
        var words = std.mem.tokenizeAny(u8, self.source, " \t\n\r");
        while (words.next()) |word| {
            const w = self.wordWidth(word);
            min_w = @max(min_w, w);
            if (!first) max_w += space_w;
            max_w += w;
            first = false;
        }
        return .{ .min = min_w, .max = max_w };
    }

    fn breakAllLines(self: *TextLayout, max_advance: ?f32) void {
        const space_w = self.glyphAdvance(' ');
        var lines: usize = 0;
        var line_w: f32 = 0.0;
        var words = std.mem.tokenizeAny(u8, self.source, " \t\n\r");
        while (words.next()) |word| {
            const w = self.wordWidth(word);
            if (lines == 0) {
                lines = 1;
                line_w = w;
            } else if (max_advance) |limit| {
                if (line_w + space_w + w > limit) {
                    lines += 1;
                    line_w = w;
                } else {
                    line_w += space_w + w;
                }
            } else {
                line_w += space_w + w;
            }
        }
        self.line_count = lines;
    }

    fn height(self: *const TextLayout) f32 {
        return @as(f32, @floatFromInt(self.line_count)) * self.line_height;
    }
};

const ParleyTextContext = struct {
    layout: TextLayout,

    fn init(source: []const u8, font_size: f32, line_height: f32) ParleyTextContext {
        return .{ .layout = TextLayout.build(source, font_size, line_height) };
    }

    fn measure(
        self: *ParleyTextContext,
        known_dimensions: zafi.Size(?f32),
        available_space: zafi.Size(zafi.AvailableSpace),
    ) zafi.Size(f32) {
        const width: f32 = known_dimensions.width orelse blk: {
            const widths = self.layout.calculateContentWidths();
            const raw: f32 = switch (available_space.width) {
                .min_content => widths.min,
                .max_content => widths.max,
                .definite => |limit| @max(@min(limit, widths.max), widths.min),
            };
            break :blk @ceil(raw);
        };

        self.layout.breakAllLines(width);
        const h: f32 = known_dimensions.height orelse self.layout.height();

        return .{ .width = width, .height = h };
    }
};

const NodeContext = union(enum) {
    text: ParleyTextContext,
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

    const ctx: *NodeContext = @ptrCast(@alignCast(raw_ctx orelse return .{ .width = 0, .height = 0 }));
    return switch (ctx.*) {
        .text => |*t| t.measure(known_dimensions, available_space),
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

    var text_ctx = NodeContext{
        .text = ParleyTextContext.init(text.LOREM_IPSUM, 14.0, 16.0),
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
