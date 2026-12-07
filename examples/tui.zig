//! Interactive Terminal UI (TUI) built directly on zafi with zero dependencies.
//!
//! Demonstrates the complete UI integration loop:
//!   1. Immediate-mode frame rebuild (`tree.clear()` + per-frame arena)
//!   2. Dynamic text measurement via `compute_layout_with_measure`
//!   3. Flexbox + responsive CSS Grid + collapsible panels (`display: .none`)
//!   4. Scrollable containers using `layout.scrollable_overflow_rect` + clipping
//!      + reserved `scrollbar_width` gutter
//!   5. Out-of-flow (`position: .absolute`) modal overlay rendered through
//!      `hoisted_child_count` / `get_hoisted_child_id`
//!   6. Single-flush 24-bit ANSI cell framebuffer with flicker-free updates
//!
//! Run interactively in a terminal:
//!   zig build example-tui
//!
//! Render a single non-interactive frame (also automatic when stdout is piped):
//!   zig build example-tui -- --snapshot
//!   zig build example-tui -- --snapshot --modal --size 100x30

const std = @import("std");
const builtin = @import("builtin");
const zafi = @import("zafi");
const p = zafi.prelude;

const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,

    fn eql(a: Rgb, b: Rgb) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b;
    }
};

const Palette = struct {
    const bg: Rgb = .{ .r = 18, .g = 21, .b = 29 };
    const surface: Rgb = .{ .r = 26, .g = 31, .b = 43 };
    const surface_hi: Rgb = .{ .r = 37, .g = 45, .b = 64 };
    const border: Rgb = .{ .r = 66, .g = 78, .b = 104 };
    const border_focus: Rgb = .{ .r = 122, .g = 162, .b = 247 };
    const accent: Rgb = .{ .r = 122, .g = 162, .b = 247 };
    const mint: Rgb = .{ .r = 115, .g = 218, .b = 202 };
    const amber: Rgb = .{ .r = 224, .g = 175, .b = 104 };
    const coral: Rgb = .{ .r = 247, .g = 118, .b = 142 };
    const text: Rgb = .{ .r = 218, .g = 224, .b = 238 };
    const muted: Rgb = .{ .r = 136, .g = 148, .b = 176 };
    const dark_text: Rgb = .{ .r = 18, .g = 21, .b = 29 };
};

// ---------------------------------------------------------------------------
// 1. Cell-grid framebuffer with clip rectangles and ANSI truecolor output
// ---------------------------------------------------------------------------

const Cell = struct {
    ch: u21 = ' ',
    fg: Rgb = Palette.text,
    bg: Rgb = Palette.bg,
    bold: bool = false,
    dim: bool = false,
};

const ClipRect = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    fn intersect(a: ClipRect, b: ClipRect) ClipRect {
        return .{
            .x0 = @max(a.x0, b.x0),
            .y0 = @max(a.y0, b.y0),
            .x1 = @min(a.x1, b.x1),
            .y1 = @min(a.y1, b.y1),
        };
    }

    fn contains(self: ClipRect, x: i32, y: i32) bool {
        return x >= self.x0 and x < self.x1 and y >= self.y0 and y < self.y1;
    }
};

const Canvas = struct {
    allocator: std.mem.Allocator,
    width: usize = 0,
    height: usize = 0,
    cells: std.ArrayListUnmanaged(Cell) = .empty,
    ansi: std.ArrayListUnmanaged(u8) = .empty,

    fn init(allocator: std.mem.Allocator) Canvas {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *Canvas) void {
        self.cells.deinit(self.allocator);
        self.ansi.deinit(self.allocator);
    }

    fn resize(self: *Canvas, width: usize, height: usize) !void {
        self.width = width;
        self.height = height;
        try self.cells.resize(self.allocator, width * height);
        @memset(self.cells.items, .{});
    }

    fn fullClip(self: *const Canvas) ClipRect {
        return .{
            .x0 = 0,
            .y0 = 0,
            .x1 = @intCast(self.width),
            .y1 = @intCast(self.height),
        };
    }

    fn put(self: *Canvas, clip: ClipRect, x: i32, y: i32, cell: Cell) void {
        if (!clip.contains(x, y)) return;
        const ux: usize = @intCast(x);
        const uy: usize = @intCast(y);
        if (ux >= self.width or uy >= self.height) return;
        self.cells.items[uy * self.width + ux] = cell;
    }

    fn fillRect(self: *Canvas, clip: ClipRect, x: i32, y: i32, w: i32, h: i32, bg: Rgb) void {
        if (w <= 0 or h <= 0) return;
        const x0 = @max(x, clip.x0);
        const y0 = @max(y, clip.y0);
        const x1 = @min(x + w, clip.x1);
        const y1 = @min(y + h, clip.y1);
        if (x0 >= x1 or y0 >= y1) return;
        var row = y0;
        while (row < y1) : (row += 1) {
            var col = x0;
            while (col < x1) : (col += 1) {
                self.cells.items[@as(usize, @intCast(row)) * self.width + @as(usize, @intCast(col))] = .{
                    .ch = ' ',
                    .fg = Palette.text,
                    .bg = bg,
                };
            }
        }
    }

    fn dimAll(self: *Canvas) void {
        for (self.cells.items) |*cell| {
            cell.fg = .{ .r = cell.fg.r / 3, .g = cell.fg.g / 3, .b = cell.fg.b / 3 };
            cell.bg = .{ .r = cell.bg.r / 2, .g = cell.bg.g / 2, .b = cell.bg.b / 2 };
            cell.bold = false;
            cell.dim = true;
        }
    }

    fn drawBorder(
        self: *Canvas,
        clip: ClipRect,
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        fg: Rgb,
        bg: Rgb,
        title: ?[]const u8,
        title_fg: Rgb,
    ) void {
        if (w < 2 or h < 2) return;
        const right = x + w - 1;
        const bottom = y + h - 1;

        self.put(clip, x, y, .{ .ch = '╭', .fg = fg, .bg = bg });
        self.put(clip, right, y, .{ .ch = '╮', .fg = fg, .bg = bg });
        self.put(clip, x, bottom, .{ .ch = '╰', .fg = fg, .bg = bg });
        self.put(clip, right, bottom, .{ .ch = '╯', .fg = fg, .bg = bg });

        var col = x + 1;
        while (col < right) : (col += 1) {
            self.put(clip, col, y, .{ .ch = '─', .fg = fg, .bg = bg });
            self.put(clip, col, bottom, .{ .ch = '─', .fg = fg, .bg = bg });
        }
        var row = y + 1;
        while (row < bottom) : (row += 1) {
            self.put(clip, x, row, .{ .ch = '│', .fg = fg, .bg = bg });
            self.put(clip, right, row, .{ .ch = '│', .fg = fg, .bg = bg });
        }

        if (title) |t| {
            if (w > 4 and t.len > 0) {
                var tx = x + 2;
                const max_tx = right - 1;
                if (tx < max_tx) {
                    self.put(clip, tx, y, .{ .ch = ' ', .fg = title_fg, .bg = bg, .bold = true });
                    tx += 1;
                }
                for (t) |byte| {
                    if (tx >= max_tx - 1) break;
                    self.put(clip, tx, y, .{ .ch = byte, .fg = title_fg, .bg = bg, .bold = true });
                    tx += 1;
                }
                if (tx < max_tx) {
                    self.put(clip, tx, y, .{ .ch = ' ', .fg = title_fg, .bg = bg, .bold = true });
                }
            }
        }
    }

    fn drawText(
        self: *Canvas,
        clip: ClipRect,
        x: i32,
        y: i32,
        max_w: i32,
        str: []const u8,
        fg: Rgb,
        bg: Rgb,
        bold: bool,
        dim: bool,
    ) void {
        if (max_w <= 0) return;
        var col: i32 = 0;
        var iter = std.unicode.Utf8Iterator{ .bytes = str, .i = 0 };
        while (iter.nextCodepoint()) |cp| {
            if (col >= max_w) break;
            if (cp == '\n') break;
            self.put(clip, x + col, y, .{ .ch = cp, .fg = fg, .bg = bg, .bold = bold, .dim = dim });
            col += 1;
        }
    }

    fn drawWrappedText(
        self: *Canvas,
        clip: ClipRect,
        x: i32,
        y: i32,
        max_w: i32,
        max_h: i32,
        str: []const u8,
        fg: Rgb,
        bg: Rgb,
        bold: bool,
        dim: bool,
    ) void {
        if (max_w <= 0 or max_h <= 0) return;
        const limit: usize = @intCast(max_w);
        var line: i32 = 0;
        var col: usize = 0;

        var words = std.mem.tokenizeAny(u8, str, " \t\n\r");
        while (words.next()) |word| {
            const wlen = word.len;
            if (col == 0) {
                // Start of line
            } else if (col + 1 + wlen > limit) {
                line += 1;
                col = 0;
            } else {
                if (line < max_h) {
                    self.put(clip, x + @as(i32, @intCast(col)), y + line, .{
                        .ch = ' ',
                        .fg = fg,
                        .bg = bg,
                        .bold = bold,
                        .dim = dim,
                    });
                }
                col += 1;
            }
            if (line >= max_h) break;
            for (word) |byte| {
                if (col >= limit) {
                    line += 1;
                    col = 0;
                    if (line >= max_h) break;
                }
                self.put(clip, x + @as(i32, @intCast(col)), y + line, .{
                    .ch = byte,
                    .fg = fg,
                    .bg = bg,
                    .bold = bold,
                    .dim = dim,
                });
                col += 1;
            }
        }
    }

    fn drawScrollbar(
        self: *Canvas,
        clip: ClipRect,
        x: i32,
        y: i32,
        track_h: i32,
        content_h: f32,
        scroll_y: f32,
        bg: Rgb,
    ) void {
        if (track_h <= 0) return;
        const th_f: f32 = @floatFromInt(track_h);
        const max_scroll = @max(0.0, content_h - th_f);
        const thumb_h: i32 = if (content_h <= th_f or content_h <= 0)
            track_h
        else
            @max(1, @as(i32, @intFromFloat(@round(th_f * (th_f / content_h)))));
        const travel = @max(0, track_h - thumb_h);
        const thumb_top: i32 = if (max_scroll <= 0)
            0
        else
            @intFromFloat(@round((scroll_y / max_scroll) * @as(f32, @floatFromInt(travel))));

        var row: i32 = 0;
        while (row < track_h) : (row += 1) {
            const is_thumb = row >= thumb_top and row < thumb_top + thumb_h;
            self.put(clip, x, y + row, .{
                .ch = if (is_thumb) '█' else '░',
                .fg = if (is_thumb) Palette.accent else Palette.border,
                .bg = bg,
            });
        }
    }

    /// Encode the full cell grid to ANSI truecolor bytes and flush in one write.
    fn present(self: *Canvas, io: std.Io, out_file: std.Io.File, interactive: bool) !void {
        self.ansi.clearRetainingCapacity();
        var buf: [64]u8 = undefined;

        if (interactive) {
            // Move cursor home without clearing first (avoids flicker).
            try self.ansi.appendSlice(self.allocator, "\x1b[H");
        }

        var prev_fg: ?Rgb = null;
        var prev_bg: ?Rgb = null;
        var prev_bold: bool = false;
        var prev_dim: bool = false;

        for (0..self.height) |row| {
            for (0..self.width) |col| {
                const cell = self.cells.items[row * self.width + col];
                const style_changed = prev_fg == null or
                    !Rgb.eql(prev_fg.?, cell.fg) or
                    !Rgb.eql(prev_bg.?, cell.bg) or
                    prev_bold != cell.bold or
                    prev_dim != cell.dim;

                if (style_changed) {
                    const attr: []const u8 = if (cell.bold) "0;1" else if (cell.dim) "0;2" else "0";
                    const seq = std.fmt.bufPrint(
                        &buf,
                        "\x1b[{s};38;2;{d};{d};{d};48;2;{d};{d};{d}m",
                        .{ attr, cell.fg.r, cell.fg.g, cell.fg.b, cell.bg.r, cell.bg.g, cell.bg.b },
                    ) catch unreachable;
                    try self.ansi.appendSlice(self.allocator, seq);
                    prev_fg = cell.fg;
                    prev_bg = cell.bg;
                    prev_bold = cell.bold;
                    prev_dim = cell.dim;
                }

                var utf8_buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cell.ch, &utf8_buf) catch 1;
                try self.ansi.appendSlice(self.allocator, utf8_buf[0..len]);
            }
            try self.ansi.appendSlice(self.allocator, "\x1b[0m");
            prev_fg = null;
            prev_bg = null;
            prev_bold = false;
            prev_dim = false;

            if (row + 1 < self.height) {
                try self.ansi.appendSlice(self.allocator, if (interactive) "\r\n" else "\n");
            } else if (!interactive) {
                try self.ansi.appendSlice(self.allocator, "\n");
            }
        }

        try out_file.writeStreamingAll(io, self.ansi.items);
    }
};

// ---------------------------------------------------------------------------
// 2. Widget metadata + zafi leaf measurement callback
// ---------------------------------------------------------------------------

const WidgetKind = enum {
    root,
    panel,
    header,
    badge,
    nav_item,
    card,
    paragraph,
    scroll_box,
    log_line,
    footer,
    modal_backdrop,
    modal_card,
};

const Widget = struct {
    kind: WidgetKind,
    title: ?[]const u8 = null,
    text: []const u8 = "",
    value: []const u8 = "",
    fg: Rgb = Palette.text,
    bg: Rgb = Palette.surface,
    border_fg: Rgb = Palette.border,
    title_fg: Rgb = Palette.accent,
    bold: bool = false,
    dim: bool = false,
    selected: bool = false,
    scroll_y: f32 = 0.0,
    is_scroll_log: bool = false,
    tag_name: ?[]const u8 = null,
};

/// Exact word-wrap measurement used by `zafi.compute_layout_with_measure`.
/// Shares the exact wrapping rules of `Canvas.drawWrappedText` so text height
/// computed during layout always matches what gets drawn.
fn measureWrappedText(
    source: []const u8,
    known_dimensions: zafi.Size(?f32),
    available_space: zafi.Size(zafi.AvailableSpace),
) zafi.Size(f32) {
    var min_w: usize = 0;
    var max_w: usize = 0;
    var first = true;
    var words = std.mem.tokenizeAny(u8, source, " \t\n\r");
    while (words.next()) |word| {
        min_w = @max(min_w, word.len);
        if (!first) max_w += 1;
        max_w += word.len;
        first = false;
    }
    if (first) return .{ .width = 0, .height = 0 };

    const min_f: f32 = @floatFromInt(min_w);
    const max_f: f32 = @floatFromInt(max_w);
    const width: f32 = known_dimensions.width orelse switch (available_space.width) {
        .min_content => min_f,
        .max_content => max_f,
        .definite => |limit| @max(1.0, @min(limit, max_f)),
    };

    const height: f32 = known_dimensions.height orelse blk: {
        const limit: usize = @max(1, @as(usize, @intFromFloat(@floor(width))));
        var lines: usize = 1;
        var col: usize = 0;
        var iter = std.mem.tokenizeAny(u8, source, " \t\n\r");
        while (iter.next()) |word| {
            if (col == 0) {
                col = word.len;
            } else if (col + 1 + word.len > limit) {
                lines += 1;
                col = word.len;
            } else {
                col += 1 + word.len;
            }
            while (col > limit) {
                lines += 1;
                col -= limit;
            }
        }
        break :blk @floatFromInt(lines);
    };

    return .{ .width = width, .height = height };
}

fn measureWidgetSize(
    raw_ctx: ?*anyopaque,
    known_dimensions: zafi.Size(?f32),
    available_space: zafi.Size(zafi.AvailableSpace),
) zafi.Size(f32) {
    const widget: *const Widget = @ptrCast(@alignCast(raw_ctx orelse return .{ .width = 0, .height = 0 }));
    return switch (widget.kind) {
        .paragraph => measureWrappedText(widget.text, known_dimensions, available_space),
        .log_line => .{
            .width = known_dimensions.width orelse @floatFromInt(widget.text.len),
            .height = known_dimensions.height orelse 1,
        },
        .badge => .{
            .width = known_dimensions.width orelse @floatFromInt(widget.text.len + 2),
            .height = known_dimensions.height orelse 1,
        },
        .nav_item => .{
            .width = known_dimensions.width orelse @floatFromInt(widget.text.len + 4),
            .height = known_dimensions.height orelse 1,
        },
        else => .{
            .width = known_dimensions.width orelse 0,
            .height = known_dimensions.height orelse 0,
        },
    };
}

fn measureCallback(
    raw_ctx: ?*anyopaque,
    inputs: zafi.LayoutInput,
    _: zafi.NodeId,
    node_style: *const zafi.Style,
) zafi.LayoutOutput {
    return zafi.compute_leaf_layout(inputs, node_style, raw_ctx, measureWidgetSize);
}

// ---------------------------------------------------------------------------
// 3. Application state + UI tree builder (immediate-mode over zafi.Tree)
// ---------------------------------------------------------------------------

const Tab = enum(usize) {
    dashboard = 0,
    layout_lab = 1,
    scroll_clip = 2,
    shortcuts = 3,

    const labels = [_][]const u8{
        "Dashboard",
        "Layout Lab",
        "Scroll & Clip",
        "Shortcuts",
    };

    const descriptions = [_][]const u8{
        "Every box in this terminal is positioned by zafi in real time. Resize your terminal window or press [s] to toggle the sidebar and watch this paragraph reflow through compute_layout_with_measure while pushing the scrollable log cleanly below it.",
        "Press [g] to switch the metric strip above between CSS Grid (3/2/1 responsive fr columns depending on terminal width) and Flexbox wrap. Zafi handles grid track sizing, gaps, borders, and padding in integer terminal cells with zero dependencies.",
        "The Event Log below sets overflow.y = .scroll and scrollbar_width = 1. Zafi reserves a 1-column scrollbar gutter and computes layout.scrollable_overflow_rect so scroll clamping and the scrollbar thumb stay exact at any height.",
        "Controls: j/k or Up/Down navigate tabs, s toggles the sidebar (display: .none), g toggles Grid vs Flex Wrap, u/d or PgUp/PgDn scroll the log, Enter appends a live event, m toggles the position: .absolute modal overlay, and q quits.",
    };
};

const BoxRect = struct { x: f32 = 0, y: f32 = 0, w: f32 = 0, h: f32 = 0 };

const max_log_entries: usize = 200;

const AppState = struct {
    allocator: std.mem.Allocator,
    active_tab: usize = 0,
    show_sidebar: bool = true,
    use_grid: bool = true,
    show_modal: bool = false,
    scroll_y: f32 = 0.0,
    max_scroll_y: f32 = 0.0,
    last_layout_us: u64 = 0,
    last_node_count: usize = 0,
    last_main_rect: BoxRect = .{},
    last_log_rect: BoxRect = .{},
    event_counter: usize = 0,
    logs: std.ArrayListUnmanaged([]u8) = .empty,

    fn init(allocator: std.mem.Allocator) !AppState {
        var state = AppState{ .allocator = allocator };
        const seed_logs = [_][]const u8{
            "00:00.00  init      zafi.Tree initialized (no external deps)",
            "00:00.01  layout    root flex column bound to terminal viewport",
            "00:00.02  grid      responsive 1fr metric cards attached",
            "00:00.03  measure   word-wrapping text callback registered",
            "00:00.04  scroll    overflow.y = .scroll, scrollbar_width = 1",
            "00:00.05  oof       position: .absolute modal ready on root CB",
            "00:00.06  tip       press [s] to collapse or expand the sidebar",
            "00:00.07  tip       press [g] to toggle CSS Grid vs Flex Wrap",
            "00:00.08  tip       press [m] to open the out-of-flow modal",
            "00:00.09  tip       press [u]/[d] or PgUp/PgDn to scroll logs",
            "00:00.10  tip       press [Enter] to append a new live log line",
            "00:00.11  tip       resize your terminal to watch live reflow",
        };
        for (seed_logs) |line| {
            try state.logs.append(allocator, try allocator.dupe(u8, line));
        }
        return state;
    }

    fn deinit(self: *AppState) void {
        for (self.logs.items) |line| self.allocator.free(line);
        self.logs.deinit(self.allocator);
    }

    fn pushLog(self: *AppState, comptime fmt: []const u8, args: anytype) !void {
        self.event_counter += 1;
        const msg = try std.fmt.allocPrint(self.allocator, "evt #{d:0>3}  " ++ fmt, .{self.event_counter} ++ args);
        if (self.logs.items.len >= max_log_entries) {
            self.allocator.free(self.logs.orderedRemove(0));
        }
        try self.logs.append(self.allocator, msg);
    }
};

fn lpRect(v: f32) zafi.Rect(zafi.LengthPercentage) {
    const l = zafi.LengthPercentage.length(v);
    return .{ .left = l, .right = l, .top = l, .bottom = l };
}

fn lpRectXY(x: f32, y: f32) zafi.Rect(zafi.LengthPercentage) {
    const lx = zafi.LengthPercentage.length(x);
    const ly = zafi.LengthPercentage.length(y);
    return .{ .left = lx, .right = lx, .top = ly, .bottom = ly };
}

fn newWidget(arena: std.mem.Allocator, value: Widget) !*Widget {
    const ptr = try arena.create(Widget);
    ptr.* = value;
    return ptr;
}

const BuiltTree = struct {
    root: zafi.NodeId,
    main_col: zafi.NodeId,
    log_box: zafi.NodeId,
};

const grid_3_cols = [_]zafi.GridTemplateComponent{
    .{ .single = p.fr(1.0) },
    .{ .single = p.fr(1.0) },
    .{ .single = p.fr(1.0) },
};
const grid_2_cols = [_]zafi.GridTemplateComponent{
    .{ .single = p.fr(1.0) },
    .{ .single = p.fr(1.0) },
};
const grid_1_col = [_]zafi.GridTemplateComponent{
    .{ .single = p.fr(1.0) },
};

fn buildUi(
    tree: *zafi.Tree,
    arena: std.mem.Allocator,
    state: *const AppState,
    viewport_w: usize,
    viewport_h: usize,
) !BuiltTree {
    tree.clear();

    // -- Header --------------------------------------------------------------
    const title_badge = try tree.new_leaf_with_context(.{}, try newWidget(arena, .{
        .kind = .badge,
        .text = "zafi TUI",
        .fg = Palette.dark_text,
        .bg = Palette.accent,
        .bold = true,
    }));

    const mode_text = if (state.use_grid) "CSS Grid" else "Flex Wrap";
    const mode_badge = try tree.new_leaf_with_context(.{}, try newWidget(arena, .{
        .kind = .badge,
        .text = mode_text,
        .fg = Palette.dark_text,
        .bg = Palette.mint,
        .bold = true,
    }));

    const stats_str = if (viewport_w >= 72)
        try std.fmt.allocPrint(
            arena,
            "{d}x{d} cells  |  {d} nodes  |  {d} us",
            .{ viewport_w, viewport_h, state.last_node_count, state.last_layout_us },
        )
    else
        try std.fmt.allocPrint(arena, "{d}x{d} | {d}n", .{ viewport_w, viewport_h, state.last_node_count });
    const stats_badge = try tree.new_leaf_with_context(.{}, try newWidget(arena, .{
        .kind = .badge,
        .text = stats_str,
        .fg = Palette.text,
        .bg = Palette.surface_hi,
    }));

    const header_left = try tree.new_with_children(.{
        .display = .flex,
        .flex_direction = .row,
        .gap = .{ .width = zafi.LengthPercentage.length(1), .height = zafi.LengthPercentage.zero() },
        .align_items = .center,
    }, &.{ title_badge, mode_badge });

    const header = try tree.new_with_children(.{
        .display = .flex,
        .flex_direction = .row,
        .justify_content = .space_between,
        .align_items = .center,
        .size = .{ .width = p.percent(1.0), .height = p.length(3) },
        .border = lpRect(1),
        .padding = lpRectXY(1, 0),
        .flex_shrink = 0,
    }, &.{ header_left, stats_badge });
    try tree.set_node_context(header, try newWidget(arena, .{
        .kind = .header,
        .bg = Palette.surface,
        .border_fg = Palette.border_focus,
    }));

    // -- Sidebar -------------------------------------------------------------
    var nav_nodes: [Tab.labels.len]zafi.NodeId = undefined;
    for (Tab.labels, 0..) |label, idx| {
        const selected = idx == state.active_tab;
        nav_nodes[idx] = try tree.new_leaf_with_context(.{
            .size = .{ .width = p.percent(1.0), .height = p.length(1) },
        }, try newWidget(arena, .{
            .kind = .nav_item,
            .text = label,
            .selected = selected,
            .fg = if (selected) Palette.dark_text else Palette.text,
            .bg = if (selected) Palette.accent else Palette.surface,
            .bold = selected,
        }));
    }

    const nav_list = try tree.new_with_children(.{
        .display = .flex,
        .flex_direction = .column,
        .gap = .{ .width = zafi.LengthPercentage.zero(), .height = zafi.LengthPercentage.length(0) },
        .size = .{ .width = p.percent(1.0), .height = p.auto() },
    }, &nav_nodes);

    const inspector_text = try std.fmt.allocPrint(
        arena,
        "Main: {d:.0},{d:.0} {d:.0}x{d:.0}  Log: {d:.0}x{d:.0} scroll={d:.0}/{d:.0}",
        .{
            state.last_main_rect.x,
            state.last_main_rect.y,
            state.last_main_rect.w,
            state.last_main_rect.h,
            state.last_log_rect.w,
            state.last_log_rect.h,
            state.scroll_y,
            state.max_scroll_y,
        },
    );
    const inspector_body = try tree.new_leaf_with_context(.{
        .size = .{ .width = p.percent(1.0), .height = p.auto() },
    }, try newWidget(arena, .{
        .kind = .paragraph,
        .text = inspector_text,
        .fg = Palette.muted,
        .bg = Palette.surface,
    }));

    const inspector_panel = try tree.new_with_children(.{
        .display = .flex,
        .flex_direction = .column,
        .size = .{ .width = p.percent(1.0), .height = p.auto() },
        .border = lpRect(1),
        .padding = lpRectXY(1, 0),
    }, &.{inspector_body});
    try tree.set_node_context(inspector_panel, try newWidget(arena, .{
        .kind = .panel,
        .title = "Box Inspector",
        .title_fg = Palette.amber,
        .bg = Palette.surface,
        .border_fg = Palette.border,
    }));

    const sidebar = try tree.new_with_children(.{
        .display = if (state.show_sidebar and viewport_w >= 54) .flex else .none,
        .flex_direction = .column,
        .justify_content = .space_between,
        .size = .{ .width = p.length(24), .height = p.percent(1.0) },
        .border = lpRect(1),
        .padding = lpRectXY(1, 0),
        .gap = .{ .width = zafi.LengthPercentage.zero(), .height = zafi.LengthPercentage.length(1) },
        .flex_shrink = 0,
    }, &.{ nav_list, inspector_panel });
    try tree.set_node_context(sidebar, try newWidget(arena, .{
        .kind = .panel,
        .title = "Navigation",
        .title_fg = Palette.accent,
        .bg = Palette.surface,
        .border_fg = Palette.border,
    }));

    // -- Metric strip (Responsive CSS Grid OR Flex Wrap) ---------------------
    const card1_val = try std.fmt.allocPrint(arena, "{d} us / {d} nodes", .{ state.last_layout_us, state.last_node_count });
    const card2_val = try std.fmt.allocPrint(arena, "{s}", .{Tab.labels[state.active_tab]});
    const card3_val = try std.fmt.allocPrint(arena, "{d} lines (y={d:.0})", .{ state.logs.items.len, state.scroll_y });

    const card_style: zafi.Style = .{
        .display = .flex,
        .flex_direction = .column,
        .size = .{ .width = if (state.use_grid) p.auto() else p.length(24), .height = p.length(3) },
        .flex_grow = if (state.use_grid) 0.0 else 1.0,
        .border = lpRect(1),
        .padding = lpRectXY(1, 0),
    };

    const card1 = try tree.new_leaf_with_context(card_style, try newWidget(arena, .{
        .kind = .card,
        .title = "Layout Perf",
        .value = card1_val,
        .fg = Palette.mint,
        .title_fg = Palette.mint,
        .bg = Palette.surface,
        .border_fg = Palette.border,
        .bold = true,
    }));
    const card2 = try tree.new_leaf_with_context(card_style, try newWidget(arena, .{
        .kind = .card,
        .title = "Active View",
        .value = card2_val,
        .fg = Palette.accent,
        .title_fg = Palette.accent,
        .bg = Palette.surface,
        .border_fg = Palette.border,
        .bold = true,
    }));
    const card3 = try tree.new_leaf_with_context(card_style, try newWidget(arena, .{
        .kind = .card,
        .title = "Event Log",
        .value = card3_val,
        .fg = Palette.amber,
        .title_fg = Palette.amber,
        .bg = Palette.surface,
        .border_fg = Palette.border,
        .bold = true,
    }));

    const effective_w = if (state.show_sidebar and viewport_w >= 54) viewport_w - 25 else viewport_w;
    const grid_cols: []const zafi.GridTemplateComponent = if (effective_w >= 66)
        &grid_3_cols
    else if (effective_w >= 42)
        &grid_2_cols
    else
        &grid_1_col;

    const metrics_strip = try tree.new_with_children(if (state.use_grid) zafi.Style{
        .display = .grid,
        .grid_template_columns = grid_cols,
        .gap = .{ .width = zafi.LengthPercentage.length(1), .height = zafi.LengthPercentage.length(0) },
        .size = .{ .width = p.percent(1.0), .height = p.auto() },
        .flex_shrink = 0,
    } else zafi.Style{
        .display = .flex,
        .flex_direction = .row,
        .flex_wrap = .wrap,
        .gap = .{ .width = zafi.LengthPercentage.length(1), .height = zafi.LengthPercentage.length(0) },
        .size = .{ .width = p.percent(1.0), .height = p.auto() },
        .flex_shrink = 0,
    }, &.{ card1, card2, card3 });

    // -- Measured text card (demonstrates compute_layout_with_measure) -------
    const desc_leaf = try tree.new_leaf_with_context(.{
        .size = .{ .width = p.percent(1.0), .height = p.auto() },
    }, try newWidget(arena, .{
        .kind = .paragraph,
        .text = Tab.descriptions[state.active_tab],
        .fg = Palette.text,
        .bg = Palette.surface,
    }));

    const desc_panel = try tree.new_with_children(.{
        .display = .flex,
        .flex_direction = .column,
        .size = .{ .width = p.percent(1.0), .height = p.auto() },
        .border = lpRect(1),
        .padding = lpRectXY(1, 0),
        .flex_shrink = 0,
    }, &.{desc_leaf});
    try tree.set_node_context(desc_panel, try newWidget(arena, .{
        .kind = .panel,
        .title = Tab.labels[state.active_tab],
        .title_fg = Palette.border_focus,
        .bg = Palette.surface,
        .border_fg = Palette.border_focus,
    }));

    // -- Scrollable event log (demonstrates overflow.y=.scroll + scrollbar) --
    const log_children = try arena.alloc(zafi.NodeId, state.logs.items.len);
    for (state.logs.items, 0..) |line, idx| {
        const is_latest = idx + 1 == state.logs.items.len;
        log_children[idx] = try tree.new_leaf_with_context(.{
            .size = .{ .width = p.percent(1.0), .height = p.auto() },
            .flex_shrink = 0,
        }, try newWidget(arena, .{
            .kind = .log_line,
            .text = line,
            .fg = if (is_latest) Palette.mint else Palette.text,
            .bg = Palette.surface,
            .bold = is_latest,
        }));
    }

    const log_box = try tree.new_with_children(.{
        .display = .flex,
        .flex_direction = .column,
        .flex_grow = 1.0,
        .flex_shrink = 1.0,
        .min_size = .{ .width = zafi.LengthPercentageAuto.length(0), .height = zafi.LengthPercentageAuto.length(3) },
        .size = .{ .width = p.percent(1.0), .height = p.auto() },
        .border = lpRect(1),
        .padding = lpRectXY(1, 0),
        .overflow = .{ .x = .hidden, .y = .scroll },
        .scrollbar_width = 1.0,
    }, log_children);
    try tree.set_node_context(log_box, try newWidget(arena, .{
        .kind = .scroll_box,
        .title = "Scrollable Event Log (overflow: scroll)",
        .title_fg = Palette.amber,
        .bg = Palette.surface,
        .border_fg = Palette.border,
        .scroll_y = state.scroll_y,
        .is_scroll_log = true,
    }));

    // -- Main column + body --------------------------------------------------
    const main_col = try tree.new_with_children(.{
        .display = .flex,
        .flex_direction = .column,
        .flex_grow = 1.0,
        .min_size = .{ .width = zafi.LengthPercentageAuto.length(0), .height = zafi.LengthPercentageAuto.length(0) },
        .gap = .{ .width = zafi.LengthPercentage.zero(), .height = zafi.LengthPercentage.length(0) },
    }, &.{ metrics_strip, desc_panel, log_box });

    const body = try tree.new_with_children(.{
        .display = .flex,
        .flex_direction = .row,
        .flex_grow = 1.0,
        .min_size = .{ .width = zafi.LengthPercentageAuto.length(0), .height = zafi.LengthPercentageAuto.length(0) },
        .gap = .{ .width = zafi.LengthPercentage.length(1), .height = zafi.LengthPercentage.zero() },
    }, &.{ sidebar, main_col });

    // -- Footer bar ----------------------------------------------------------
    const footer = try tree.new_leaf_with_context(.{
        .size = .{ .width = p.percent(1.0), .height = p.length(1) },
        .flex_shrink = 0,
    }, try newWidget(arena, .{
        .kind = .footer,
        .text = " [j/k] Nav  [s] Sidebar  [g] Grid/Flex  [u/d] Scroll  [Enter] Log  [m] Modal  [q] Quit",
        .fg = Palette.muted,
        .bg = Palette.surface_hi,
    }));

    // -- Optional Out-of-Flow Modal Overlay (position: absolute) -------------
    var root_children_buf: [4]zafi.NodeId = .{ header, body, footer, undefined };
    var root_child_count: usize = 3;

    if (state.show_modal) {
        const modal_text = try tree.new_leaf_with_context(.{
            .size = .{ .width = p.percent(1.0), .height = p.auto() },
        }, try newWidget(arena, .{
            .kind = .paragraph,
            .text = "This dialog uses position: .absolute with inset: 0 and flex centering. Zafi hoists it onto the root containing block, so the renderer paints it in the hoisted_child_count() pass cleanly on top of every panel. Press [m] or [Esc] to close.",
            .fg = Palette.text,
            .bg = Palette.surface_hi,
        }));

        const modal_card = try tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .column,
            .size = .{ .width = p.percent(0.65), .height = p.auto() },
            .max_size = .{ .width = zafi.LengthPercentageAuto.length(62), .height = zafi.LengthPercentageAuto.auto() },
            .min_size = .{ .width = zafi.LengthPercentageAuto.length(30), .height = zafi.LengthPercentageAuto.auto() },
            .border = lpRect(1),
            .padding = lpRectXY(2, 1),
        }, &.{modal_text});
        try tree.set_node_context(modal_card, try newWidget(arena, .{
            .kind = .modal_card,
            .title = "Out-of-Flow Modal (position: absolute)",
            .title_fg = Palette.coral,
            .bg = Palette.surface_hi,
            .border_fg = Palette.coral,
        }));

        const modal_backdrop = try tree.new_with_children(.{
            .display = .flex,
            .position = .absolute,
            .inset = .{
                .left = zafi.LengthPercentageAuto.length(0),
                .right = zafi.LengthPercentageAuto.length(0),
                .top = zafi.LengthPercentageAuto.length(0),
                .bottom = zafi.LengthPercentageAuto.length(0),
            },
            .justify_content = .center,
            .align_items = .center,
        }, &.{modal_card});
        try tree.set_node_context(modal_backdrop, try newWidget(arena, .{
            .kind = .modal_backdrop,
        }));

        root_children_buf[3] = modal_backdrop;
        root_child_count = 4;
    }

    const root = try tree.new_with_children(.{
        .display = .flex,
        .flex_direction = .column,
        .position = .relative,
        .size = .{
            .width = p.length(@floatFromInt(viewport_w)),
            .height = p.length(@floatFromInt(viewport_h)),
        },
    }, root_children_buf[0..root_child_count]);
    try tree.set_node_context(root, try newWidget(arena, .{
        .kind = .root,
        .bg = Palette.bg,
    }));

    return .{
        .root = root,
        .main_col = main_col,
        .log_box = log_box,
    };
}

// ---------------------------------------------------------------------------
// 4. Tree painter: accumulates absolute coordinates, clips scroll containers,
//    and paints hoisted out-of-flow overlays on top.
// ---------------------------------------------------------------------------

fn paintNode(
    canvas: *Canvas,
    tree: *const zafi.Tree,
    id: zafi.NodeId,
    parent_x: f32,
    parent_y: f32,
    clip: ClipRect,
) !void {
    const layout = try tree.layout_of(id);
    if (layout.size.width <= 0 or layout.size.height <= 0) return;

    const abs_x = parent_x + layout.location.x;
    const abs_y = parent_y + layout.location.y;
    const ix: i32 = @intFromFloat(@round(abs_x));
    const iy: i32 = @intFromFloat(@round(abs_y));
    const iw: i32 = @intFromFloat(@round(layout.size.width));
    const ih: i32 = @intFromFloat(@round(layout.size.height));

    const content_x: i32 = ix + @as(i32, @intFromFloat(@round(layout.border.left + layout.padding.left)));
    const content_y: i32 = iy + @as(i32, @intFromFloat(@round(layout.border.top + layout.padding.top)));
    const content_w: i32 = iw - @as(i32, @intFromFloat(@round(
        layout.border.left + layout.border.right + layout.padding.left + layout.padding.right + layout.scrollbar_size.width,
    )));
    const content_h: i32 = ih - @as(i32, @intFromFloat(@round(
        layout.border.top + layout.border.bottom + layout.padding.top + layout.padding.bottom + layout.scrollbar_size.height,
    )));

    var child_clip = clip;
    var scroll_y: f32 = 0.0;
    var widget_bg = Palette.bg;

    if (tree.get_node_context(id)) |raw| {
        const w: *const Widget = @ptrCast(@alignCast(raw));
        widget_bg = w.bg;
        switch (w.kind) {
            .root => canvas.fillRect(clip, ix, iy, iw, ih, w.bg),
            .header, .panel, .modal_card => {
                canvas.fillRect(clip, ix, iy, iw, ih, w.bg);
                canvas.drawBorder(clip, ix, iy, iw, ih, w.border_fg, w.bg, w.title, w.title_fg);
            },
            .card => {
                canvas.fillRect(clip, ix, iy, iw, ih, w.bg);
                canvas.drawBorder(clip, ix, iy, iw, ih, w.border_fg, w.bg, w.title, w.title_fg);
                canvas.drawText(clip, content_x, content_y, content_w, w.value, w.fg, w.bg, w.bold, false);
            },
            .badge => {
                canvas.fillRect(clip, ix, iy, iw, ih, w.bg);
                canvas.drawText(clip, ix + 1, iy, iw - 2, w.text, w.fg, w.bg, w.bold, w.dim);
            },
            .nav_item => {
                canvas.fillRect(clip, ix, iy, iw, ih, w.bg);
                const prefix: []const u8 = if (w.selected) "▸ " else "  ";
                canvas.drawText(clip, ix, iy, 2, prefix, w.fg, w.bg, w.bold, false);
                canvas.drawText(clip, ix + 2, iy, iw - 2, w.text, w.fg, w.bg, w.bold, false);
            },
            .paragraph => {
                canvas.drawWrappedText(clip, content_x, content_y, content_w, content_h, w.text, w.fg, w.bg, w.bold, w.dim);
            },
            .log_line => {
                canvas.drawText(clip, content_x, content_y, content_w, w.text, w.fg, w.bg, w.bold, w.dim);
            },
            .footer => {
                canvas.fillRect(clip, ix, iy, iw, ih, w.bg);
                canvas.drawText(clip, ix, iy, iw, w.text, w.fg, w.bg, false, false);
            },
            .scroll_box => {
                canvas.fillRect(clip, ix, iy, iw, ih, w.bg);
                canvas.drawBorder(clip, ix, iy, iw, ih, w.border_fg, w.bg, w.title, w.title_fg);
                scroll_y = w.scroll_y;
                child_clip = clip.intersect(.{
                    .x0 = content_x,
                    .y0 = content_y,
                    .x1 = content_x + @max(0, content_w),
                    .y1 = content_y + @max(0, content_h),
                });
            },
            .modal_backdrop => {
                // Dim the entire underlying canvas before painting the modal card.
                canvas.dimAll();
            },
        }
    }

    // 1. Paint in-flow children (offset by scroll_y for scroll containers)
    for (try tree.children(id)) |child| {
        if (tree.is_out_of_flow(child)) continue;
        try paintNode(canvas, tree, child, abs_x, abs_y - scroll_y, child_clip);
    }

    // 2. If this box reserved a vertical scrollbar gutter, paint its thumb
    if (layout.scrollbar_size.width > 0 and content_h > 0) {
        const overflow = layout.scrollable_overflow_rect.rect();
        const bar_x = ix + iw - @as(i32, @intFromFloat(@round(layout.border.right))) - 1;
        canvas.drawScrollbar(clip, bar_x, content_y, content_h, overflow.bottom, scroll_y, widget_bg);
    }

    // 3. Paint out-of-flow (position: absolute/fixed) children hoisted to this containing block
    const hoisted_count = try tree.hoisted_child_count(id);
    for (0..hoisted_count) |i| {
        const oof_id = try tree.get_hoisted_child_id(id, i);
        try paintNode(canvas, tree, oof_id, abs_x, abs_y, clip);
    }
}

// ---------------------------------------------------------------------------
// 5. Terminal raw mode, viewport size detection, and input decoding
// ---------------------------------------------------------------------------

const TermSize = struct { width: usize, height: usize };

fn queryTerminalSize(fd: std.posix.fd_t) TermSize {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
        const rc = std.posix.system.ioctl(fd, std.posix.T.IOCGWINSZ, @intFromPtr(&ws));
        if (rc == 0 and ws.col >= 20 and ws.row >= 10) {
            return .{ .width = ws.col, .height = ws.row };
        }
    }
    return .{ .width = 80, .height = 24 };
}

const RawTerminal = struct {
    fd: std.posix.fd_t,
    original: std.posix.termios,
    out_file: std.Io.File,
    io: std.Io,

    fn enter(io: std.Io, in_fd: std.posix.fd_t, out_file: std.Io.File) !RawTerminal {
        const original = try std.posix.tcgetattr(in_fd);
        var raw = original;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.iflag.IXON = false;
        raw.iflag.ICRNL = false;
        raw.cc[@intFromEnum(std.posix.V.MIN)] = 0;
        raw.cc[@intFromEnum(std.posix.V.TIME)] = 0;
        try std.posix.tcsetattr(in_fd, .FLUSH, raw);
        // Switch to alternate screen buffer and hide cursor.
        try out_file.writeStreamingAll(io, "\x1b[?1049h\x1b[?25l\x1b[2J");
        return .{ .fd = in_fd, .original = original, .out_file = out_file, .io = io };
    }

    fn exit(self: *RawTerminal) void {
        self.out_file.writeStreamingAll(self.io, "\x1b[0m\x1b[?25h\x1b[?1049l") catch {};
        std.posix.tcsetattr(self.fd, .FLUSH, self.original) catch {};
    }
};

const Key = enum { none, quit, up, down, page_up, page_down, toggle_sidebar, toggle_grid, toggle_modal, enter, esc };

fn pollKey(fd: std.posix.fd_t, timeout_ms: i32) !Key {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = try std.posix.poll(&fds, timeout_ms);
    if (ready == 0) return .none;

    var buf: [16]u8 = undefined;
    const n = std.posix.read(fd, &buf) catch return .none;
    if (n == 0) return .none;

    if (buf[0] == 3 or buf[0] == 'q' or buf[0] == 'Q') return .quit;
    if (buf[0] == 'j' or buf[0] == 'J') return .down;
    if (buf[0] == 'k' or buf[0] == 'K') return .up;
    if (buf[0] == 's' or buf[0] == 'S') return .toggle_sidebar;
    if (buf[0] == 'g' or buf[0] == 'G') return .toggle_grid;
    if (buf[0] == 'm' or buf[0] == 'M') return .toggle_modal;
    if (buf[0] == 'u' or buf[0] == 'U' or buf[0] == '[') return .page_up;
    if (buf[0] == 'd' or buf[0] == 'D' or buf[0] == ']') return .page_down;
    if (buf[0] == '\r' or buf[0] == '\n' or buf[0] == ' ') return .enter;

    if (buf[0] == 0x1b) {
        if (n == 1) return .esc;
        if (n >= 3 and buf[1] == '[') {
            return switch (buf[2]) {
                'A' => .up,
                'B' => .down,
                '5' => .page_up,
                '6' => .page_down,
                else => .none,
            };
        }
    }
    return .none;
}

fn parseSizeArg(arg: []const u8) ?TermSize {
    const x_idx = std.mem.indexOfScalar(u8, arg, 'x') orelse return null;
    const w = std.fmt.parseInt(usize, arg[0..x_idx], 10) catch return null;
    const h = std.fmt.parseInt(usize, arg[x_idx + 1 ..], 10) catch return null;
    if (w < 20 or h < 10) return null;
    return .{ .width = w, .height = h };
}

fn renderFrame(
    io: std.Io,
    tree: *zafi.Tree,
    frame_arena: *std.heap.ArenaAllocator,
    canvas: *Canvas,
    state: *AppState,
    size: TermSize,
    out_file: std.Io.File,
    interactive: bool,
) !void {
    _ = frame_arena.reset(.retain_capacity);

    const built = try buildUi(tree, frame_arena.allocator(), state, size.width, size.height);
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    try tree.compute_layout_with_measure(built.root, .{
        .width = .{ .definite = @floatFromInt(size.width) },
        .height = .{ .definite = @floatFromInt(size.height) },
    }, measureCallback);
    const elapsed_ns: u64 = @intCast(@max(0, start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds));

    state.last_layout_us = elapsed_ns / 1000;
    state.last_node_count = tree.total_node_count();

    const main_layout = try tree.layout_of(built.main_col);
    state.last_main_rect = .{
        .x = main_layout.location.x,
        .y = main_layout.location.y,
        .w = main_layout.size.width,
        .h = main_layout.size.height,
    };

    const log_layout = try tree.layout_of(built.log_box);
    state.last_log_rect = .{
        .x = log_layout.location.x,
        .y = log_layout.location.y,
        .w = log_layout.size.width,
        .h = log_layout.size.height,
    };
    const log_client_h = @max(
        0.0,
        log_layout.size.height - log_layout.border.top - log_layout.border.bottom - log_layout.padding.top - log_layout.padding.bottom,
    );
    const overflow = log_layout.scrollable_overflow_rect.rect();
    state.max_scroll_y = @max(0.0, overflow.bottom - log_client_h);
    state.scroll_y = std.math.clamp(state.scroll_y, 0.0, state.max_scroll_y);

    // Keep the scroll widget synced with the freshly clamped scroll_y before painting.
    if (tree.get_node_context(built.log_box)) |raw| {
        const w: *Widget = @ptrCast(@alignCast(raw));
        w.scroll_y = state.scroll_y;
    }

    try canvas.resize(size.width, size.height);
    try paintNode(canvas, tree, built.root, 0, 0, canvas.fullClip());
    try canvas.present(io, out_file, interactive);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa.deinit() == .ok);
    const allocator = gpa.allocator();

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var snapshot = false;
    var start_modal = false;
    var forced_size: ?TermSize = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--snapshot")) {
            snapshot = true;
        } else if (std.mem.eql(u8, args[i], "--modal")) {
            start_modal = true;
        } else if (std.mem.eql(u8, args[i], "--size") and i + 1 < args.len) {
            i += 1;
            forced_size = parseSizeArg(args[i]);
        }
    }

    const out_file = std.Io.File.stdout();
    const in_file = std.Io.File.stdin();
    const interactive = !snapshot and
        (out_file.isTty(io) catch false) and
        (in_file.isTty(io) catch false);

    var state = try AppState.init(allocator);
    defer state.deinit();
    state.show_modal = start_modal;

    var tree = zafi.Tree.init(allocator);
    defer tree.deinit();

    var frame_arena = std.heap.ArenaAllocator.init(allocator);
    defer frame_arena.deinit();

    var canvas = Canvas.init(allocator);
    defer canvas.deinit();

    if (!interactive) {
        const size = forced_size orelse TermSize{ .width = 92, .height = 26 };
        // Warm up once so inspector metrics, timing, and scroll bounds populate for the snapshot.
        _ = frame_arena.reset(.retain_capacity);
        const warm_start = std.Io.Clock.Timestamp.now(io, .awake);
        const warm = try buildUi(&tree, frame_arena.allocator(), &state, size.width, size.height);
        try tree.compute_layout_with_measure(warm.root, .{
            .width = .{ .definite = @floatFromInt(size.width) },
            .height = .{ .definite = @floatFromInt(size.height) },
        }, measureCallback);
        const warm_ns: u64 = @intCast(@max(0, warm_start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds));
        state.last_layout_us = warm_ns / 1000;
        state.last_node_count = tree.total_node_count();
        const ml = try tree.layout_of(warm.main_col);
        state.last_main_rect = .{ .x = ml.location.x, .y = ml.location.y, .w = ml.size.width, .h = ml.size.height };
        const ll = try tree.layout_of(warm.log_box);
        state.last_log_rect = .{ .x = ll.location.x, .y = ll.location.y, .w = ll.size.width, .h = ll.size.height };
        const log_client_h = @max(
            0.0,
            ll.size.height - ll.border.top - ll.border.bottom - ll.padding.top - ll.padding.bottom,
        );
        state.max_scroll_y = @max(0.0, ll.scrollable_overflow_rect.rect().bottom - log_client_h);

        try renderFrame(io, &tree, &frame_arena, &canvas, &state, size, out_file, false);
        return;
    }

    var raw_term = try RawTerminal.enter(io, std.posix.STDIN_FILENO, out_file);
    defer raw_term.exit();

    var last_size = TermSize{ .width = 0, .height = 0 };
    var dirty = true;

    while (true) {
        const current_size = forced_size orelse queryTerminalSize(std.posix.STDOUT_FILENO);
        if (current_size.width != last_size.width or current_size.height != last_size.height) {
            if (last_size.width != 0) {
                try state.pushLog("resize    viewport -> {d}x{d}", .{ current_size.width, current_size.height });
            }
            last_size = current_size;
            dirty = true;
        }

        if (dirty) {
            try renderFrame(io, &tree, &frame_arena, &canvas, &state, current_size, out_file, true);
            dirty = false;
        }

        const key = try pollKey(std.posix.STDIN_FILENO, 50);
        switch (key) {
            .none => {},
            .quit => break,
            .esc => {
                if (state.show_modal) {
                    state.show_modal = false;
                    try state.pushLog("modal     closed out-of-flow dialog", .{});
                    dirty = true;
                } else {
                    break;
                }
            },
            .up => {
                state.active_tab = (state.active_tab + Tab.labels.len - 1) % Tab.labels.len;
                try state.pushLog("nav       switched tab -> {s}", .{Tab.labels[state.active_tab]});
                dirty = true;
            },
            .down => {
                state.active_tab = (state.active_tab + 1) % Tab.labels.len;
                try state.pushLog("nav       switched tab -> {s}", .{Tab.labels[state.active_tab]});
                dirty = true;
            },
            .toggle_sidebar => {
                state.show_sidebar = !state.show_sidebar;
                try state.pushLog("sidebar   display -> {s}", .{if (state.show_sidebar) ".flex" else ".none"});
                dirty = true;
            },
            .toggle_grid => {
                state.use_grid = !state.use_grid;
                try state.pushLog("layout    metrics strip -> {s}", .{if (state.use_grid) "CSS Grid" else "Flex Wrap"});
                dirty = true;
            },
            .toggle_modal => {
                state.show_modal = !state.show_modal;
                try state.pushLog("modal     position: .absolute -> {s}", .{if (state.show_modal) "open" else "closed"});
                dirty = true;
            },
            .page_up => {
                state.scroll_y = @max(0.0, state.scroll_y - 3.0);
                dirty = true;
            },
            .page_down => {
                state.scroll_y = @min(state.max_scroll_y, state.scroll_y + 3.0);
                dirty = true;
            },
            .enter => {
                try state.pushLog("action    triggered on {s} ({d} nodes)", .{ Tab.labels[state.active_tab], state.last_node_count });
                state.scroll_y = state.max_scroll_y + 10.0; // auto-follow bottom
                dirty = true;
            },
        }
    }
}
