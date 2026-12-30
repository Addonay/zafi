# zafi

A CSS box layout engine for Zig: flexbox, grid, grid lanes (masonry), block layout with floats,
absolute positioning, RTL, baselines, intrinsic (content) sizing and scrollable
overflow. No dependencies.

zafi began as a behavior-exact port of [Taffy](https://github.com/DioxusLabs/taffy)
and is verified against Taffy's generated layout fixture corpus. It keeps Taffy's
layout behavior and exposes it through a Zig API: explicit allocators, a
generational node handle, and layout algorithms that are generic over your own
tree type.

## Status

| | |
| --- | --- |
| Layout behavior | Passes all 7,360 generated layout fixtures at Taffy `6552ae5` (v0.17.0 plus three commits) |
| Zig | 0.17.0 or newer |
| Dependencies | none (optional `serde.zig` for Taffy-compatible JSON) |
| CSS value parsing | Same results as Taffy's `parse` feature on a 18,803-case differential corpus |
| Robustness | Randomized trees with hostile styles (NaN, infinities, huge spans) never crash, and incremental relayout matches a fresh layout |

## Performance

Measured against Taffy at `6552ae5` (v0.17.0 plus three commits) on a Ryzen 5
5625U. Zig 0.17.1 used ReleaseFast, and Rust 1.100 used `opt-level=3` with LTO.
Both targeted the native CPU, used the system allocator, and measured peak live
bytes. Timings are the best of 60 interleaved runs on one logical CPU. Ratios
are zafi / Taffy. Lower is better.

| scenario | time | memory |
| --- | --- | --- |
| rebuild a 1000-item flex row every frame | **0.86x** | **0.80x** |
| relayout a 50x50 auto grid after restyling one cell | **0.63x** | **0.69x** |
| flex row, 1000 items | **0.81x** | **0.80x** |
| wrapping flex, 500 items | **0.85x** | **0.98x** |
| 50-deep nested blocks | **0.74x** | **0.33x** |
| block layout avoiding floats, 128 independent sections | **0.86x** | **0.46x** |
| nested flex > grid > block | **0.79x** | **0.90x** |
| 50x50 fixed grid, fresh tree | **0.70x** | **0.69x** |
| grid lanes, 1000 items in 6 flexible tracks | **0.83x** | **0.79x** |
| grid lanes, 1000 items with spans and dense packing | **0.85x** | **0.86x** |
| grid lanes, 1000 items in 6 intrinsic tracks | **0.75x** | **0.88x** |
| create a 10,000-node tree | **0.25x** | **0.46x** |
| **geometric mean** | **0.71x** | **0.69x** |

Things zafi's built-in tree does that `TaffyTree` does not, so there is no
ratio to give (same machine and method):

| scenario | time | peak memory |
| --- | --- | --- |
| flex row, 1000 items, every width a `calc()` resolved by the tree | 288 µs (251 µs with plain lengths) | 1.31 MB |
| flex row, 1000 items, tree and layout scratch in a caller-owned arena | 278 µs, 1 backing allocation | 1.96 MB |
| `mark_all_dirty`, then full relayout of a 50x50 auto grid | 672 µs | 4.47 MB |

A node takes 880 bytes (Taffy: about 1.3 KB): grid-only style properties
and rarely used per-node data are stored out of line, only for the nodes
that use them.

From the `dev` branch, run `bash tools/fetch-reference.sh`, then run the
comparison from `tools/`. Choose a CPU number available on your machine.

```sh
RUSTFLAGS='-C target-cpu=native' zig build bench-compare -- --repeat 24 --cpu 8
```

## Install

```sh
zig fetch --save=zafi git+https://github.com/Addonay/zafi
```

```zig
// build.zig
const zafi = b.dependency("zafi", .{ .target = target, .optimize = optimize });
exe_mod.addImport("zafi", zafi.module("zafi"));
```

## Example

```zig
const std = @import("std");
const zafi = @import("zafi");

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();

    var tree = zafi.Tree.init(gpa.allocator());
    defer tree.deinit();

    const child = try tree.new_leaf(.{ .size = .{
        .width = zafi.Dimension.length(60),
        .height = zafi.Dimension.length(10),
    } });
    const root = try tree.new_with_children(.{
        .display = .flex,
        .size = .{ .width = zafi.Dimension.length(400), .height = zafi.Dimension.auto },
    }, &.{child});

    try tree.compute_layout(root, .{ .width = .{ .definite = 400 }, .height = .max_content });

    const layout = try tree.layout_of(child);
    std.debug.print("child at ({d}, {d}) size {d}x{d}\n", .{
        layout.location.x, layout.location.y, layout.size.width, layout.size.height,
    });
}
```

Text and other content are measured by the host: pass a measure function to
`compute_layout_with_measure` and attach per-node context with the tree's
context APIs. See `examples/` for full ports of every Taffy example (flexbox,
grid holy grail, nested layouts, text/image measurement, custom `LayoutTree`
implementations, and stateful text-layout integration), runnable via:

```sh
zig build examples                             # build and run all zero-dep examples
zig build example-grid_holy_grail              # run a single layout example
zig build example-tui                          # run the interactive Terminal UI example
zig build example-gui -Dgui=true               # run the Multiplex raylib-zig GUI example (lazy dep)
```

### Using your own tree

The algorithms (`compute_flexbox_layout`, `compute_grid_layout`,
`compute_block_layout`, …) are generic over a `LayoutTree` interface, so a
host with its own node storage — a retained UI tree, an ECS — can run layout
directly on it instead of mirroring nodes into `zafi.Tree`.

### Custom style types

A custom tree does not have to store `zafi.Style` either: `get_style` may
return a pointer to the host's own style type. (This is the counterpart of
Taffy's style traits, `CoreStyle`, `FlexboxContainerStyle` and friends.) The
algorithms read every property as `style.get(.name)`, and for a host type that
resolves at compile time to the first of:

1. a method `pub fn name(self: *const MyStyle) T`, to compute the property from
   your own representation;
2. a field `name: T` of the same type as `zafi.Style.name`;
3. zafi's default for that property.

So you declare only the properties you support, and the rest cost nothing.

```zig
const MyStyle = struct {
    // Your own representation, exposed through methods.
    kind: enum { row, column, grid } = .row,
    pad_px: f32 = 0,
    // zafi's own types, read directly.
    size: zafi.Size(zafi.Dimension) = .{ .width = .auto, .height = .auto },
    flex_grow: f32 = 0,

    pub fn display(self: *const MyStyle) zafi.Display {
        return if (self.kind == .grid) .grid else .flex;
    }
    pub fn flex_direction(self: *const MyStyle) zafi.FlexDirection {
        return if (self.kind == .column) .column else .row;
    }
    pub fn padding(self: *const MyStyle) zafi.Rect(zafi.LengthPercentage) {
        const p: zafi.LengthPercentage = .length(self.pad_px);
        return .{ .left = p, .right = p, .top = p, .bottom = p };
    }
    // Everything else (margins, gaps, alignment, ...) reads as zafi's default.
};

// In your tree:
pub fn get_style(self: *const MyTree, id: zafi.NodeId) *const MyStyle { ... }
```

Derived queries (`is_block`, `is_replaced`, `is_compressible_replaced`,
`box_generation_mode`, ...) can be overridden the same way, with a method of
that name. A field with the right name but the wrong type is a compile error
that names the expected type. With `zafi.Style` itself, `get` is a plain field
load, so the built-in `Tree` pays nothing for this.

The `MeasureFunc` callback receives a `*const zafi.Style`, so a host with its
own style type measures content through the size callback of
`zafi.compute_leaf_layout` (from its `compute_leaf_layout` hook) instead.

## Grid lanes (masonry)

`display: grid-lanes` ([css-grid-3](https://drafts.csswg.org/css-grid-3/)) stacks
items into the columns (or rows) of a grid. It supports everything Taffy's
`grid_lanes` feature does: spanning and line-placed items, dense packing,
intrinsic and `auto-fill`/`auto-fit` tracks, baselines and absolutely positioned
children. It is always available; there is no feature flag.

```zig
const root = try tree.new_with_children(.{
    .display = .grid_lanes,
    .grid_template_columns = &.{ .{ .single = .from_fr(1) }, .{ .single = .from_fr(1) } },
    .gap = .{ .width = .length(8), .height = .length(8) },
    // Optional: `.grid_lanes_direction = .row`, `.fit_tolerance = .length(16)`,
    // `.grid_auto_flow = .row_dense`.
}, items);
```

The used tracks and each item's lanes are in `tree.detailed_layout_info(root)`
(`.grid_lanes`, a `zafi.compute.grid.DetailedGridLanesInfo`).

## `calc()`

`calc()` values are opaque host handles: zafi stores the pointer and asks the
host to evaluate it against the basis that percentages would use.

```zig
const Expr = struct { percent: f32, px: f32 }; // your expression type

fn evalCalc(_: ?*anyopaque, handle: *const anyopaque, basis: f32) f32 {
    const e: *const Expr = @ptrCast(@alignCast(handle));
    return basis * e.percent / 100 + e.px;
}

tree.set_calc_resolver(.{ .func = evalCalc });
const half_plus_ten: Expr = .{ .percent = 50, .px = 10 };
_ = try tree.new_leaf(.{ .size = .{ .width = .calc(&half_plus_ten), .height = .auto } });
```

Custom `LayoutTree` hosts implement `calc(tree, handle, basis) ?f32` instead.
Like Taffy, a calc value with no definite basis is treated as indefinite (e.g.
`auto` for sizes), and with no resolver it evaluates to 0.

## Parsing CSS values

Style values parse from CSS text with the same grammar as Taffy's `parse`
feature (a port of its `cssparser`-based parsers, checked against Taffy on a
18k-case corpus):

```zig
const width = try zafi.Dimension.from_str("fit-content(50%)");
const align = try zafi.AlignItems.from_str("safe center");
const row = try zafi.GridPlacement.from_str("span 2 header"); // names borrow the input

// Track lists allocate; the caller owns the result.
const columns = try zafi.style.grid.GridTemplateComponents.from_str(allocator, "[a] repeat(2, minmax(10px, 1fr)) [b] auto");
defer columns.deinit(allocator);
```

Nothing is allocated behind your back: only the track-list parsers take an
allocator, and an allocation failure is reported as `error.OutOfMemory`.

## JSON (optional)

Taffy-compatible `serde` JSON for `Style` and friends is behind a build option;
the dependency is fetched only when it is enabled:

```zig
const zafi = b.dependency("zafi", .{ .target = target, .optimize = optimize, .serde = true });
```

The wire format matches Taffy's Rust `serde` output.

## Known limitations

- Text, images and other content are measured by the host (see above); there is
  no built-in text shaping, inline formatting or table layout.

## Testing

```sh
zig build test                 # unit tests
zig build test -Dserde=true    # plus JSON wire-format tests
zig build examples             # build and run all examples
```

## License

MIT — see [LICENSE](LICENSE). zafi is a port of Taffy (MIT, Copyright (c) 2018
Visly Inc. and the Taffy Authors).
