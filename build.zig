const std = @import("std");

/// ziPUI build graph.
///
/// The package exposes one public module, `zipui`, plus a runnable example.
/// There are no third-party dependencies: the only libraries linked are the
/// host's own C runtime (via Zig's std.Io implementation) when needed.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Public library module. Consumers import this as `@import("zipui")`.
    const zipui = b.addModule("zipui", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
    });
    // The Win32 backend calls USER32/GDI32 directly (Zig links kernel32).
    if (target.result.os.tag == .windows) {
        zipui.linkSystemLibrary("user32", .{});
        zipui.linkSystemLibrary("gdi32", .{});
    }

    // Phase 1 demo executable.
    const example = b.addExecutable(.{
        .name = "example_basic",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/basic.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zipui", .module = zipui },
            },
        }),
    });
    b.installArtifact(example);

    const run_cmd = b.addRunArtifact(example);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the Phase 1 example");
    run_step.dependOn(&run_cmd.step);

    // Style-gallery demo: a richer UI built with the same public API.
    const gallery = b.addExecutable(.{
        .name = "example_gallery",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/gallery.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zipui", .module = zipui },
            },
        }),
    });
    b.installArtifact(gallery);

    const run_gallery_cmd = b.addRunArtifact(gallery);
    run_gallery_cmd.step.dependOn(b.getInstallStep());
    run_gallery_cmd.addPassthruArgs();
    const run_gallery_step = b.step("run-gallery", "Run the style gallery");
    run_gallery_step.dependOn(&run_gallery_cmd.step);

    // Calculator demo: a complete little app with an evaluator and tests.
    const calculator = b.addExecutable(.{
        .name = "example_calculator",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/calculator.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zipui", .module = zipui },
            },
        }),
    });
    b.installArtifact(calculator);

    const run_calc_cmd = b.addRunArtifact(calculator);
    run_calc_cmd.step.dependOn(b.getInstallStep());
    run_calc_cmd.addPassthruArgs();
    const run_calc_step = b.step("run-calc", "Run the calculator");
    run_calc_step.dependOn(&run_calc_cmd.step);

    // Dogfood product app: process manager with popups, modal and split pane.
    const procs = b.addExecutable(.{
        .name = "example_procs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/process_manager.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zipui", .module = zipui },
            },
        }),
    });
    b.installArtifact(procs);
    const run_procs_cmd = b.addRunArtifact(procs);
    run_procs_cmd.step.dependOn(b.getInstallStep());
    run_procs_cmd.addPassthruArgs();
    const run_procs_step = b.step("run-procs", "Run the process manager dogfood app");
    run_procs_step.dependOn(&run_procs_cmd.step);

    // Email client demo: three panes, search, compose modal, 1280x900.
    const email = b.addExecutable(.{
        .name = "example_email",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/email.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zipui", .module = zipui },
            },
        }),
    });
    b.installArtifact(email);
    const run_email_cmd = b.addRunArtifact(email);
    run_email_cmd.step.dependOn(b.getInstallStep());
    run_email_cmd.addPassthruArgs();
    const run_email_step = b.step("run-mail", "Run the email client demo");
    run_email_step.dependOn(&run_email_cmd.step);

    // Stress-test torture app + headless harness.
    const stress = b.addExecutable(.{
        .name = "example_stress",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/stress.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zipui", .module = zipui },
            },
        }),
    });
    b.installArtifact(stress);
    const run_stress_cmd = b.addRunArtifact(stress);
    run_stress_cmd.step.dependOn(b.getInstallStep());
    run_stress_cmd.addPassthruArgs();
    const run_stress_step = b.step("run-stress", "Run the stress-test app");
    run_stress_step.dependOn(&run_stress_cmd.step);

    const calc_tests = b.addTest(.{ .root_module = calculator.root_module });
    const run_calc_tests = b.addRunArtifact(calc_tests);

    // Rasterizer microbenchmarks: `zig build bench -Doptimize=ReleaseFast`.
    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zipui", .module = zipui },
            },
        }),
    });
    const run_bench = b.addRunArtifact(bench);
    const bench_step = b.step("bench", "Run CPU rasterizer benchmarks");
    bench_step.dependOn(&run_bench.step);

    // Benchmark dashboard drawn with the framework itself.
    const bench_charts = b.addExecutable(.{
        .name = "bench_charts",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/charts.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zipui", .module = zipui },
            },
        }),
    });
    b.installArtifact(bench_charts);
    const run_bench_charts = b.addRunArtifact(bench_charts);
    run_bench_charts.step.dependOn(b.getInstallStep());
    const bench_charts_step = b.step("run-bench-charts", "Render the benchmark charts");
    bench_charts_step.dependOn(&run_bench_charts.step);

    // Stress-test dashboard.
    const stress_charts = b.addExecutable(.{
        .name = "stress_charts",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/stress_charts.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zipui", .module = zipui },
            },
        }),
    });
    b.installArtifact(stress_charts);
    const run_stress_charts = b.addRunArtifact(stress_charts);
    run_stress_charts.step.dependOn(b.getInstallStep());
    const stress_charts_step = b.step("run-stress-charts", "Render the stress-test charts");
    stress_charts_step.dependOn(&run_stress_charts.step);

    // `zig build test` runs every `test` block in the library.
    const unit_tests = b.addTest(.{ .root_module = zipui });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run library and example unit tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_calc_tests.step);
}
