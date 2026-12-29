const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("zig_ctx", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // `-Dtarget=<foreign>` compiles the tests and runs them only when the host
    // can execute them (natively, or with -fqemu / -fwine / -fdarling).
    const test_step = b.step("test", "Run library and example tests");
    const mod_tests = b.addTest(.{ .root_module = mod });
    addTestRun(b, test_step, mod_tests);

    // The README example is compiled and tested so it cannot drift from the API.
    const example_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("examples/request.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zig_ctx", .module = mod }},
    }) });
    addTestRun(b, test_step, example_tests);

    const docs_obj = b.addObject(.{ .name = "zig_ctx", .root_module = mod });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_obj.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Generate API documentation into zig-out/docs").dependOn(&install_docs.step);

    // Root-only, so packages that depend on zig_ctx never fetch the linter.
    if (b.isRoot()) addLintStep(b);
}

fn addLintStep(b: *std.Build) void {
    const step = b.step("lint", "Check for uses of deprecated APIs");
    const zlinter = b.lazyImport(@This(), "zlinter") orelse return;
    var linter = zlinter.builder(b, .{});
    linter.addPaths(.{
        .include_dirs = &.{ b.path("src"), b.path("examples") },
        .include_files = &.{b.path("build.zig")},
    });
    linter.addRule(.{ .builtin = .no_deprecated }, .{ .severity = .@"error" });
    step.dependOn(linter.build());
}

fn addTestRun(b: *std.Build, step: *std.Build.Step, tests: *std.Build.Step.Compile) void {
    const run = b.addRunArtifact(tests);
    run.skip_foreign_checks = true;
    step.dependOn(&run.step);
}
