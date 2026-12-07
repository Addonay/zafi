//! Multiplex Analytics Dashboard — built with zafi + raylib-zig.
//!
//! Full-fidelity modern SaaS dashboard layout driven completely by `zafi.Tree`
//! (flexbox + CSS Grid + scroll overflow + out-of-flow modal overlay +
//! `compute_layout_with_measure`) rendered with anti-aliased TrueType fonts,
//! custom vector icons, sparklines, and an interactive 30-day bar chart.
//!
//! Build & run from the repository root (raylib_zig is a lazy dependency):
//!   zig build example-gui -Dgui=true
//!   zig build example-gui -Dgui=true -Doptimize=ReleaseFast

const std = @import("std");
const zafi = @import("zafi");
const rl = @import("raylib");
const p = zafi.prelude;

const NodeId = zafi.NodeId;

// ---------------------------------------------------------------------------
// 1. Color Palette (matched to Multiplex light editorial UI)
// ---------------------------------------------------------------------------

const C = struct {
    const canvas: rl.Color = .{ .r = 242, .g = 242, .b = 240, .a = 255 }; // #F2F2F0
    const white: rl.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 }; // #FFFFFF
    const soft_strip: rl.Color = .{ .r = 244, .g = 244, .b = 242, .a = 255 }; // #F4F4F2
    const hover_bg: rl.Color = .{ .r = 234, .g = 234, .b = 230, .a = 255 };
    const border: rl.Color = .{ .r = 232, .g = 232, .b = 228, .a = 255 };
    const grid_line: rl.Color = .{ .r = 236, .g = 236, .b = 233, .a = 255 };
    const shadow: rl.Color = .{ .r = 20, .g = 22, .b = 26, .a = 10 };

    const lime: rl.Color = .{ .r = 232, .g = 245, .b = 60, .a = 255 }; // #E8F53C
    const lime_soft: rl.Color = .{ .r = 242, .g = 250, .b = 118, .a = 255 }; // notice pill
    const lime_tick_muted: rl.Color = .{ .r = 207, .g = 219, .b = 54, .a = 255 };
    const lime_track: rl.Color = .{ .r = 205, .g = 218, .b = 50, .a = 255 };

    const ink: rl.Color = .{ .r = 16, .g = 17, .b = 20, .a = 255 }; // #101114
    const ink_soft: rl.Color = .{ .r = 44, .g = 46, .b = 52, .a = 255 };
    const muted: rl.Color = .{ .r = 108, .g = 112, .b = 120, .a = 255 };
    const faint: rl.Color = .{ .r = 152, .g = 156, .b = 164, .a = 255 };

    const bar_fill: rl.Color = .{ .r = 214, .g = 216, .b = 220, .a = 255 };
    const bar_stripe: rl.Color = .{ .r = 148, .g = 151, .b = 158, .a = 255 };
    const bar_stroke: rl.Color = .{ .r = 68, .g = 71, .b = 78, .a = 255 };
    const overlay_dim: rl.Color = .{ .r = 14, .g = 15, .b = 18, .a = 115 };
};

// ---------------------------------------------------------------------------
// 2. Anti-aliased TrueType Font System (zero bitmap font!)
// ---------------------------------------------------------------------------

const FontWeight = enum { light, regular, medium, semibold };

const Fonts = struct {
    // 1:1 pixel-exact atlases per (weight, size tier) — avoids OpenGL mipmap
    // blur that happens when downscaling a single large atlas to 12-14px text.
    reg_12: rl.Font,
    reg_14: rl.Font,
    reg_18: rl.Font,
    med_12: rl.Font,
    med_14: rl.Font,
    semi_12: rl.Font,
    semi_14: rl.Font,
    semi_17: rl.Font,
    display_34: rl.Font,
    display_44: rl.Font,
    loaded_custom: bool = false,

    const codepoints = blk: {
        var list: [99]i32 = undefined;
        var idx: usize = 0;
        var cp: i32 = 32;
        while (cp <= 126) : (cp += 1) {
            list[idx] = cp;
            idx += 1;
        }
        const extras = [_]i32{
            0x00B7, // · middle dot
            0x2022, // • bullet
            0x2014, // — em dash
            0x2026, // … ellipsis
        };
        for (extras) |e| {
            list[idx] = e;
            idx += 1;
        }
        break :blk list;
    };

    fn loadExact(paths: []const [:0]const u8, logical_px: f32, dpi: f32) ?rl.Font {
        const px: i32 = @max(8, @as(i32, @intFromFloat(@round(logical_px * dpi))));
        for (paths) |path| {
            if (rl.loadFontEx(path, px, &codepoints)) |font| {
                // No mipmaps! At 1:1 texel-to-pixel scale, point filtering on 1x
                // displays and bilinear on HiDPI keeps 1px stems razor-sharp.
                rl.setTextureFilter(font.texture, if (dpi > 1.01) .bilinear else .point);
                return font;
            } else |_| {}
        }
        return null;
    }

    fn init() Fonts {
        const dpi = @max(1.0, rl.getWindowScaleDPI().x);
        const light_paths = [_][:0]const u8{
            "/usr/share/fonts/google-noto/NotoSans-Regular.ttf",
            "/usr/share/fonts/google-noto/NotoSans-Light.ttf",
            "/usr/share/fonts/open-sans/OpenSans-Regular.ttf",
            "/usr/share/fonts/adwaita-sans-fonts/AdwaitaSans-Regular.ttf",
            "/System/Library/Fonts/Supplemental/Arial.ttf",
            "C:/Windows/Fonts/segoeui.ttf",
        };
        const regular_paths = [_][:0]const u8{
            "/usr/share/fonts/google-noto/NotoSans-Regular.ttf",
            "/usr/share/fonts/open-sans/OpenSans-Regular.ttf",
            "/usr/share/fonts/adwaita-sans-fonts/AdwaitaSans-Regular.ttf",
            "/usr/share/fonts/liberation-sans-fonts/LiberationSans-Regular.ttf",
            "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
            "/System/Library/Fonts/Supplemental/Arial.ttf",
            "C:/Windows/Fonts/segoeui.ttf",
        };
        const medium_paths = [_][:0]const u8{
            "/usr/share/fonts/google-noto/NotoSans-Medium.ttf",
            "/usr/share/fonts/open-sans/OpenSans-Semibold.ttf",
            "/usr/share/fonts/google-noto/NotoSans-Regular.ttf",
            "/usr/share/fonts/liberation-sans-fonts/LiberationSans-Bold.ttf",
            "/System/Library/Fonts/Supplemental/Arial.ttf",
            "C:/Windows/Fonts/segoeui.ttf",
        };
        const semibold_paths = [_][:0]const u8{
            "/usr/share/fonts/google-noto/NotoSans-SemiBold.ttf",
            "/usr/share/fonts/open-sans/OpenSans-Semibold.ttf",
            "/usr/share/fonts/google-noto/NotoSans-Bold.ttf",
            "/usr/share/fonts/liberation-sans-fonts/LiberationSans-Bold.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
            "/System/Library/Fonts/Supplemental/Arial Bold.ttf",
            "C:/Windows/Fonts/segoeuib.ttf",
        };

        if (loadExact(&regular_paths, 14, dpi)) |r14| {
            return .{
                .reg_12 = loadExact(&regular_paths, 12, dpi) orelse r14,
                .reg_14 = r14,
                .reg_18 = loadExact(&regular_paths, 18, dpi) orelse r14,
                .med_12 = loadExact(&medium_paths, 12, dpi) orelse r14,
                .med_14 = loadExact(&medium_paths, 14, dpi) orelse r14,
                .semi_12 = loadExact(&semibold_paths, 12, dpi) orelse r14,
                .semi_14 = loadExact(&semibold_paths, 14, dpi) orelse r14,
                .semi_17 = loadExact(&semibold_paths, 17, dpi) orelse r14,
                .display_34 = loadExact(&light_paths, 34, dpi) orelse r14,
                .display_44 = loadExact(&light_paths, 44, dpi) orelse r14,
                .loaded_custom = true,
            };
        }
        const def = rl.getFontDefault() catch unreachable;
        return .{
            .reg_12 = def,
            .reg_14 = def,
            .reg_18 = def,
            .med_12 = def,
            .med_14 = def,
            .semi_12 = def,
            .semi_14 = def,
            .semi_17 = def,
            .display_34 = def,
            .display_44 = def,
            .loaded_custom = false,
        };
    }

    fn deinit(self: *Fonts) void {
        if (!self.loaded_custom) return;
        const all = [_]rl.Font{
            self.reg_12,   self.reg_14,     self.reg_18,
            self.med_12,   self.med_14,     self.semi_12,
            self.semi_14,  self.semi_17,    self.display_34,
            self.display_44,
        };
        for (all, 0..) |f, i| {
            var dup = false;
            for (all[0..i]) |prev| {
                if (prev.texture.id == f.texture.id) {
                    dup = true;
                    break;
                }
            }
            if (!dup) rl.unloadFont(f);
        }
    }

    fn pick(self: *const Fonts, weight: FontWeight, size: f32) struct { font: rl.Font, px: f32 } {
        if (size >= 39.0) return .{ .font = self.display_44, .px = 44.0 };
        if (size >= 26.0) return .{ .font = self.display_34, .px = 34.0 };
        return switch (weight) {
            .light, .regular => if (size <= 12.6)
                .{ .font = self.reg_12, .px = 12.0 }
            else if (size <= 15.5)
                .{ .font = self.reg_14, .px = 14.0 }
            else
                .{ .font = self.reg_18, .px = 18.0 },
            .medium => if (size <= 12.6)
                .{ .font = self.med_12, .px = 12.0 }
            else
                .{ .font = self.med_14, .px = 14.0 },
            .semibold => if (size <= 12.6)
                .{ .font = self.semi_12, .px = 12.0 }
            else if (size <= 14.5)
                .{ .font = self.semi_14, .px = 14.0 }
            else
                .{ .font = self.semi_17, .px = 17.0 },
        };
    }

    fn measure(self: *const Fonts, weight: FontWeight, text: []const u8, size: f32) rl.Vector2 {
        var buf: [256:0]u8 = undefined;
        const len = @min(text.len, buf.len - 1);
        @memcpy(buf[0..len], text[0..len]);
        buf[len] = 0;
        const picked = self.pick(weight, size);
        return rl.measureTextEx(picked.font, buf[0..len :0], picked.px, 0.0);
    }

    fn draw(self: *const Fonts, weight: FontWeight, text: []const u8, x: f32, y: f32, size: f32, color: rl.Color) void {
        var buf: [256:0]u8 = undefined;
        const len = @min(text.len, buf.len - 1);
        @memcpy(buf[0..len], text[0..len]);
        buf[len] = 0;
        const picked = self.pick(weight, size);
        rl.drawTextEx(picked.font, buf[0..len :0], .{ .x = @floor(x), .y = @floor(y) }, picked.px, 0.0, color);
    }
};

// Global pointer for zafi's C-style measure callback.
var g_fonts: *const Fonts = undefined;

// ---------------------------------------------------------------------------
// 3. Crisp Vector Icons (drawn cleanly with MSAA 4x)
// ---------------------------------------------------------------------------

const IconKind = enum {
    none,
    brand_pulse,
    home,
    broadcast,
    channels,
    analyze,
    inbox,
    journeys,
    ai_agents,
    profiles,
    dev_tools,
    billing,
    settings,
    help,
    search,
    bell,
    wallet,
    refresh,
    info,
    plus,
    dots,
    arrow_ne,
};

fn drawIcon(kind: IconKind, cx: f32, cy: f32, col: rl.Color) void {
    switch (kind) {
        .none => {},
        .brand_pulse => {
            // Sharp Multiplex pulse wave inside yellow badge
            rl.drawLineEx(.{ .x = cx - 8, .y = cy }, .{ .x = cx - 4, .y = cy }, 2.2, col);
            rl.drawLineEx(.{ .x = cx - 4, .y = cy }, .{ .x = cx - 4, .y = cy - 5 }, 2.2, col);
            rl.drawLineEx(.{ .x = cx - 4, .y = cy - 5 }, .{ .x = cx, .y = cy - 5 }, 2.2, col);
            rl.drawLineEx(.{ .x = cx, .y = cy - 5 }, .{ .x = cx, .y = cy + 5 }, 2.2, col);
            rl.drawLineEx(.{ .x = cx, .y = cy + 5 }, .{ .x = cx + 4, .y = cy + 5 }, 2.2, col);
            rl.drawLineEx(.{ .x = cx + 4, .y = cy + 5 }, .{ .x = cx + 4, .y = cy }, 2.2, col);
            rl.drawLineEx(.{ .x = cx + 4, .y = cy }, .{ .x = cx + 8, .y = cy }, 2.2, col);
        },
        .home => {
            rl.drawLineEx(.{ .x = cx - 6, .y = cy - 1 }, .{ .x = cx, .y = cy - 6 }, 1.5, col);
            rl.drawLineEx(.{ .x = cx, .y = cy - 6 }, .{ .x = cx + 6, .y = cy - 1 }, 1.5, col);
            rl.drawLineEx(.{ .x = cx - 4.5, .y = cy - 2 }, .{ .x = cx - 4.5, .y = cy + 5.5 }, 1.5, col);
            rl.drawLineEx(.{ .x = cx + 4.5, .y = cy - 2 }, .{ .x = cx + 4.5, .y = cy + 5.5 }, 1.5, col);
            rl.drawLineEx(.{ .x = cx - 4.5, .y = cy + 5.5 }, .{ .x = cx + 4.5, .y = cy + 5.5 }, 1.5, col);
        },
        .broadcast => {
            // Megaphone
            rl.drawLineEx(.{ .x = cx - 6, .y = cy - 1 }, .{ .x = cx + 4, .y = cy - 5 }, 1.4, col);
            rl.drawLineEx(.{ .x = cx - 6, .y = cy + 2 }, .{ .x = cx + 4, .y = cy + 5 }, 1.4, col);
            rl.drawLineEx(.{ .x = cx - 6, .y = cy - 1 }, .{ .x = cx - 6, .y = cy + 2 }, 1.4, col);
            rl.drawLineEx(.{ .x = cx + 4, .y = cy - 5 }, .{ .x = cx + 4, .y = cy + 5 }, 1.4, col);
            rl.drawLineEx(.{ .x = cx - 3, .y = cy + 2 }, .{ .x = cx - 2, .y = cy + 6 }, 1.4, col);
            rl.drawLineEx(.{ .x = cx + 6.5, .y = cy - 2 }, .{ .x = cx + 8, .y = cy - 3 }, 1.3, col);
            rl.drawLineEx(.{ .x = cx + 6.5, .y = cy + 2 }, .{ .x = cx + 8, .y = cy + 3 }, 1.3, col);
        },
        .channels => {
            rl.drawCircleLines(@intFromFloat(cx - 4), @intFromFloat(cy + 3), 2.3, col);
            rl.drawCircleLines(@intFromFloat(cx + 3), @intFromFloat(cy - 3), 2.3, col);
            rl.drawLineEx(.{ .x = cx - 2, .y = cy + 1.5 }, .{ .x = cx + 1.5, .y = cy - 1.5 }, 1.3, col);
        },
        .analyze => {
            rl.drawRectangleLinesEx(.{ .x = cx - 6, .y = cy - 5, .width = 12, .height = 11 }, 1.3, col);
            rl.drawLineEx(.{ .x = cx - 3, .y = cy + 3 }, .{ .x = cx - 3, .y = cy }, 1.5, col);
            rl.drawLineEx(.{ .x = cx, .y = cy + 3 }, .{ .x = cx, .y = cy - 2.5 }, 1.5, col);
            rl.drawLineEx(.{ .x = cx + 3, .y = cy + 3 }, .{ .x = cx + 3, .y = cy - 1 }, 1.5, col);
        },
        .inbox => {
            rl.drawRectangleRoundedLinesEx(.{ .x = cx - 6, .y = cy - 5, .width = 12, .height = 10 }, 0.25, 4, 1.3, col);
            rl.drawLineEx(.{ .x = cx - 6, .y = cy + 1 }, .{ .x = cx - 2, .y = cy + 1 }, 1.3, col);
            rl.drawLineEx(.{ .x = cx + 2, .y = cy + 1 }, .{ .x = cx + 6, .y = cy + 1 }, 1.3, col);
            rl.drawLineEx(.{ .x = cx - 2, .y = cy + 1 }, .{ .x = cx, .y = cy + 3 }, 1.3, col);
            rl.drawLineEx(.{ .x = cx + 2, .y = cy + 1 }, .{ .x = cx, .y = cy + 3 }, 1.3, col);
        },
        .journeys => {
            rl.drawCircleLines(@intFromFloat(cx - 4), @intFromFloat(cy - 3.5), 2.0, col);
            rl.drawCircleLines(@intFromFloat(cx + 4), @intFromFloat(cy + 3.5), 2.0, col);
            rl.drawLineEx(.{ .x = cx - 2, .y = cy - 3.5 }, .{ .x = cx + 2, .y = cy - 3.5 }, 1.3, col);
            rl.drawLineEx(.{ .x = cx + 2, .y = cy - 3.5 }, .{ .x = cx - 2, .y = cy + 3.5 }, 1.3, col);
            rl.drawLineEx(.{ .x = cx - 2, .y = cy + 3.5 }, .{ .x = cx + 2, .y = cy + 3.5 }, 1.3, col);
        },
        .ai_agents => {
            rl.drawCircleLines(@intFromFloat(cx), @intFromFloat(cy), 5.5, col);
            rl.drawCircle(@intFromFloat(cx - 2), @intFromFloat(cy - 1), 1.1, col);
            rl.drawCircle(@intFromFloat(cx + 2), @intFromFloat(cy - 1), 1.1, col);
            rl.drawLineEx(.{ .x = cx - 2, .y = cy + 2.5 }, .{ .x = cx + 2, .y = cy + 2.5 }, 1.2, col);
        },
        .profiles => {
            rl.drawRectangleRoundedLinesEx(.{ .x = cx - 6.5, .y = cy - 5, .width = 13, .height = 10 }, 0.25, 4, 1.3, col);
            rl.drawCircleLines(@intFromFloat(cx - 2.5), @intFromFloat(cy - 1), 1.8, col);
            rl.drawLineEx(.{ .x = cx + 1, .y = cy - 1.5 }, .{ .x = cx + 4.5, .y = cy - 1.5 }, 1.2, col);
            rl.drawLineEx(.{ .x = cx + 1, .y = cy + 1.5 }, .{ .x = cx + 4.5, .y = cy + 1.5 }, 1.2, col);
        },
        .dev_tools => {
            rl.drawLineEx(.{ .x = cx - 4, .y = cy - 3 }, .{ .x = cx - 7, .y = cy }, 1.4, col);
            rl.drawLineEx(.{ .x = cx - 7, .y = cy }, .{ .x = cx - 4, .y = cy + 3 }, 1.4, col);
            rl.drawLineEx(.{ .x = cx + 4, .y = cy - 3 }, .{ .x = cx + 7, .y = cy }, 1.4, col);
            rl.drawLineEx(.{ .x = cx + 7, .y = cy }, .{ .x = cx + 4, .y = cy + 3 }, 1.4, col);
            rl.drawLineEx(.{ .x = cx + 1.5, .y = cy - 4 }, .{ .x = cx - 1.5, .y = cy + 4 }, 1.3, col);
        },
        .billing => {
            rl.drawRectangleRoundedLinesEx(.{ .x = cx - 5, .y = cy - 6, .width = 10, .height = 12 }, 0.2, 4, 1.3, col);
            rl.drawLineEx(.{ .x = cx - 2.5, .y = cy - 2 }, .{ .x = cx + 2.5, .y = cy - 2 }, 1.2, col);
            rl.drawLineEx(.{ .x = cx - 2.5, .y = cy + 1 }, .{ .x = cx + 2.5, .y = cy + 1 }, 1.2, col);
        },
        .settings => {
            rl.drawCircleLines(@intFromFloat(cx), @intFromFloat(cy), 5.2, col);
            rl.drawCircleLines(@intFromFloat(cx), @intFromFloat(cy), 2.1, col);
        },
        .help => {
            rl.drawCircleLines(@intFromFloat(cx), @intFromFloat(cy), 5.8, col);
            g_fonts.draw(.semibold, "?", cx - 2.5, cy - 6, 11, col);
        },
        .search => {
            rl.drawCircleLines(@intFromFloat(cx - 1.5), @intFromFloat(cy - 1.5), 4.8, col);
            rl.drawLineEx(.{ .x = cx + 2.2, .y = cy + 2.2 }, .{ .x = cx + 6, .y = cy + 6 }, 1.6, col);
        },
        .bell => {
            rl.drawCircleLines(@intFromFloat(cx), @intFromFloat(cy - 1), 4.5, col);
            rl.drawLineEx(.{ .x = cx - 5.5, .y = cy + 3.5 }, .{ .x = cx + 5.5, .y = cy + 3.5 }, 1.4, col);
            rl.drawCircle(@intFromFloat(cx), @intFromFloat(cy + 5.5), 1.3, col);
        },
        .wallet => {
            rl.drawRectangleRoundedLinesEx(.{ .x = cx - 5, .y = cy - 4, .width = 10, .height = 8 }, 0.3, 4, 1.4, col);
            rl.drawCircle(@intFromFloat(cx + 2), @intFromFloat(cy), 1.2, col);
        },
        .refresh => {
            rl.drawCircleLines(@intFromFloat(cx), @intFromFloat(cy), 5.0, col);
            rl.drawLineEx(.{ .x = cx + 2.5, .y = cy - 5.5 }, .{ .x = cx + 5.5, .y = cy - 2.5 }, 1.4, col);
        },
        .info => {
            rl.drawCircleLines(@intFromFloat(cx), @intFromFloat(cy), 5.5, col);
            rl.drawCircle(@intFromFloat(cx), @intFromFloat(cy - 2.2), 1.0, col);
            rl.drawLineEx(.{ .x = cx, .y = cy - 0.3 }, .{ .x = cx, .y = cy + 3.0 }, 1.3, col);
        },
        .plus => {
            rl.drawLineEx(.{ .x = cx - 4.5, .y = cy }, .{ .x = cx + 4.5, .y = cy }, 1.6, col);
            rl.drawLineEx(.{ .x = cx, .y = cy - 4.5 }, .{ .x = cx, .y = cy + 4.5 }, 1.6, col);
        },
        .dots => {
            rl.drawCircle(@intFromFloat(cx - 4), @intFromFloat(cy), 1.3, col);
            rl.drawCircle(@intFromFloat(cx), @intFromFloat(cy), 1.3, col);
            rl.drawCircle(@intFromFloat(cx + 4), @intFromFloat(cy), 1.3, col);
        },
        .arrow_ne => {
            rl.drawLineEx(.{ .x = cx - 3.5, .y = cy + 3.5 }, .{ .x = cx + 3.5, .y = cy - 3.5 }, 1.4, col);
            rl.drawLineEx(.{ .x = cx - 1, .y = cy - 3.5 }, .{ .x = cx + 3.5, .y = cy - 3.5 }, 1.4, col);
            rl.drawLineEx(.{ .x = cx + 3.5, .y = cy - 3.5 }, .{ .x = cx + 3.5, .y = cy + 1 }, 1.4, col);
        },
    }
}

fn drawSparkline(x: f32, y: f32, w: f32, h: f32, samples: []const f32) void {
    if (samples.len < 2) return;
    const step = w / @as(f32, @floatFromInt(samples.len - 1));
    var i: usize = 0;
    while (i + 1 < samples.len) : (i += 1) {
        const x0 = x + @as(f32, @floatFromInt(i)) * step;
        const y0 = y + (1.0 - samples[i]) * h;
        const x1 = x + @as(f32, @floatFromInt(i + 1)) * step;
        const y1 = y + (1.0 - samples[i + 1]) * h;
        rl.drawLineEx(.{ .x = x0, .y = y0 }, .{ .x = x1, .y = y1 }, 1.35, C.ink_soft);
    }
    const lx = x + w;
    const ly = y + (1.0 - samples[samples.len - 1]) * h;
    rl.drawCircle(@intFromFloat(lx), @intFromFloat(ly), 3.0, C.lime);
    rl.drawCircleLines(@intFromFloat(lx), @intFromFloat(ly), 3.0, C.ink);
}

// ---------------------------------------------------------------------------
// 4. Data Model (interactive date ranges, channels, 30-day traffic bars)
// ---------------------------------------------------------------------------

const nav_items = [_]struct { label: []const u8, icon: IconKind }{
    .{ .label = "Home", .icon = .home },
    .{ .label = "Broadcast", .icon = .broadcast },
    .{ .label = "Channels and Numbers", .icon = .channels },
    .{ .label = "Analyze", .icon = .analyze },
    .{ .label = "Inbox", .icon = .inbox },
    .{ .label = "Journeys", .icon = .journeys },
    .{ .label = "AI Agents", .icon = .ai_agents },
    .{ .label = "Customer Profiles", .icon = .profiles },
    .{ .label = "Developer Tools", .icon = .dev_tools },
};

const bottom_nav_items = [_]struct { label: []const u8, icon: IconKind }{
    .{ .label = "Billing and pricing", .icon = .billing },
    .{ .label = "Account settings", .icon = .settings },
    .{ .label = "Help and Feedback", .icon = .help },
};

const range_labels = [_][]const u8{ "Today", "7 days", "30 days", "Month to date" };
const range_scales = [_]f32{ 0.04, 0.24, 1.0, 0.86 };

const channel_labels = [_][]const u8{ "All channels", "SMS", "WhatsApp", "Email", "RCS", "Viber" };
const channel_scales = [_]f32{ 1.0, 0.42, 0.28, 0.16, 0.09, 0.05 };

const DayPoint = struct {
    date: []const u8,
    delivered: u32,
    failed: u32,
};

const base_days = [30]DayPoint{
    .{ .date = "Oct 21", .delivered = 119200, .failed = 5400 },
    .{ .date = "Oct 22", .delivered = 113800, .failed = 4900 },
    .{ .date = "Oct 23", .delivered = 123400, .failed = 5100 },
    .{ .date = "Oct 24", .delivered = 82100, .failed = 3900 },
    .{ .date = "Oct 25", .delivered = 72400, .failed = 3500 },
    .{ .date = "Oct 26", .delivered = 109600, .failed = 4800 },
    .{ .date = "Oct 27", .delivered = 118900, .failed = 4700 },
    .{ .date = "Oct 28", .delivered = 116400, .failed = 5300 },
    .{ .date = "Oct 29", .delivered = 114100, .failed = 5100 },
    .{ .date = "Oct 30", .delivered = 129800, .failed = 6200 },
    .{ .date = "Oct 31", .delivered = 88500, .failed = 4100 },
    .{ .date = "Nov 1", .delivered = 78200, .failed = 3800 },
    .{ .date = "Nov 2", .delivered = 115200, .failed = 4900 },
    .{ .date = "Nov 3", .delivered = 122100, .failed = 5200 },
    .{ .date = "Nov 4", .delivered = 119800, .failed = 5000 },
    .{ .date = "Nov 5", .delivered = 116500, .failed = 4800 },
    .{ .date = "Nov 6", .delivered = 130400, .failed = 5900 },
    .{ .date = "Nov 7", .delivered = 86100, .failed = 4200 },
    .{ .date = "Nov 8", .delivered = 74800, .failed = 3600 },
    .{ .date = "Nov 9", .delivered = 108400, .failed = 4700 },
    .{ .date = "Nov 10", .delivered = 113900, .failed = 4900 },
    .{ .date = "Nov 11", .delivered = 112600, .failed = 4800 },
    .{ .date = "Nov 12", .delivered = 111800, .failed = 5100 },
    .{ .date = "Nov 13", .delivered = 129500, .failed = 6100 },
    .{ .date = "Nov 14", .delivered = 90400, .failed = 4300 },
    .{ .date = "Nov 15", .delivered = 81200, .failed = 3900 },
    .{ .date = "Nov 16", .delivered = 115600, .failed = 5200 },
    .{ .date = "Nov 17", .delivered = 120400, .failed = 5300 },
    .{ .date = "Nov 18", .delivered = 115100, .failed = 4950 },
    .{ .date = "Nov 19", .delivered = 113593, .failed = 5059 },
};

const spark_data = [5][12]f32{
    .{ 0.85, 0.25, 0.90, 0.30, 0.85, 0.28, 0.92, 0.35, 0.88, 0.42, 0.80, 0.72 },
    .{ 0.30, 0.85, 0.28, 0.88, 0.35, 0.84, 0.32, 0.90, 0.40, 0.86, 0.36, 0.78 },
    .{ 0.82, 0.45, 0.18, 0.65, 0.30, 0.72, 0.40, 0.62, 0.25, 0.70, 0.55, 0.68 },
    .{ 0.88, 0.32, 0.86, 0.35, 0.84, 0.30, 0.85, 0.38, 0.80, 0.42, 0.75, 0.78 },
    .{ 0.86, 0.30, 0.88, 0.34, 0.85, 0.28, 0.87, 0.36, 0.82, 0.45, 0.78, 0.74 },
};

// ---------------------------------------------------------------------------
// 5. Widget Metadata & Actions
// ---------------------------------------------------------------------------

const Action = union(enum) {
    select_nav: usize,
    select_bottom_nav: usize,
    select_range: usize,
    select_channel: usize,
    set_failed_only: bool,
    add_funds,
    open_broadcast_modal,
    close_modal,
    refresh,
};

const WidgetKind = enum {
    root,
    sidebar,
    brand,
    nav_item,
    main_scroll,
    search_bar,
    balance_pill,
    icon_circle,
    profile_badge,
    page_title,
    subtitle_text,
    pill_button,
    channel_note,
    kpi_card,
    traffic_card,
    traffic_info_strip,
    bar_chart,
    runway_card,
    runway_ruler,
    runway_progress,
    runway_notice,
    bottom_card,
    attention_row,
    health_row,
    modal_backdrop,
    modal_dialog,
};

const Widget = struct {
    kind: WidgetKind,
    label: []const u8 = "",
    sublabel: []const u8 = "",
    value: []const u8 = "",
    unit: []const u8 = "",
    delta: []const u8 = "",
    delta_positive: bool = true,
    delta_up: bool = true,
    icon: IconKind = .none,
    active: bool = false,
    lime_active: bool = false,
    dark_btn: bool = false,
    white_btn: bool = false,
    index: usize = 0,
    action: ?Action = null,
    progress: f32 = 0,
};

const ClipRect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    fn intersect(a: ClipRect, b: ClipRect) ClipRect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }

    fn contains(self: ClipRect, px: f32, py: f32) bool {
        return px >= self.x and px <= self.x + self.w and py >= self.y and py <= self.y + self.h;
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

fn roundness(rec: rl.Rectangle, radius: f32) f32 {
    const m = @min(rec.width, rec.height);
    if (m <= 0 or radius <= 0) return 0;
    return std.math.clamp((radius * 2.0) / m, 0.0, 1.0);
}

fn measureWidgetSize(
    raw_ctx: ?*anyopaque,
    known: zafi.Size(?f32),
    _: zafi.Size(zafi.AvailableSpace),
) zafi.Size(f32) {
    const w: *const Widget = @ptrCast(@alignCast(raw_ctx orelse return .{ .width = 0, .height = 0 }));
    return switch (w.kind) {
        .pill_button => blk: {
            const tw = g_fonts.measure(.medium, w.label, 13.5).x;
            const icon_pad: f32 = if (w.icon != .none) 22 else 0;
            break :blk .{
                .width = known.width orelse @ceil(tw + 28 + icon_pad),
                .height = known.height orelse 34,
            };
        },
        .balance_pill => blk: {
            const w1 = g_fonts.measure(.regular, "Balance ", 13).x;
            const w2 = g_fonts.measure(.semibold, w.value, 13).x;
            break :blk .{
                .width = known.width orelse @ceil(w1 + w2 + 48),
                .height = known.height orelse 36,
            };
        },
        .profile_badge => blk: {
            const w1 = g_fonts.measure(.semibold, w.label, 13).x;
            const w2 = g_fonts.measure(.regular, w.sublabel, 11.5).x;
            break :blk .{
                .width = known.width orelse @ceil(@max(w1, w2) + 46),
                .height = known.height orelse 36,
            };
        },
        .page_title => .{
            .width = known.width orelse @ceil(g_fonts.measure(.light, w.label, 42).x),
            .height = known.height orelse 44,
        },
        .subtitle_text => .{
            .width = known.width orelse @ceil(g_fonts.measure(.regular, w.label, 13.5).x),
            .height = known.height orelse 20,
        },
        .channel_note => .{
            .width = known.width orelse @ceil(g_fonts.measure(.regular, w.label, 12.5).x),
            .height = known.height orelse 20,
        },
        else => .{
            .width = known.width orelse 0,
            .height = known.height orelse 0,
        },
    };
}

fn measureCallback(
    raw_ctx: ?*anyopaque,
    inputs: zafi.LayoutInput,
    _: NodeId,
    node_style: *const zafi.Style,
) zafi.LayoutOutput {
    return zafi.compute_leaf_layout(inputs, node_style, raw_ctx, measureWidgetSize);
}

// ---------------------------------------------------------------------------
// 6. Multiplex Application State & zafi Layout Construction
// ---------------------------------------------------------------------------

const grid_5_cols = [_]zafi.GridTemplateComponent{
    .{ .single = p.fr(1) },
    .{ .single = p.fr(1) },
    .{ .single = p.fr(1) },
    .{ .single = p.fr(1) },
    .{ .single = p.fr(1) },
};
const grid_mid_cols = [_]zafi.GridTemplateComponent{
    .{ .single = p.fr(2.15) },
    .{ .single = p.fr(1.0) },
};
const grid_bottom_cols = [_]zafi.GridTemplateComponent{
    .{ .single = p.fr(1.55) },
    .{ .single = p.fr(1.0) },
};
const grid_2_equal = [_]zafi.GridTemplateComponent{
    .{ .single = p.fr(1) },
    .{ .single = p.fr(1) },
};

const App = struct {
    allocator: std.mem.Allocator,
    fonts: Fonts,
    tree: zafi.Tree,
    arena: std.heap.ArenaAllocator,

    // Interactive state
    active_nav: usize = 0,
    active_range: usize = 2, // "30 days"
    active_channel: usize = 0, // "All channels"
    failed_only: bool = false,
    selected_day: usize = 29, // "Nov 19"
    balance_dollars: f64 = 11840.22,
    show_modal: bool = false,
    scroll_y: f32 = 0,
    max_scroll_y: f32 = 0,
    refresh_clicks: u32 = 0,

    // Layout & hit-test tracking
    dirty: bool = true,
    last_w: i32 = 0,
    last_h: i32 = 0,
    root_id: NodeId = 0,
    main_scroll_id: NodeId = 0,
    chart_rect: rl.Rectangle = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    hovered_node: ?NodeId = null,
    hovered_action: ?Action = null,

    fn init(allocator: std.mem.Allocator) App {
        return .{
            .allocator = allocator,
            .fonts = Fonts.init(),
            .tree = zafi.Tree.init(allocator),
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    fn deinit(self: *App) void {
        self.tree.deinit();
        self.arena.deinit();
        self.fonts.deinit();
    }

    fn newW(self: *App, w: Widget) !*Widget {
        const ptr = try self.arena.allocator().create(Widget);
        ptr.* = w;
        return ptr;
    }

    fn fmtComma(buf: []u8, value: u64) []const u8 {
        var tmp: [32]u8 = undefined;
        const raw = std.fmt.bufPrint(&tmp, "{d}", .{value}) catch "0";
        var out_idx: usize = 0;
        for (raw, 0..) |ch, idx| {
            const rem = raw.len - idx;
            if (idx > 0 and rem % 3 == 0 and out_idx < buf.len) {
                buf[out_idx] = ',';
                out_idx += 1;
            }
            if (out_idx < buf.len) {
                buf[out_idx] = ch;
                out_idx += 1;
            }
        }
        return buf[0..out_idx];
    }

    fn scaledDay(self: *const App, idx: usize) DayPoint {
        const d = base_days[idx];
        const ch_s = channel_scales[self.active_channel];
        return .{
            .date = d.date,
            .delivered = @intFromFloat(@round(@as(f32, @floatFromInt(d.delivered)) * ch_s)),
            .failed = @intFromFloat(@round(@as(f32, @floatFromInt(d.failed)) * ch_s)),
        };
    }

    fn rebuildAndLayout(self: *App, width: i32, height: i32) !void {
        const w_f: f32 = @floatFromInt(@max(width, 960));
        const h_f: f32 = @floatFromInt(@max(height, 640));

        self.tree.clear();
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();

        // -- Sidebar ---------------------------------------------------------
        const brand = try self.tree.new_leaf_with_context(.{
            .size = .{ .width = p.percent(1), .height = p.length(36) },
            .margin = .{
                .left = zafi.LengthPercentageAuto.length(6),
                .right = zafi.LengthPercentageAuto.zero(),
                .top = zafi.LengthPercentageAuto.length(2),
                .bottom = zafi.LengthPercentageAuto.length(18),
            },
        }, try self.newW(.{ .kind = .brand, .label = "Multiplex" }));

        var nav_nodes: [nav_items.len]NodeId = undefined;
        for (nav_items, 0..) |item, idx| {
            nav_nodes[idx] = try self.tree.new_leaf_with_context(.{
                .size = .{ .width = p.percent(1), .height = p.length(36) },
            }, try self.newW(.{
                .kind = .nav_item,
                .label = item.label,
                .icon = item.icon,
                .active = idx == self.active_nav,
                .action = .{ .select_nav = idx },
            }));
        }

        const nav_top = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .column,
            .gap = .{ .width = zafi.LengthPercentage.zero(), .height = zafi.LengthPercentage.length(3) },
            .size = .{ .width = p.percent(1), .height = p.auto() },
        }, &nav_nodes);

        const sidebar_top = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .column,
            .size = .{ .width = p.percent(1), .height = p.auto() },
        }, &.{ brand, nav_top });

        var bottom_nav_nodes: [bottom_nav_items.len]NodeId = undefined;
        for (bottom_nav_items, 0..) |item, idx| {
            bottom_nav_nodes[idx] = try self.tree.new_leaf_with_context(.{
                .size = .{ .width = p.percent(1), .height = p.length(34) },
            }, try self.newW(.{
                .kind = .nav_item,
                .label = item.label,
                .icon = item.icon,
                .active = false,
                .action = .{ .select_bottom_nav = idx },
            }));
        }

        const sidebar_bottom = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .column,
            .gap = .{ .width = zafi.LengthPercentage.zero(), .height = zafi.LengthPercentage.length(2) },
            .size = .{ .width = p.percent(1), .height = p.auto() },
        }, &bottom_nav_nodes);

        const sidebar = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .column,
            .justify_content = .space_between,
            .size = .{ .width = p.length(228), .height = p.percent(1) },
            .padding = .{
                .left = zafi.LengthPercentage.length(16),
                .right = zafi.LengthPercentage.length(14),
                .top = zafi.LengthPercentage.length(18),
                .bottom = zafi.LengthPercentage.length(22),
            },
            .flex_shrink = 0,
        }, &.{ sidebar_top, sidebar_bottom });
        try self.tree.set_node_context(sidebar, try self.newW(.{ .kind = .sidebar }));

        // -- Top Utility Bar -------------------------------------------------
        const search_bar = try self.tree.new_leaf_with_context(.{
            .size = .{ .width = p.length(330), .height = p.length(38) },
            .flex_shrink = 0,
        }, try self.newW(.{
            .kind = .search_bar,
            .label = "Search messages, numbers, senders",
            .icon = .search,
        }));

        var bal_whole_buf: [24]u8 = undefined;
        const bal_pill_str = try std.fmt.allocPrint(a, "${s}", .{fmtComma(&bal_whole_buf, @intFromFloat(@floor(self.balance_dollars)))});
        const balance_pill = try self.tree.new_leaf_with_context(.{ .flex_shrink = 0 }, try self.newW(.{
            .kind = .balance_pill,
            .value = bal_pill_str,
            .action = .add_funds,
        }));

        const bell_btn = try self.tree.new_leaf_with_context(.{
            .size = .{ .width = p.length(36), .height = p.length(36) },
            .flex_shrink = 0,
        }, try self.newW(.{ .kind = .icon_circle, .icon = .bell }));

        const profile = try self.tree.new_leaf_with_context(.{ .flex_shrink = 0 }, try self.newW(.{
            .kind = .profile_badge,
            .label = "Dana Whitfield",
            .sublabel = "Lumen Retail Group",
        }));

        const top_right = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .row,
            .align_items = .center,
            .gap = .{ .width = zafi.LengthPercentage.length(10), .height = zafi.LengthPercentage.zero() },
        }, &.{ balance_pill, bell_btn, profile });

        const top_bar = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .row,
            .justify_content = .space_between,
            .align_items = .center,
            .size = .{ .width = p.percent(1), .height = p.length(42) },
            .flex_shrink = 0,
        }, &.{ search_bar, top_right });

        // -- Page Header ("Overview" + Date Pills + Create broadcast) --------
        const title_text = if (self.active_nav == 0) "Overview" else nav_items[self.active_nav].label;
        const page_title = try self.tree.new_leaf_with_context(.{}, try self.newW(.{
            .kind = .page_title,
            .label = title_text,
        }));

        const updated_min: u32 = (32 + self.refresh_clicks) % 60;
        const subtitle_str = try std.fmt.allocPrint(
            a,
            "Lumen Retail Group  \xC2\xB7  Prepaid  \xC2\xB7  Updated 14:{d:0>2} UTC",
            .{updated_min},
        );
        const subtitle = try self.tree.new_leaf_with_context(.{}, try self.newW(.{
            .kind = .subtitle_text,
            .label = subtitle_str,
        }));

        const refresh_icon = try self.tree.new_leaf_with_context(.{
            .size = .{ .width = p.length(22), .height = p.length(22) },
        }, try self.newW(.{
            .kind = .icon_circle,
            .icon = .refresh,
            .white_btn = false,
            .action = .refresh,
        }));

        const subtitle_row = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .row,
            .align_items = .center,
            .gap = .{ .width = zafi.LengthPercentage.length(6), .height = zafi.LengthPercentage.zero() },
        }, &.{ subtitle, refresh_icon });

        const header_left = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .column,
            .gap = .{ .width = zafi.LengthPercentage.zero(), .height = zafi.LengthPercentage.length(8) },
        }, &.{ page_title, subtitle_row });

        var range_nodes: [5]NodeId = undefined;
        for (range_labels, 0..) |lbl, idx| {
            range_nodes[idx] = try self.tree.new_leaf_with_context(.{ .flex_shrink = 0 }, try self.newW(.{
                .kind = .pill_button,
                .label = lbl,
                .active = idx == self.active_range,
                .dark_btn = idx == self.active_range,
                .white_btn = idx != self.active_range,
                .action = .{ .select_range = idx },
            }));
        }
        range_nodes[4] = try self.tree.new_leaf_with_context(.{
            .flex_shrink = 0,
            .margin = .{
                .left = zafi.LengthPercentageAuto.length(4),
                .right = zafi.LengthPercentageAuto.zero(),
                .top = zafi.LengthPercentageAuto.zero(),
                .bottom = zafi.LengthPercentageAuto.zero(),
            },
        }, try self.newW(.{
            .kind = .pill_button,
            .label = "Create broadcast",
            .icon = .broadcast,
            .dark_btn = true,
            .action = .open_broadcast_modal,
        }));

        const header_right = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .row,
            .align_items = .center,
            .gap = .{ .width = zafi.LengthPercentage.length(8), .height = zafi.LengthPercentage.zero() },
        }, &range_nodes);

        const header_row = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .row,
            .justify_content = .space_between,
            .align_items = .flex_end,
            .size = .{ .width = p.percent(1), .height = p.auto() },
            .margin = .{
                .left = zafi.LengthPercentageAuto.zero(),
                .right = zafi.LengthPercentageAuto.zero(),
                .top = zafi.LengthPercentageAuto.length(4),
                .bottom = zafi.LengthPercentageAuto.zero(),
            },
            .flex_shrink = 0,
        }, &.{ header_left, header_right });

        // -- Channel Filter Pills --------------------------------------------
        var ch_nodes: [channel_labels.len + 1]NodeId = undefined;
        for (channel_labels, 0..) |lbl, idx| {
            ch_nodes[idx] = try self.tree.new_leaf_with_context(.{ .flex_shrink = 0 }, try self.newW(.{
                .kind = .pill_button,
                .label = lbl,
                .lime_active = idx == self.active_channel,
                .white_btn = idx != self.active_channel,
                .action = .{ .select_channel = idx },
            }));
        }
        ch_nodes[channel_labels.len] = try self.tree.new_leaf_with_context(.{
            .margin = .{
                .left = zafi.LengthPercentageAuto.length(8),
                .right = zafi.LengthPercentageAuto.zero(),
                .top = zafi.LengthPercentageAuto.zero(),
                .bottom = zafi.LengthPercentageAuto.zero(),
            },
        }, try self.newW(.{
            .kind = .channel_note,
            .label = "Voice and video have their own card, in calls and minutes.",
        }));

        const filter_row = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .row,
            .flex_wrap = .wrap,
            .align_items = .center,
            .gap = .{ .width = zafi.LengthPercentage.length(8), .height = zafi.LengthPercentage.length(8) },
            .size = .{ .width = p.percent(1), .height = p.auto() },
            .flex_shrink = 0,
        }, &ch_nodes);

        // -- 5-Column KPI Grid -----------------------------------------------
        const scale = range_scales[self.active_range] * channel_scales[self.active_channel];
        const total_m = 3.5 * scale;
        const traffic_val = if (total_m >= 1.0)
            try std.fmt.allocPrint(a, "{d:.1}", .{total_m})
        else
            try std.fmt.allocPrint(a, "{d:.0}", .{total_m * 1000.0});
        const traffic_unit: []const u8 = if (total_m >= 1.0) "M" else "K";

        var fail_buf: [24]u8 = undefined;
        const fail_val = try a.dupe(u8, fmtComma(&fail_buf, @max(1, @as(u64, @intFromFloat(@round(121748.0 * scale))))));

        var spend_buf: [24]u8 = undefined;
        const spend_val = try a.dupe(u8, fmtComma(&spend_buf, @max(1, @as(u64, @intFromFloat(@round(24039.0 * scale))))));

        const kpi_specs = [5]Widget{
            .{
                .kind = .kpi_card,
                .label = "Total traffic",
                .value = traffic_val,
                .unit = traffic_unit,
                .delta = "5.5%",
                .delta_positive = true,
                .delta_up = true,
                .sublabel = "vs. previous 30 days",
                .index = 0,
            },
            .{
                .kind = .kpi_card,
                .label = "Delivery rate",
                .value = "96.5",
                .unit = "%",
                .delta = "0.1%",
                .delta_positive = false,
                .delta_up = false,
                .sublabel = "vs. previous 30 days",
                .index = 1,
            },
            .{
                .kind = .kpi_card,
                .label = "Failed messages",
                .value = fail_val,
                .unit = "",
                .delta = "10.1%",
                .delta_positive = false,
                .delta_up = true,
                .sublabel = "vs. previous 30 days",
                .index = 2,
            },
            .{
                .kind = .kpi_card,
                .label = "Seen rate",
                .value = "79.4",
                .unit = "%",
                .delta = "0.1%",
                .delta_positive = true,
                .delta_up = true,
                .sublabel = "WhatsApp, RCS and Viber",
                .index = 3,
            },
            .{
                .kind = .kpi_card,
                .label = "Spend",
                .value = spend_val,
                .unit = "$",
                .delta = "7.7%",
                .delta_positive = false,
                .delta_up = true,
                .sublabel = "vs. previous 30 days",
                .index = 4,
            },
        };

        var kpi_nodes: [5]NodeId = undefined;
        for (kpi_specs, 0..) |spec, idx| {
            kpi_nodes[idx] = try self.tree.new_leaf_with_context(.{
                .size = .{ .width = p.auto(), .height = p.length(134) },
            }, try self.newW(spec));
        }

        const kpi_grid = try self.tree.new_with_children(.{
            .display = .grid,
            .grid_template_columns = &grid_5_cols,
            .gap = .{ .width = zafi.LengthPercentage.length(14), .height = zafi.LengthPercentage.length(14) },
            .size = .{ .width = p.percent(1), .height = p.auto() },
            .flex_shrink = 0,
        }, &kpi_nodes);

        // -- Middle Analytics Row (Traffic Over Time + Balance and Runway) ---
        const all_traffic_btn = try self.tree.new_leaf_with_context(.{ .flex_shrink = 0 }, try self.newW(.{
            .kind = .pill_button,
            .label = "All traffic",
            .dark_btn = !self.failed_only,
            .white_btn = self.failed_only,
            .action = .{ .set_failed_only = false },
        }));
        const failed_only_btn = try self.tree.new_leaf_with_context(.{ .flex_shrink = 0 }, try self.newW(.{
            .kind = .pill_button,
            .label = "Failed only",
            .dark_btn = self.failed_only,
            .white_btn = !self.failed_only,
            .action = .{ .set_failed_only = true },
        }));
        const more_btn = try self.tree.new_leaf_with_context(.{
            .size = .{ .width = p.length(34), .height = p.length(34) },
            .flex_shrink = 0,
        }, try self.newW(.{ .kind = .icon_circle, .icon = .dots }));

        const traffic_btns = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .row,
            .align_items = .center,
            .gap = .{ .width = zafi.LengthPercentage.length(8), .height = zafi.LengthPercentage.zero() },
        }, &.{ all_traffic_btn, failed_only_btn, more_btn });

        const traffic_header_spacer = try self.tree.new_leaf(.{ .flex_grow = 1 });
        const traffic_header = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .row,
            .justify_content = .space_between,
            .align_items = .flex_start,
            .size = .{ .width = p.percent(1), .height = p.length(42) },
            .flex_shrink = 0,
        }, &.{ traffic_header_spacer, traffic_btns });

        const sel = self.scaledDay(self.selected_day);
        var del_buf: [24]u8 = undefined;
        var fld_buf: [24]u8 = undefined;
        const del_str = try a.dupe(u8, fmtComma(&del_buf, sel.delivered));
        const fld_str = try a.dupe(u8, fmtComma(&fld_buf, sel.failed));
        const date_hdr = try std.fmt.allocPrint(a, "{s} \xC2\xB7 {s}", .{
            if (self.selected_day == 29) "Latest" else "Selected",
            sel.date,
        });

        const info_strip = try self.tree.new_leaf_with_context(.{
            .size = .{ .width = p.percent(1), .height = p.length(36) },
            .flex_shrink = 0,
        }, try self.newW(.{
            .kind = .traffic_info_strip,
            .label = date_hdr,
            .value = del_str,
            .unit = fld_str,
        }));

        const chart_area = try self.tree.new_leaf_with_context(.{
            .size = .{ .width = p.percent(1), .height = p.length(242) },
            .flex_grow = 1,
        }, try self.newW(.{ .kind = .bar_chart }));

        const traffic_sub = try std.fmt.allocPrint(a, "{s} \xC2\xB7 outbound messages per day", .{channel_labels[self.active_channel]});
        const traffic_card = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .column,
            .padding = lpRectXY(22, 20),
            .gap = .{ .width = zafi.LengthPercentage.zero(), .height = zafi.LengthPercentage.length(12) },
            .size = .{ .width = p.auto(), .height = p.length(374) },
        }, &.{ traffic_header, info_strip, chart_area });
        try self.tree.set_node_context(traffic_card, try self.newW(.{
            .kind = .traffic_card,
            .label = "Traffic over time",
            .sublabel = traffic_sub,
        }));

        // -- Right Hero Yellow Card: Balance and Runway ----------------------
        const daily_burn: f64 = 1056.0;
        const runway_days: u32 = @intFromFloat(@max(1.0, @floor(self.balance_dollars / daily_burn)));
        var run_whole_buf: [24]u8 = undefined;
        const run_whole = try a.dupe(u8, fmtComma(&run_whole_buf, @intFromFloat(@floor(self.balance_dollars))));
        const cents: u32 = @intFromFloat(@round((self.balance_dollars - @floor(self.balance_dollars)) * 100.0));
        const run_cents = try std.fmt.allocPrint(a, ".{d:0>2}", .{cents % 100});
        const run_sub = try std.fmt.allocPrint(a, "Lasts about {d} days, until Nov 30", .{runway_days});

        const runway_spacer = try self.tree.new_leaf(.{
            .size = .{ .width = p.percent(1), .height = p.length(128) },
            .flex_shrink = 0,
        });

        const runway_ruler = try self.tree.new_leaf_with_context(.{
            .size = .{ .width = p.percent(1), .height = p.length(54) },
            .flex_shrink = 0,
        }, try self.newW(.{
            .kind = .runway_ruler,
            .index = @min(runway_days, 28),
        }));

        const runway_progress = try self.tree.new_leaf_with_context(.{
            .size = .{ .width = p.percent(1), .height = p.length(54) },
            .flex_shrink = 0,
        }, try self.newW(.{
            .kind = .runway_progress,
            .progress = 20523.0 / 32577.0,
        }));

        const runway_notice = try self.tree.new_leaf_with_context(.{
            .size = .{ .width = p.percent(1), .height = p.length(32) },
            .flex_shrink = 0,
        }, try self.newW(.{
            .kind = .runway_notice,
            .label = "Auto recharge off \xC2\xB7 low-balance email at $2,000",
        }));

        const add_funds_btn = try self.tree.new_leaf_with_context(.{
            .size = .{ .width = p.auto(), .height = p.length(40) },
        }, try self.newW(.{
            .kind = .pill_button,
            .label = "Add funds",
            .icon = .plus,
            .dark_btn = true,
            .action = .add_funds,
        }));
        const pay_settings_btn = try self.tree.new_leaf_with_context(.{
            .size = .{ .width = p.auto(), .height = p.length(40) },
        }, try self.newW(.{
            .kind = .pill_button,
            .label = "Payment settings",
            .white_btn = true,
            .action = .{ .select_bottom_nav = 0 },
        }));

        const runway_ctas = try self.tree.new_with_children(.{
            .display = .grid,
            .grid_template_columns = &grid_2_equal,
            .gap = .{ .width = zafi.LengthPercentage.length(10), .height = zafi.LengthPercentage.zero() },
            .size = .{ .width = p.percent(1), .height = p.length(40) },
            .flex_shrink = 0,
        }, &.{ add_funds_btn, pay_settings_btn });

        const runway_card = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .column,
            .justify_content = .space_between,
            .padding = lpRectXY(22, 20),
            .size = .{ .width = p.auto(), .height = p.length(374) },
        }, &.{ runway_spacer, runway_ruler, runway_progress, runway_notice, runway_ctas });
        try self.tree.set_node_context(runway_card, try self.newW(.{
            .kind = .runway_card,
            .label = "Balance and runway",
            .sublabel = "Prepaid \xC2\xB7 $1,056 a day across all channels and voice",
            .value = run_whole,
            .unit = run_cents,
            .delta = run_sub,
        }));

        const middle_grid = try self.tree.new_with_children(.{
            .display = .grid,
            .grid_template_columns = &grid_mid_cols,
            .gap = .{ .width = zafi.LengthPercentage.length(16), .height = zafi.LengthPercentage.length(16) },
            .size = .{ .width = p.percent(1), .height = p.auto() },
            .flex_shrink = 0,
        }, &.{ traffic_card, runway_card });

        // -- Bottom Row: Needs attention + Delivery health -------------------
        const att1 = try self.tree.new_leaf_with_context(.{
            .size = .{ .width = p.percent(1), .height = p.length(44) },
        }, try self.newW(.{
            .kind = .attention_row,
            .label = "US 10DLC campaign renewal due in 5 days",
            .sublabel = "Lumen Retail Transactional  \xC2\xB7  SMS",
            .value = "Action needed",
            .lime_active = true,
        }));
        const att2 = try self.tree.new_leaf_with_context(.{
            .size = .{ .width = p.percent(1), .height = p.length(44) },
        }, try self.newW(.{
            .kind = .attention_row,
            .label = "WhatsApp template quality dropped to Medium",
            .sublabel = "order_shipped_v3  \xC2\xB7  4,120 sends today",
            .value = "Review",
            .lime_active = false,
        }));
        const att3 = try self.tree.new_leaf_with_context(.{
            .size = .{ .width = p.percent(1), .height = p.length(44) },
        }, try self.newW(.{
            .kind = .attention_row,
            .label = "Auto recharge is disabled for Prepaid account",
            .sublabel = "Low-balance threshold alert set at $2,000",
            .value = "Configure",
            .lime_active = false,
        }));

        const attention_card = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .column,
            .padding = .{
                .left = zafi.LengthPercentage.length(22),
                .right = zafi.LengthPercentage.length(22),
                .top = zafi.LengthPercentage.length(54),
                .bottom = zafi.LengthPercentage.length(18),
            },
            .gap = .{ .width = zafi.LengthPercentage.zero(), .height = zafi.LengthPercentage.length(8) },
            .size = .{ .width = p.auto(), .height = p.length(218) },
        }, &.{ att1, att2, att3 });
        try self.tree.set_node_context(attention_card, try self.newW(.{
            .kind = .bottom_card,
            .label = "Needs attention",
        }));

        const open_logs_btn = try self.tree.new_leaf_with_context(.{ .flex_shrink = 0 }, try self.newW(.{
            .kind = .pill_button,
            .label = "Open logs",
            .icon = .arrow_ne,
            .white_btn = true,
            .action = .{ .select_nav = 8 },
        }));
        const health_hdr = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .row,
            .justify_content = .flex_end,
            .align_items = .center,
            .size = .{ .width = p.percent(1), .height = p.length(34) },
            .flex_shrink = 0,
        }, &.{open_logs_btn});

        const h1 = try self.tree.new_leaf_with_context(.{ .size = .{ .width = p.percent(1), .height = p.length(26) } }, try self.newW(.{ .kind = .health_row, .label = "SMS", .value = "98.4%", .progress = 0.984 }));
        const h2 = try self.tree.new_leaf_with_context(.{ .size = .{ .width = p.percent(1), .height = p.length(26) } }, try self.newW(.{ .kind = .health_row, .label = "WhatsApp", .value = "99.1%", .progress = 0.991 }));
        const h3 = try self.tree.new_leaf_with_context(.{ .size = .{ .width = p.percent(1), .height = p.length(26) } }, try self.newW(.{ .kind = .health_row, .label = "Email", .value = "94.2%", .progress = 0.942 }));
        const h4 = try self.tree.new_leaf_with_context(.{ .size = .{ .width = p.percent(1), .height = p.length(26) } }, try self.newW(.{ .kind = .health_row, .label = "RCS & Viber", .value = "96.8%", .progress = 0.968 }));

        const health_card = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .column,
            .padding = lpRectXY(22, 16),
            .gap = .{ .width = zafi.LengthPercentage.zero(), .height = zafi.LengthPercentage.length(10) },
            .size = .{ .width = p.auto(), .height = p.length(218) },
        }, &.{ health_hdr, h1, h2, h3, h4 });
        try self.tree.set_node_context(health_card, try self.newW(.{
            .kind = .bottom_card,
            .label = "Delivery health",
        }));

        const bottom_grid = try self.tree.new_with_children(.{
            .display = .grid,
            .grid_template_columns = &grid_bottom_cols,
            .gap = .{ .width = zafi.LengthPercentage.length(16), .height = zafi.LengthPercentage.length(16) },
            .size = .{ .width = p.percent(1), .height = p.auto() },
            .flex_shrink = 0,
        }, &.{ attention_card, health_card });

        // -- Main Scrollable Column ------------------------------------------
        self.main_scroll_id = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .column,
            .flex_grow = 1,
            .min_size = .{ .width = zafi.LengthPercentageAuto.length(0), .height = zafi.LengthPercentageAuto.length(0) },
            .size = .{ .width = p.auto(), .height = p.percent(1) },
            .padding = .{
                .left = zafi.LengthPercentage.length(10),
                .right = zafi.LengthPercentage.length(28),
                .top = zafi.LengthPercentage.length(16),
                .bottom = zafi.LengthPercentage.length(24),
            },
            .gap = .{ .width = zafi.LengthPercentage.zero(), .height = zafi.LengthPercentage.length(16) },
            .overflow = .{ .x = .hidden, .y = .scroll },
        }, &.{ top_bar, header_row, filter_row, kpi_grid, middle_grid, bottom_grid });
        try self.tree.set_node_context(self.main_scroll_id, try self.newW(.{ .kind = .main_scroll }));

        // -- Optional Out-of-Flow "Create broadcast" Modal -------------------
        var root_kids: [3]NodeId = .{ sidebar, self.main_scroll_id, undefined };
        var root_kid_count: usize = 2;

        if (self.show_modal) {
            const cancel_btn = try self.tree.new_leaf_with_context(.{}, try self.newW(.{
                .kind = .pill_button,
                .label = "Cancel",
                .white_btn = true,
                .action = .close_modal,
            }));
            const send_btn = try self.tree.new_leaf_with_context(.{}, try self.newW(.{
                .kind = .pill_button,
                .label = "Launch broadcast",
                .icon = .broadcast,
                .dark_btn = true,
                .action = .close_modal,
            }));
            const modal_actions = try self.tree.new_with_children(.{
                .display = .flex,
                .flex_direction = .row,
                .justify_content = .flex_end,
                .gap = .{ .width = zafi.LengthPercentage.length(10), .height = zafi.LengthPercentage.zero() },
                .size = .{ .width = p.percent(1), .height = p.auto() },
            }, &.{ cancel_btn, send_btn });

            const modal_dialog = try self.tree.new_with_children(.{
                .display = .flex,
                .flex_direction = .column,
                .justify_content = .flex_end,
                .size = .{ .width = p.length(460), .height = p.length(230) },
                .padding = lpRect(24),
            }, &.{modal_actions});
            try self.tree.set_node_context(modal_dialog, try self.newW(.{
                .kind = .modal_dialog,
                .label = "Create broadcast",
                .sublabel = "Schedule a multi-channel campaign across SMS, WhatsApp, and RCS. Positioned via zafi position: .absolute hoisting.",
            }));

            const backdrop = try self.tree.new_with_children(.{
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
            }, &.{modal_dialog});
            try self.tree.set_node_context(backdrop, try self.newW(.{
                .kind = .modal_backdrop,
                .action = .close_modal,
            }));

            root_kids[2] = backdrop;
            root_kid_count = 3;
        }

        self.root_id = try self.tree.new_with_children(.{
            .display = .flex,
            .flex_direction = .row,
            .position = .relative,
            .size = .{ .width = p.length(w_f), .height = p.length(h_f) },
        }, root_kids[0..root_kid_count]);
        try self.tree.set_node_context(self.root_id, try self.newW(.{ .kind = .root }));

        try self.tree.compute_layout_with_measure(self.root_id, .{
            .width = .{ .definite = w_f },
            .height = .{ .definite = h_f },
        }, measureCallback);

        const scroll_l = try self.tree.layout_of(self.main_scroll_id);
        const overflow = scroll_l.scrollable_overflow_rect.rect();
        self.max_scroll_y = @max(0.0, overflow.bottom - scroll_l.size.height + 24.0);
        self.scroll_y = std.math.clamp(self.scroll_y, 0.0, self.max_scroll_y);
        self.dirty = false;
    }

    // -- Reverse-Paint Hit Testing -------------------------------------------

    const Hit = struct { node: ?NodeId = null, action: ?Action = null };

    fn hitTest(self: *const App, id: NodeId, px: f32, py: f32, clip: ClipRect, mouse: rl.Vector2) !Hit {
        const l = try self.tree.layout_of(id);
        if (l.size.width <= 0 or l.size.height <= 0) return .{};

        const ax = px + l.location.x;
        const ay = py + l.location.y;
        const vis = clip.intersect(.{ .x = ax, .y = ay, .w = l.size.width, .h = l.size.height });

        // Hoisted OOF overlays first (topmost)
        const hoisted = try self.tree.hoisted_child_count(id);
        var hi = hoisted;
        while (hi > 0) {
            hi -= 1;
            const oof = try self.tree.get_hoisted_child_id(id, hi);
            const r = try self.hitTest(oof, ax, ay, clip, mouse);
            if (r.node != null) return r;
        }

        if (!vis.contains(mouse.x, mouse.y)) return .{};

        var sy: f32 = 0;
        var child_clip = clip;
        var own_action: ?Action = null;
        if (self.tree.get_node_context(id)) |raw| {
            const w: *const Widget = @ptrCast(@alignCast(raw));
            own_action = w.action;
            if (w.kind == .main_scroll) {
                sy = self.scroll_y;
                child_clip = vis;
            }
        }

        const kids = try self.tree.children(id);
        var ki = kids.len;
        while (ki > 0) {
            ki -= 1;
            const child = kids[ki];
            if (self.tree.is_out_of_flow(child)) continue;
            const r = try self.hitTest(child, ax, ay - sy, child_clip, mouse);
            if (r.node != null) {
                return .{ .node = r.node, .action = r.action orelse own_action };
            }
        }
        return .{ .node = id, .action = own_action };
    }

    fn handleInput(self: *App, mouse: rl.Vector2) !void {
        const full = ClipRect{ .x = 0, .y = 0, .w = @floatFromInt(self.last_w), .h = @floatFromInt(self.last_h) };
        const hit = try self.hitTest(self.root_id, 0, 0, full, mouse);
        self.hovered_node = hit.node;
        self.hovered_action = hit.action;

        // Keyboard day-scrubbing for bar chart + Esc to close modal
        if (rl.isKeyPressed(.escape) and self.show_modal) {
            self.show_modal = false;
            self.dirty = true;
        }
        if (!self.show_modal) {
            if (rl.isKeyPressed(.left) or rl.isKeyPressedRepeat(.left)) {
                if (self.selected_day > 0) {
                    self.selected_day -= 1;
                    self.dirty = true;
                }
            }
            if (rl.isKeyPressed(.right) or rl.isKeyPressedRepeat(.right)) {
                if (self.selected_day + 1 < base_days.len) {
                    self.selected_day += 1;
                    self.dirty = true;
                }
            }
            // Hovering over the bar chart interactively selects that day!
            const plot_x = self.chart_rect.x + 56;
            const plot_w = @max(1.0, self.chart_rect.width - 66);
            const plot_y = self.chart_rect.y + 8;
            const plot_h = @max(1.0, self.chart_rect.height - 34);
            if (mouse.x >= plot_x and mouse.x <= plot_x + plot_w and mouse.y >= plot_y and mouse.y <= plot_y + plot_h) {
                const frac = (mouse.x - plot_x) / plot_w;
                const day_idx: usize = @min(base_days.len - 1, @as(usize, @intFromFloat(@floor(frac * @as(f32, base_days.len)))));
                if (day_idx != self.selected_day) {
                    self.selected_day = day_idx;
                    self.dirty = true;
                }
            }
        }

        // Smooth mouse-wheel scroll on main pane
        const wheel = rl.getMouseWheelMove();
        if (wheel != 0 and !self.show_modal) {
            self.scroll_y = std.math.clamp(self.scroll_y - wheel * 40.0, 0.0, self.max_scroll_y);
        }

        if (rl.isMouseButtonPressed(.left)) {
            if (self.hovered_action) |act| {
                switch (act) {
                    .select_nav => |idx| {
                        self.active_nav = idx;
                        self.dirty = true;
                    },
                    .select_bottom_nav => {},
                    .select_range => |idx| {
                        self.active_range = idx;
                        self.dirty = true;
                    },
                    .select_channel => |idx| {
                        self.active_channel = idx;
                        self.dirty = true;
                    },
                    .set_failed_only => |v| {
                        self.failed_only = v;
                        self.dirty = true;
                    },
                    .add_funds => {
                        self.balance_dollars += 1000.0;
                        self.dirty = true;
                    },
                    .open_broadcast_modal => {
                        self.show_modal = true;
                        self.dirty = true;
                    },
                    .close_modal => {
                        self.show_modal = false;
                        self.dirty = true;
                    },
                    .refresh => {
                        self.refresh_clicks += 1;
                        self.dirty = true;
                    },
                }
            }
        }
    }

    // -- Rendering Traversal -------------------------------------------------

    fn paintNode(self: *App, id: NodeId, px: f32, py: f32, clip: ClipRect) !void {
        const l = try self.tree.layout_of(id);
        if (l.size.width <= 0 or l.size.height <= 0) return;

        const ax = px + l.location.x;
        const ay = py + l.location.y;
        const rec = rl.Rectangle{ .x = ax, .y = ay, .width = l.size.width, .height = l.size.height };

        var sy: f32 = 0;
        var child_clip = clip;
        var scissored = false;

        if (self.tree.get_node_context(id)) |raw| {
            const w: *const Widget = @ptrCast(@alignCast(raw));
            const hovered = self.hovered_node == id;

            switch (w.kind) {
                .root => rl.clearBackground(C.canvas),
                .sidebar => {},
                .brand => {
                    const icon_rec = rl.Rectangle{ .x = ax, .y = ay + 2, .width = 30, .height = 30 };
                    rl.drawRectangleRounded(icon_rec, 0.32, 8, C.lime);
                    drawIcon(.brand_pulse, ax + 15, ay + 17, C.ink);
                    self.fonts.draw(.semibold, w.label, ax + 40, ay + 8, 17, C.ink);
                },
                .nav_item => {
                    const r = roundness(rec, 18);
                    if (w.active) {
                        rl.drawRectangleRounded(rec, r, 10, C.ink);
                    } else if (hovered) {
                        rl.drawRectangleRounded(rec, r, 10, C.hover_bg);
                    }
                    const fg = if (w.active) C.white else C.ink_soft;
                    drawIcon(w.icon, ax + 20, ay + rec.height * 0.5, fg);
                    self.fonts.draw(if (w.active) .medium else .regular, w.label, ax + 38, ay + (rec.height - 14) * 0.5, 13.5, fg);
                },
                .main_scroll => {
                    sy = self.scroll_y;
                    const sc = clip.intersect(.{ .x = ax, .y = ay, .w = l.size.width, .h = l.size.height });
                    child_clip = sc;
                    rl.beginScissorMode(
                        @intFromFloat(@floor(sc.x)),
                        @intFromFloat(@floor(sc.y)),
                        @intFromFloat(@ceil(sc.w)),
                        @intFromFloat(@ceil(sc.h)),
                    );
                    scissored = true;
                },
                .search_bar => {
                    const r = roundness(rec, 19);
                    rl.drawRectangleRounded(rec, r, 10, C.white);
                    drawIcon(.search, ax + 20, ay + rec.height * 0.5, C.faint);
                    self.fonts.draw(.regular, w.label, ax + 38, ay + (rec.height - 13) * 0.5, 13, C.faint);
                },
                .balance_pill => {
                    const r = roundness(rec, 18);
                    rl.drawRectangleRounded(rec, r, 10, if (hovered) C.soft_strip else C.white);
                    rl.drawCircle(@intFromFloat(ax + 18), @intFromFloat(ay + rec.height * 0.5), 11, C.lime);
                    drawIcon(.wallet, ax + 18, ay + rec.height * 0.5, C.ink);
                    self.fonts.draw(.regular, "Balance", ax + 36, ay + (rec.height - 13) * 0.5, 13, C.muted);
                    const bw = self.fonts.measure(.regular, "Balance ", 13).x;
                    self.fonts.draw(.semibold, w.value, ax + 36 + bw, ay + (rec.height - 13) * 0.5, 13, C.ink);
                },
                .icon_circle => {
                    const r = roundness(rec, 18);
                    if (w.icon != .refresh) {
                        rl.drawRectangleRounded(rec, r, 10, if (hovered) C.hover_bg else C.white);
                    } else if (hovered) {
                        rl.drawRectangleRounded(rec, r, 10, C.hover_bg);
                    }
                    drawIcon(w.icon, ax + rec.width * 0.5, ay + rec.height * 0.5, C.ink_soft);
                },
                .profile_badge => {
                    rl.drawCircle(@intFromFloat(ax + 18), @intFromFloat(ay + 18), 18, C.lime);
                    const dw = self.fonts.measure(.semibold, "DW", 13).x;
                    self.fonts.draw(.semibold, "DW", ax + 18 - dw * 0.5, ay + 11.5, 13, C.ink);
                    self.fonts.draw(.semibold, w.label, ax + 44, ay + 3, 13, C.ink);
                    self.fonts.draw(.regular, w.sublabel, ax + 44, ay + 19, 11.5, C.muted);
                },
                .page_title => {
                    self.fonts.draw(.light, w.label, ax, ay, 42, C.ink);
                },
                .subtitle_text => {
                    self.fonts.draw(.regular, w.label, ax, ay + 2, 13.5, C.muted);
                },
                .channel_note => {
                    self.fonts.draw(.regular, w.label, ax, ay + 2, 12.5, C.muted);
                },
                .pill_button => {
                    const r = roundness(rec, 20);
                    const bg = if (w.lime_active)
                        C.lime
                    else if (w.dark_btn)
                        (if (hovered) C.ink_soft else C.ink)
                    else if (hovered)
                        C.hover_bg
                    else
                        C.white;
                    const fg = if (w.dark_btn) C.white else C.ink;
                    rl.drawRectangleRounded(rec, r, 10, bg);

                    const tw = self.fonts.measure(.medium, w.label, 13.5).x;
                    if (w.icon != .none) {
                        const total_w = 18 + tw;
                        const sx = ax + (rec.width - total_w) * 0.5;
                        drawIcon(w.icon, sx + 6, ay + rec.height * 0.5, fg);
                        self.fonts.draw(.medium, w.label, sx + 18, ay + (rec.height - 13.5) * 0.5, 13.5, fg);
                    } else {
                        self.fonts.draw(.medium, w.label, ax + (rec.width - tw) * 0.5, ay + (rec.height - 13.5) * 0.5, 13.5, fg);
                    }
                },
                .kpi_card => {
                    const r = roundness(rec, 18);
                    rl.drawRectangleRounded(.{ .x = rec.x, .y = rec.y + 2, .width = rec.width, .height = rec.height }, r, 10, C.shadow);
                    rl.drawRectangleRounded(rec, r, 10, C.white);

                    // Top row: metric name + sparkline
                    self.fonts.draw(.regular, w.label, ax + 18, ay + 16, 12.5, C.muted);
                    drawSparkline(ax + rec.width - 66, ay + 15, 46, 15, &spark_data[w.index]);

                    // Middle: large crisp numeral + superscript unit
                    if (std.mem.eql(u8, w.unit, "$")) {
                        self.fonts.draw(.regular, "$", ax + 18, ay + 48, 17, C.ink);
                        self.fonts.draw(.light, w.value, ax + 30, ay + 44, 34, C.ink);
                    } else {
                        self.fonts.draw(.light, w.value, ax + 18, ay + 44, 34, C.ink);
                        if (w.unit.len > 0) {
                            const vw = self.fonts.measure(.light, w.value, 34).x;
                            self.fonts.draw(.medium, w.unit, ax + 21 + vw, ay + 48, 15, C.ink);
                        }
                    }

                    // Bottom: delta pill (vector arrow + percent) + caption
                    const dw = self.fonts.measure(.semibold, w.delta, 11).x;
                    const pill_w = dw + 24;
                    const is_stacked = w.index == 3; // "Seen rate" puts caption underneath like mockup
                    const pill_y = if (is_stacked) ay + 84 else ay + 96;
                    const pill_rec = rl.Rectangle{ .x = ax + 18, .y = pill_y, .width = pill_w, .height = 20 };
                    const pill_fg = if (w.delta_positive) C.ink else C.white;
                    rl.drawRectangleRounded(pill_rec, 0.45, 6, if (w.delta_positive) C.lime else C.ink);

                    // Crisp vector up/down arrow inside delta badge
                    const arrow_x = ax + 26;
                    const arrow_cy = pill_y + 10;
                    rl.drawLineEx(.{ .x = arrow_x, .y = arrow_cy - 3.5 }, .{ .x = arrow_x, .y = arrow_cy + 3.5 }, 1.4, pill_fg);
                    if (w.delta_up) {
                        rl.drawLineEx(.{ .x = arrow_x - 2.8, .y = arrow_cy - 0.8 }, .{ .x = arrow_x, .y = arrow_cy - 3.6 }, 1.4, pill_fg);
                        rl.drawLineEx(.{ .x = arrow_x + 2.8, .y = arrow_cy - 0.8 }, .{ .x = arrow_x, .y = arrow_cy - 3.6 }, 1.4, pill_fg);
                    } else {
                        rl.drawLineEx(.{ .x = arrow_x - 2.8, .y = arrow_cy + 0.8 }, .{ .x = arrow_x, .y = arrow_cy + 3.6 }, 1.4, pill_fg);
                        rl.drawLineEx(.{ .x = arrow_x + 2.8, .y = arrow_cy + 0.8 }, .{ .x = arrow_x, .y = arrow_cy + 3.6 }, 1.4, pill_fg);
                    }
                    self.fonts.draw(.semibold, w.delta, ax + 34, pill_y + 4, 11, pill_fg);

                    if (is_stacked) {
                        self.fonts.draw(.regular, w.sublabel, ax + 18, ay + 109, 11.5, C.muted);
                    } else {
                        self.fonts.draw(.regular, w.sublabel, ax + 24 + pill_w, pill_y + 4, 11.5, C.muted);
                    }
                },
                .traffic_card => {
                    const r = roundness(rec, 20);
                    rl.drawRectangleRounded(.{ .x = rec.x, .y = rec.y + 2, .width = rec.width, .height = rec.height }, r, 10, C.shadow);
                    rl.drawRectangleRounded(rec, r, 10, C.white);
                    self.fonts.draw(.semibold, w.label, ax + 22, ay + 20, 15.5, C.ink);
                    self.fonts.draw(.regular, w.sublabel, ax + 22, ay + 41, 12.5, C.muted);
                },
                .traffic_info_strip => {
                    const r = roundness(rec, 10);
                    rl.drawRectangleRounded(rec, r, 8, C.soft_strip);
                    var cx = ax + 14;
                    const ty = ay + 10.5;
                    self.fonts.draw(.semibold, w.label, cx, ty, 12.5, C.ink);
                    cx += self.fonts.measure(.semibold, w.label, 12.5).x + 18;

                    // Delivered legend
                    rl.drawRectangleRounded(.{ .x = cx, .y = ay + 13, .width = 10, .height = 10 }, 0.25, 4, C.bar_fill);
                    rl.drawRectangleRoundedLinesEx(.{ .x = cx, .y = ay + 13, .width = 10, .height = 10 }, 0.25, 4, 1.0, C.bar_stroke);
                    cx += 16;
                    self.fonts.draw(.regular, "Delivered ", cx, ty, 12.5, C.muted);
                    cx += self.fonts.measure(.regular, "Delivered ", 12.5).x;
                    self.fonts.draw(.semibold, w.value, cx, ty, 12.5, C.ink);
                    cx += self.fonts.measure(.semibold, w.value, 12.5).x + 18;

                    // Failed legend
                    rl.drawRectangleRounded(.{ .x = cx, .y = ay + 13, .width = 10, .height = 10 }, 0.25, 4, C.ink);
                    cx += 16;
                    self.fonts.draw(.regular, "Failed or pending ", cx, ty, 12.5, C.muted);
                    cx += self.fonts.measure(.regular, "Failed or pending ", 12.5).x;
                    self.fonts.draw(.semibold, w.unit, cx, ty, 12.5, C.ink);

                    // Right hint
                    const hint = "Hover or use arrow keys";
                    const hw = self.fonts.measure(.regular, hint, 12).x;
                    self.fonts.draw(.regular, hint, ax + rec.width - hw - 14, ty, 12, C.muted);
                },
                .bar_chart => {
                    self.chart_rect = rec;
                    const plot_x = ax + 56;
                    const plot_w = @max(60.0, rec.width - 66);
                    const plot_y = ay + 10;
                    const plot_h = @max(60.0, rec.height - 36);
                    const base_y = plot_y + plot_h;

                    const max_val: f32 = if (self.failed_only) 10000.0 * channel_scales[self.active_channel] else 150000.0 * channel_scales[self.active_channel];

                    // Y-axis gridlines & labels
                    const y_fracs = [3]f32{ 0.0, 0.5, 1.0 };
                    for (y_fracs, 0..) |frac, gi| {
                        const gy = plot_y + frac * plot_h;
                        rl.drawLineEx(.{ .x = plot_x, .y = gy }, .{ .x = plot_x + plot_w, .y = gy }, 1.0, C.grid_line);
                        var lbuf: [24]u8 = undefined;
                        const v: u64 = if (gi == 2) 0 else @intFromFloat(@round(max_val * (1.0 - frac)));
                        const lbl = fmtComma(&lbuf, v);
                        const lw = self.fonts.measure(.regular, lbl, 11).x;
                        self.fonts.draw(.regular, lbl, plot_x - lw - 10, gy - 6, 11, C.faint);
                    }

                    // 30 vertical bars
                    const slot_w = plot_w / @as(f32, base_days.len);
                    const bar_w = @max(5.0, slot_w * 0.56);

                    for (0..base_days.len) |idx| {
                        const day = self.scaledDay(idx);
                        const bx = plot_x + @as(f32, @floatFromInt(idx)) * slot_w + (slot_w - bar_w) * 0.5;
                        const is_sel = idx == self.selected_day;

                        if (self.failed_only) {
                            const h_f = @min(plot_h, (@as(f32, @floatFromInt(day.failed)) / @max(1.0, max_val)) * plot_h);
                            const by = base_y - h_f;
                            const brec = rl.Rectangle{ .x = bx, .y = by, .width = bar_w, .height = h_f };
                            rl.drawRectangleRounded(brec, 0.25, 4, if (is_sel) C.lime else C.ink);
                            if (is_sel) rl.drawRectangleRoundedLinesEx(brec, 0.25, 4, 1.2, C.ink);
                        } else {
                            const total = @as(f32, @floatFromInt(day.delivered + day.failed));
                            const total_h = @min(plot_h, (total / @max(1.0, max_val)) * plot_h);
                            const fail_h = @max(4.0, (@as(f32, @floatFromInt(day.failed)) / @max(1.0, max_val)) * plot_h);
                            const del_h = @max(0.0, total_h - fail_h);

                            const del_y = base_y - del_h;
                            const del_rec = rl.Rectangle{ .x = bx, .y = del_y, .width = bar_w, .height = del_h };

                            // Bar body (solid lime when selected, subtle striped neutral otherwise)
                            rl.drawRectangleRec(del_rec, if (is_sel) C.lime else C.bar_fill);
                            if (!is_sel and bar_w >= 6) {
                                // Crisp vertical stripe texture inside bar matching the reference
                                rl.drawLineEx(.{ .x = bx + bar_w * 0.33, .y = del_y + 1 }, .{ .x = bx + bar_w * 0.33, .y = base_y - 1 }, 1.0, C.bar_stripe);
                                rl.drawLineEx(.{ .x = bx + bar_w * 0.67, .y = del_y + 1 }, .{ .x = bx + bar_w * 0.67, .y = base_y - 1 }, 1.0, C.bar_stripe);
                            }
                            rl.drawRectangleLinesEx(del_rec, 1.0, if (is_sel) C.ink else C.bar_stroke);

                            // Solid black cap on top for failed/pending portion
                            const cap_rec = rl.Rectangle{ .x = bx, .y = del_y - fail_h, .width = bar_w, .height = fail_h + 1 };
                            rl.drawRectangleRounded(cap_rec, 0.3, 4, C.ink);
                        }

                        // X-axis date ticks (every 5th + latest Nov 19)
                        if (idx % 5 == 0 or idx == 29) {
                            const dw = self.fonts.measure(if (is_sel) .semibold else .regular, day.date, 11).x;
                            self.fonts.draw(
                                if (is_sel) .semibold else .regular,
                                day.date,
                                bx + bar_w * 0.5 - dw * 0.5,
                                base_y + 8,
                                11,
                                if (is_sel) C.ink else C.faint,
                            );
                        }
                    }
                },
                .runway_card => {
                    const r = roundness(rec, 20);
                    rl.drawRectangleRounded(.{ .x = rec.x, .y = rec.y + 2, .width = rec.width, .height = rec.height }, r, 10, C.shadow);
                    rl.drawRectangleRounded(rec, r, 10, C.lime);

                    self.fonts.draw(.semibold, w.label, ax + 22, ay + 20, 15.5, C.ink);
                    self.fonts.draw(.regular, w.sublabel, ax + 22, ay + 41, 12, C.ink_soft);

                    // Hero balance figure: $ 11,840 .22
                    self.fonts.draw(.regular, "$", ax + 22, ay + 74, 21, C.ink);
                    self.fonts.draw(.light, w.value, ax + 36, ay + 66, 46, C.ink);
                    const vw = self.fonts.measure(.light, w.value, 46).x;
                    self.fonts.draw(.regular, w.unit, ax + 38 + vw, ay + 74, 20, C.ink);

                    // Runway subtitle
                    self.fonts.draw(.medium, w.delta, ax + 22, ay + 120, 13, C.ink);
                },
                .runway_ruler => {
                    const ticks: usize = 30;
                    const step = rec.width / @as(f32, ticks - 1);
                    const base_y = ay + 28;
                    const active_ticks = w.index;

                    // Small square marker above boundary day
                    const marker_x = ax + @as(f32, @floatFromInt(@min(active_ticks, ticks - 1))) * step;
                    rl.drawRectangleRoundedLinesEx(.{ .x = marker_x - 4, .y = ay + 2, .width = 8, .height = 8 }, 0.25, 4, 1.5, C.ink);

                    for (0..ticks) |ti| {
                        const tx = ax + @as(f32, @floatFromInt(ti)) * step;
                        const major = ti % 5 == 0 or ti == active_ticks;
                        const th: f32 = if (ti == 0) 14 else if (major) 11 else 6;
                        const col = if (ti <= active_ticks) C.ink else C.lime_tick_muted;
                        const thick: f32 = if (ti == 0) 2.6 else 1.4;
                        rl.drawLineEx(.{ .x = tx, .y = base_y - th }, .{ .x = tx, .y = base_y }, thick, col);
                    }
                    self.fonts.draw(.regular, "Today", ax, base_y + 8, 11.5, C.ink_soft);
                    self.fonts.draw(.semibold, "Runs out Nov 30, month end", ax + 46, base_y + 8, 11.5, C.ink);
                },
                .runway_progress => {
                    self.fonts.draw(.regular, "Spent this month", ax, ay + 2, 12.5, C.ink_soft);
                    const sw = self.fonts.measure(.semibold, "$20,523", 12.5).x;
                    self.fonts.draw(.semibold, "$20,523", ax + rec.width - sw, ay + 2, 12.5, C.ink);

                    const bar_rec = rl.Rectangle{ .x = ax, .y = ay + 22, .width = rec.width, .height = 6 };
                    rl.drawRectangleRounded(bar_rec, 1.0, 6, C.lime_track);
                    rl.drawRectangleRounded(.{ .x = ax, .y = ay + 22, .width = rec.width * w.progress, .height = 6 }, 1.0, 6, C.ink);

                    self.fonts.draw(.regular, "Estimated by Nov 30", ax, ay + 34, 12.5, C.ink_soft);
                    const ew = self.fonts.measure(.semibold, "$32,577", 12.5).x;
                    self.fonts.draw(.semibold, "$32,577", ax + rec.width - ew, ay + 34, 12.5, C.ink);
                },
                .runway_notice => {
                    const r = roundness(rec, 16);
                    rl.drawRectangleRounded(rec, r, 8, C.lime_soft);
                    drawIcon(.info, ax + 16, ay + rec.height * 0.5, C.ink_soft);
                    self.fonts.draw(.medium, w.label, ax + 30, ay + (rec.height - 12) * 0.5, 11.8, C.ink);
                },
                .bottom_card => {
                    const r = roundness(rec, 20);
                    rl.drawRectangleRounded(.{ .x = rec.x, .y = rec.y + 2, .width = rec.width, .height = rec.height }, r, 10, C.shadow);
                    rl.drawRectangleRounded(rec, r, 10, C.white);
                    self.fonts.draw(.semibold, w.label, ax + 22, ay + 20, 15.5, C.ink);
                },
                .attention_row => {
                    const r = roundness(rec, 12);
                    rl.drawRectangleRounded(rec, r, 8, C.soft_strip);
                    self.fonts.draw(.medium, w.label, ax + 14, ay + 7, 12.5, C.ink);
                    self.fonts.draw(.regular, w.sublabel, ax + 14, ay + 24, 11.5, C.muted);
                    const pw = self.fonts.measure(.semibold, w.value, 11).x + 16;
                    const prec = rl.Rectangle{ .x = ax + rec.width - pw - 10, .y = ay + 11, .width = pw, .height = 22 };
                    rl.drawRectangleRounded(prec, 0.5, 6, if (w.lime_active) C.lime else C.white);
                    self.fonts.draw(.semibold, w.value, prec.x + 8, prec.y + 5, 11, C.ink);
                },
                .health_row => {
                    self.fonts.draw(.medium, w.label, ax, ay + 5, 12.5, C.ink);
                    const vw = self.fonts.measure(.semibold, w.value, 12.5).x;
                    self.fonts.draw(.semibold, w.value, ax + rec.width - vw, ay + 5, 12.5, C.ink);
                    const track_x = ax + 92;
                    const track_w = @max(40.0, rec.width - 92 - vw - 14);
                    rl.drawRectangleRounded(.{ .x = track_x, .y = ay + 9, .width = track_w, .height = 7 }, 1.0, 6, C.soft_strip);
                    rl.drawRectangleRounded(.{ .x = track_x, .y = ay + 9, .width = track_w * w.progress, .height = 7 }, 1.0, 6, C.ink);
                },
                .modal_backdrop => {
                    rl.drawRectangleRec(rec, C.overlay_dim);
                },
                .modal_dialog => {
                    const r = roundness(rec, 22);
                    rl.drawRectangleRounded(.{ .x = rec.x, .y = rec.y + 8, .width = rec.width, .height = rec.height }, r, 12, .{ .r = 0, .g = 0, .b = 0, .a = 45 });
                    rl.drawRectangleRounded(rec, r, 12, C.white);
                    rl.drawCircle(@intFromFloat(ax + 38), @intFromFloat(ay + 38), 16, C.lime);
                    drawIcon(.broadcast, ax + 38, ay + 38, C.ink);
                    self.fonts.draw(.semibold, w.label, ax + 64, ay + 28, 20, C.ink);
                    self.fonts.draw(.regular, "Schedule a multi-channel campaign across SMS, WhatsApp,", ax + 24, ay + 74, 13.5, C.muted);
                    self.fonts.draw(.regular, "and RCS. Positioned by zafi position: .absolute hoisting.", ax + 24, ay + 94, 13.5, C.muted);

                    const pill = rl.Rectangle{ .x = ax + 24, .y = ay + 124, .width = rec.width - 48, .height = 34 };
                    rl.drawRectangleRounded(pill, 0.35, 8, C.soft_strip);
                    self.fonts.draw(.medium, "Audience: Lumen Retail Group  \xC2\xB7  Est. 118,652 recipients", ax + 38, ay + 134, 12.5, C.ink_soft);
                },
            }
        }

        // Paint in-flow children
        for (try self.tree.children(id)) |child| {
            if (self.tree.is_out_of_flow(child)) continue;
            try self.paintNode(child, ax, ay - sy, child_clip);
        }

        if (scissored) {
            rl.endScissorMode();
        }

        // Paint hoisted out-of-flow overlays on top
        const hoisted = try self.tree.hoisted_child_count(id);
        for (0..hoisted) |i| {
            const oof = try self.tree.get_hoisted_child_id(id, i);
            try self.paintNode(oof, ax, ay, clip);
        }
    }
};

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa.deinit() == .ok);

    rl.setTraceLogLevel(.warning);
    rl.setConfigFlags(.{
        .window_resizable = true,
        .window_highdpi = true,
        .msaa_4x_hint = true,
        .vsync_hint = true,
    });
    rl.initWindow(1360, 860, "Multiplex — zafi + raylib-zig");
    defer rl.closeWindow();
    rl.setTargetFPS(60);

    var app = App.init(gpa.allocator());
    defer app.deinit();
    g_fonts = &app.fonts;

    while (!rl.windowShouldClose()) {
        const w = rl.getScreenWidth();
        const h = rl.getScreenHeight();
        if (w != app.last_w or h != app.last_h) {
            app.last_w = w;
            app.last_h = h;
            app.dirty = true;
        }
        if (app.dirty) {
            try app.rebuildAndLayout(w, h);
        }

        try app.handleInput(rl.getMousePosition());
        if (app.dirty) {
            try app.rebuildAndLayout(w, h);
        }

        rl.beginDrawing();
        defer rl.endDrawing();

        const full = ClipRect{ .x = 0, .y = 0, .w = @floatFromInt(w), .h = @floatFromInt(h) };
        try app.paintNode(app.root_id, 0, 0, full);
    }
}
