//! An editor in a window, over gpuzi. It is a project of its own, as the one of an app would be.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const gpuzi = b.dependency("gpuzi", .{ .target = target, .optimize = optimize });
    const blinky = b.dependency("blinky", .{ .target = target, .optimize = optimize });
    // The module `blinky` has what is stable. The editor and the view are not yet. The process of a
    // language server is the one of the example of the terminal, and its header has them all.
    const header = b.addTranslateC(.{
        .root_source_file = b.path("src/blinky.h"),
        .target = target,
        .optimize = optimize,
    });
    header.addIncludePath(blinky.path("include"));
    header.addIncludePath(blinky.path("examples"));
    const module = header.createModule();
    module.addIncludePath(blinky.path("include"));
    module.addCSourceFile(.{
        .file = blinky.path("examples/terminal_server.c"),
        .flags = &.{ "-std=c11", "-D_GNU_SOURCE" },
    });
    module.linkLibrary(blinky.artifact("blinky"));
    module.linkLibrary(blinky.artifact("blinky_lsp"));
    module.linkLibrary(blinky.artifact("blinky_vim"));
    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "gpuzi", .module = gpuzi.module("gpuzi") },
        .{ .name = "blinky", .module = module },
        .{ .name = "blinky_grammars", .module = blinky.module("blinky_grammars") },
    };
    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    });
    const app = b.addExecutable(.{ .name = "atomis", .root_module = root });
    b.installArtifact(app);

    // The work of Blinky in each frame, without gpuzi.
    const bench_root = b.createModule(.{
        .root_source_file = b.path("src/bench.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    });
    const bench = b.addExecutable(.{ .name = "atomis_bench", .root_module = bench_root });
    const bench_step = b.step("bench", "Build the program that measures each frame");
    bench_step.dependOn(&b.addInstallArtifact(bench, .{}).step);

    // The tests talk with a server that always says the same.
    const server = b.addExecutable(.{ .name = "pretend_server", .root_module = b.createModule(.{
        .target = b.graph.host,
        .link_libc = true,
    }) });
    server.root_module.addCSourceFile(.{
        .file = blinky.path("tests/lsp/pretend_server.c"),
        .flags = &.{ "-std=c11", "-D_GNU_SOURCE" },
    });
    const paths = b.addOptions();
    paths.addOptionPath("pretend_server", server.getEmittedBin());
    paths.addOption(u32, "steps", b.option(u32, "steps", "What the test without a head does") orelse 400);
    paths.addOption(u64, "seed", b.option(u64, "seed", "Another number does other things") orelse 1);
    root.addOptions("test_paths", paths);

    const core = b.addTest(.{ .name = "core", .root_module = b.createModule(.{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    const core_step = b.step("core", "Test what needs no window");
    core_step.dependOn(&b.addRunArtifact(core).step);

    // With the real server. It is a program of another repository, which nothing here builds.
    const server_path = b.option([]const u8, "server", "The program atomis-server for the tests") orelse
        "../atomis-blinky/apps/server-rs/target/debug/atomis-server";
    const real = b.addOptions();
    real.addOption([]const u8, "server", server_path);
    real.addOption([]const u8, "scratch", ".zig-cache/server-test");
    const with_server = b.addTest(.{ .name = "server", .root_module = b.createModule(.{
        .root_source_file = b.path("src/server_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    with_server.root_module.addOptions("test_server", real);
    // Each group is a process with a server of its own, so they run at the same time.
    const server_step = b.step("server", "Test with the real server of Atomis");
    for ([_][]const u8{ "python", "compiled", "files", "lost", "workspaces" }) |group| {
        const run_group = b.addRunArtifact(with_server);
        run_group.setEnvironmentVariable("ATOMIS_TEST_GROUP", group);
        run_group.setName(b.fmt("server: {s}", .{group}));
        run_group.has_side_effects = true;
        run_group.setCwd(b.path("."));
        server_step.dependOn(&run_group.step);
    }

    const tests = b.addTest(.{ .root_module = root });
    b.step("test", "Use it without a screen").dependOn(&b.addRunArtifact(tests).step);
}
