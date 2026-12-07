const std = @import("std");

// zafi package build: the library module and its unit tests.
//
// Development tooling (Taffy fixture corpus, differential parity harness,
// benchmarks, API audit) lives on the `dev` branch as a separate package in
// `tools/` that depends on this one; see DEVELOPMENT.md there.
pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Taffy-compatible JSON serde is optional; the dependency is only fetched
    // and compiled when `-Dserde=true`.
    const enable_serde = b.option(bool, "serde", "Enable Taffy-compatible JSON serde support") orelse false;
    const build_options = b.addOptions();
    build_options.addOption(bool, "serde", enable_serde);

    var module_imports: [2]std.Build.Module.Import = undefined;
    var import_count: usize = 0;
    module_imports[import_count] = .{ .name = "zafi_options", .module = build_options.createModule() };
    import_count += 1;
    if (enable_serde) {
        // Propagating `error.LazyDependencyNeeded` lets the build runner fetch
        // the dependency and re-run this script.
        const serde_dep = try b.dependencyLazy("serde", .{});
        module_imports[import_count] = .{ .name = "serde", .module = serde_dep.module("serde") };
        import_count += 1;
    }

    const zafi_mod = b.addModule("zafi", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = module_imports[0..import_count],
    });

    const run_mod_tests = b.addRunArtifact(b.addTest(.{ .root_module = zafi_mod }));

    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&run_mod_tests.step);

    const check_step = b.step("check", "Alias for `test`");
    check_step.dependOn(&run_mod_tests.step);

    const examples = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "basic", .path = "examples/basic.zig" },
        .{ .name = "flexbox_gap", .path = "examples/flexbox_gap.zig" },
        .{ .name = "grid_holy_grail", .path = "examples/grid_holy_grail.zig" },
        .{ .name = "nested", .path = "examples/nested.zig" },
        .{ .name = "measure", .path = "examples/measure.zig" },
        .{ .name = "custom_tree_vec", .path = "examples/custom_tree_vec.zig" },
        .{ .name = "custom_tree_owned_partial", .path = "examples/custom_tree_owned_partial.zig" },
        .{ .name = "custom_tree_owned_unsafe", .path = "examples/custom_tree_owned_unsafe.zig" },
        .{ .name = "parley", .path = "examples/parley.zig" },
    };

    const examples_step = b.step("examples", "Build and run all examples");
    for (examples) |example| {
        const exe = b.addExecutable(.{
            .name = example.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(example.path),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "zafi", .module = zafi_mod }},
            }),
        });
        const run_exe = b.addRunArtifact(exe);
        const step_name = b.fmt("example-{s}", .{example.name});
        const step_desc = b.fmt("Run the `{s}` example", .{example.name});
        const example_step = b.step(step_name, step_desc);
        example_step.dependOn(&run_exe.step);
        examples_step.dependOn(&run_exe.step);
    }

    // Interactive Terminal UI example (`zig build example-tui`).
    // In `zig build examples` (used in CI/release checks) we run `--snapshot`
    // so it renders a single frame and exits cleanly without requiring a TTY.
    const tui_exe = b.addExecutable(.{
        .name = "tui",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/tui.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zafi", .module = zafi_mod }},
        }),
    });
    const run_tui = b.addRunArtifact(tui_exe);
    run_tui.addPassthruArgs();
    const tui_step = b.step("example-tui", "Run the interactive Terminal UI example");
    tui_step.dependOn(&run_tui.step);

    const run_tui_snapshot = b.addRunArtifact(tui_exe);
    run_tui_snapshot.addArg("--snapshot");
    examples_step.dependOn(&run_tui_snapshot.step);

    // Optional graphical dashboard example (`examples/gui.zig`) powered by
    // `raylib_zig`. Kept behind `-Dgui=true` with `.lazy = true` so normal
    // builds and downstream consumers never download raylib.
    const enable_gui = b.option(bool, "gui", "Enable the raylib-zig GUI example (fetches lazy raylib_zig dependency)") orelse false;
    const gui_step = b.step("example-gui", "Run the Multiplex raylib-zig GUI example (pass -Dgui=true)");
    if (enable_gui) {
        const raylib_dep = try b.dependencyLazy("raylib_zig", .{
            .target = target,
            .optimize = optimize,
        });
        if (b.graph.needed_lazy_dependencies.count() != 0) return error.LazyDependencyNeeded;

        const gui_exe = b.addExecutable(.{
            .name = "gui",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/gui.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "zafi", .module = zafi_mod },
                    .{ .name = "raylib", .module = raylib_dep.module("raylib") },
                },
            }),
        });
        gui_exe.root_module.linkLibrary(raylib_dep.artifact("raylib"));
        b.installArtifact(gui_exe);
        const run_gui = b.addRunArtifact(gui_exe);
        gui_step.dependOn(&run_gui.step);
    } else {
        gui_step.dependOn(&b.addFail("Pass -Dgui=true to fetch raylib_zig and run the GUI example: `zig build example-gui -Dgui=true`").step);
    }
}
