const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const brotli = b.dependency("brotli", .{ .target = target, .optimize = optimize }).module("brotli");
    const engine_files = b.addWriteFiles();
    const engine_source = engine_files.add("engine_data.zig", "pub const godot3 = @embedFile(\"godot3.json\");\npub const godot4 = @embedFile(\"godot4.json\");\n");
    _ = engine_files.addCopyFile(b.path("../src/language/engine_api/data/godot3.json"), "godot3.json");
    _ = engine_files.addCopyFile(b.path("../src/language/engine_api/data/godot4.json"), "godot4.json");
    const engine_module = b.createModule(.{ .root_source_file = engine_source });

    const backend_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "neo-godot-backend",
        .root_module = backend_module,
    });
    backend_module.addImport("engine_data", engine_module);
    backend_module.addImport("brotli", brotli);
    b.installArtifact(exe);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_tests = b.addRunArtifact(tests);
    tests.root_module.addImport("engine_data", engine_module);
    tests.root_module.addImport("brotli", brotli);

    const test_step = b.step("test", "Run the backend unit tests");
    test_step.dependOn(&run_tests.step);
}
