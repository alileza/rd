const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const version = b.option(
        []const u8,
        "version",
        "Version that rd -version prints (default: dev)",
    ) orelse "dev";
    const strip = b.option(bool, "strip", "Strip debug info from the binary");
    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Only run tests whose name contains this filter",
    ) orelse &.{};

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    mod.addOptions("build_options", options);

    const exe = b.addExecutable(.{ .name = "rd", .root_module = mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run rd");
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod, .filters = test_filters });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
