const std = @import("std");
const zafi = @import("zafi");
const Size = zafi.Size;
const AvailableSpace = zafi.AvailableSpace;
const AbsoluteAxis = zafi.geometry.AbsoluteAxis;

pub const LOREM_IPSUM =
    "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua. Ut enim ad minim veniam, quis nostrud exercitation ullamco laboris nisi ut aliquip ex ea commodo consequat. Duis aute irure dolor in reprehenderit in voluptate velit esse cillum dolore eu fugiat nulla pariatur. Excepteur sint occaecat cupidatat non proident, sunt in culpa qui officia deserunt mollit anim id est laborum.";

pub const FontMetrics = struct {
    char_width: f32,
    char_height: f32,
};

pub const WritingMode = enum {
    horizontal,
    vertical,
};

pub const TextContext = struct {
    text_content: []const u8,
    writing_mode: WritingMode,
};

pub fn text_measure_function(
    known_dimensions: Size(?f32),
    available_space: Size(AvailableSpace),
    text_context: *const TextContext,
    font_metrics: *const FontMetrics,
) Size(f32) {
    const inline_axis: AbsoluteAxis = switch (text_context.writing_mode) {
        .horizontal => .horizontal,
        .vertical => .vertical,
    };
    const block_axis = inline_axis.other_axis();

    var min_line_length: usize = 0;
    var max_line_length: usize = 0;
    var has_words = false;
    var words = std.mem.tokenizeAny(u8, text_context.text_content, " \t\n\r");
    while (words.next()) |word| {
        has_words = true;
        min_line_length = @max(min_line_length, word.len);
        max_line_length += word.len;
    }

    if (!has_words) {
        return .{ .width = 0, .height = 0 };
    }

    const min_inline = @as(f32, @floatFromInt(min_line_length)) * font_metrics.char_width;
    const max_inline = @as(f32, @floatFromInt(max_line_length)) * font_metrics.char_width;

    const inline_size: f32 = known_dimensions.get_abs(inline_axis) orelse switch (available_space.get_abs(inline_axis)) {
        .min_content => min_inline,
        .max_content => max_inline,
        .definite => |limit| @max(@min(limit, max_inline), min_inline),
    };

    const block_size: f32 = known_dimensions.get_abs(block_axis) orelse blk: {
        const inline_line_length: usize = @intFromFloat(@max(0.0, @floor(inline_size / font_metrics.char_width)));
        var line_count: usize = 1;
        var current_line_length: usize = 0;
        var wrap_words = std.mem.tokenizeAny(u8, text_context.text_content, " \t\n\r");
        while (wrap_words.next()) |word| {
            if (current_line_length == 0) {
                // first word on line
                current_line_length = word.len;
            } else if (current_line_length + word.len + 1 > inline_line_length) {
                // every word past the first checks line length including the space
                line_count += 1;
                current_line_length = word.len;
            } else {
                // add the word and a space
                current_line_length += word.len + 1;
            }
        }
        break :blk @as(f32, @floatFromInt(line_count)) * font_metrics.char_height;
    };

    return switch (text_context.writing_mode) {
        .horizontal => .{ .width = inline_size, .height = block_size },
        .vertical => .{ .width = block_size, .height = inline_size },
    };
}
