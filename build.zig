const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("zig_ctx", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run library and example tests");
    const mod_tests = b.addTest(.{ .root_module = mod });
    test_step.dependOn(&b.addRunArtifact(mod_tests).step);

    // The README example is compiled and tested so it cannot drift from the API.
    const example_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("examples/request.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zig_ctx", .module = mod }},
    }) });
    test_step.dependOn(&b.addRunArtifact(example_tests).step);

    const docs_obj = b.addObject(.{ .name = "zig_ctx", .root_module = mod });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_obj.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Generate API documentation into zig-out/docs").dependOn(&install_docs.step);
}
