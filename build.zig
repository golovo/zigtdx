const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // 公共库模块：Zig 程序通过 `const tdx = @import("zigtdx");` 使用。
    const lib = b.addModule("zigtdx", .{
        .root_source_file = b.path("src/zigtdx.zig"),
        .target = target,
        .optimize = optimize,
    });

    // 静态库归档（便于 C/其他语言消费者链接）。
    const lib_step = b.addLibrary(.{
        .name = "zigtdx",
        .root_module = lib,
        .linkage = .static,
    });
    b.installArtifact(lib_step);

    // 测试。
    const main_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zigtdx.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_main_tests = b.addRunArtifact(main_tests);
    const test_step = b.step("test", "Run library unit tests");
    test_step.dependOn(&run_main_tests.step);

    // 示例 CLI / 冒烟工具。
    const cli = b.addExecutable(.{
        .name = "zigtdx-cli",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigtdx", .module = lib }},
        }),
    });
    b.installArtifact(cli);
    const run_cli = b.addRunArtifact(cli);
    const cli_step = b.step("cli", "Build and run the example CLI");
    cli_step.dependOn(&run_cli.step);
}
