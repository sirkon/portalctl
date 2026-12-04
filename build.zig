const std = @import("std");

pub fn build(b: *std.Build) void {
    const zon = @import("build.zig.zon");

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const dap = b.dependency("dap", .{}).module("dap");
    const version: []const u8 = zon.version;

    const exe_options = b.addOptions();
    exe_options.addOption([]const u8, "version", version);

    const exe = b.addExecutable(.{
        .name = "portalctl",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("dap", dap);
    exe.root_module.addOptions("build_options", exe_options);
    b.installArtifact(exe);

    const run_step = b.step("run", "Run portalctl");
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    run_step.dependOn(&run.step);

    const test_options = b.addOptions();
    test_options.addOption([]const u8, "version", version);
    test_options.addOptionPath("portalctl_exe", exe.getEmittedBin());
    test_options.addOptionPathDirectory("testdata_dir", b.path("testdata"));

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    tests.root_module.addImport("dap", dap);
    tests.root_module.addOptions("build_options", test_options);

    const test_step = b.step("test", "Run unit and process tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
