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

    const calc_tests = b.addTest(.{ .root_module = calculator.root_module });
    const run_calc_tests = b.addRunArtifact(calc_tests);

    // `zig build test` runs every `test` block in the library.
    const unit_tests = b.addTest(.{ .root_module = zipui });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run library and example unit tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_calc_tests.step);
}
