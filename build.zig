const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const exe = b.addExecutable(.{ .name = "act-once-gate", .root_module = module });
    b.installArtifact(exe);

    // zig build sim -Dseed=N [-Dbug=1..5]: replay one seed and print its trace.
    const seed = b.option(u64, "seed", "seed to replay") orelse 0;
    const bug = b.option(u8, "bug", "planted bug: 0 is the real gate, 1..5, 6 is extra") orelse 0;
    const sim = b.addRunArtifact(exe);
    sim.addArgs(&.{ "sim", b.fmt("{d}", .{seed}), b.fmt("{d}", .{bug}) });
    b.step("sim", "Replay one seed").dependOn(&sim.step);

    // zig build run -- <command>: the experiments, see src/main.zig.
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run an experiment").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = module });
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
}
