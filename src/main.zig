//! sim <seed> <bug>                      replay one seed and print its trace
//! check <bug> <seeds>                   bug 0 must pass all seeds, another bug must be caught
//! hunt <bug> <swarm|uniform> <ranges>   part one: seeds needed to find a planted bug
//! many <main|ignores_keys|unbounded|clock_steps_back> <seeds>   part two: the real gate over many seeds
//! real <bug> <trials> <seconds>         baseline: real clock, file, pipes and SIGKILL (Linux)
const std = @import("std");
const builtin = @import("builtin");
const gate = @import("gate.zig");
const world = @import("world.zig");
const real = @import("real.zig");

const range_stride = 10_000_000;
const range_cap = 5_000_000;

test {
    _ = world;
}

fn nanos(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn seconds(io: std.Io, since: i96) f64 {
    return @as(f64, @floatFromInt(nanos(io) - since)) / 1e9;
}

fn lessThan(comptime T: type) fn (void, T, T) bool {
    return std.sort.asc(T);
}

/// Median, 95th percentile (nearest rank) and worst of a sorted list.
fn quantiles(comptime T: type, sorted: []const T) [3]T {
    return .{ sorted[(sorted.len - 1) / 2], sorted[(sorted.len * 95 + 99) / 100 - 1], sorted[sorted.len - 1] };
}

fn printStats(out: *std.Io.Writer, s: world.Stats) !void {
    inline for (@typeInfo(world.Stats).@"struct".field_names, 0..) |name, i| {
        try out.print("{s}\"{s}\": {d}", .{ if (i == 0) "" else ", ", name, @field(s, name) });
    }
}

const Found = struct { seeds: u64, seconds: f64, violation: world.Violation };

/// Run seeds from `first` until one breaks an invariant.
fn hunt(comptime bug: gate.Bug, io: std.Io, first: u64, options: world.Options) Found {
    const start = nanos(io);
    var i: u64 = 0;
    while (i < range_cap) : (i += 1) {
        const r = world.runSeed(bug, first + i, options, null);
        if (r.violation != .none) return .{ .seeds = i + 1, .seconds = seconds(io, start), .violation = r.violation };
    }
    return .{ .seeds = 0, .seconds = seconds(io, start), .violation = .none };
}

const Batch = struct {
    stats: world.Stats = .{},
    first_violation: u64 = std.math.maxInt(u64),
    hash: u64 = 0,

    fn run(b: *Batch, next: *std.atomic.Value(u64), end: u64, options: world.Options) void {
        const chunk = 1000;
        while (true) {
            const from = next.fetchAdd(chunk, .monotonic);
            if (from >= end) return;
            for (from..@min(end, from + chunk)) |seed| {
                const r = world.runSeed(.none, seed, options, null);
                b.stats.add(r.stats);
                b.hash ^= r.hash; // order does not matter, so thread count does not either
                if (r.violation != .none) b.first_violation = @min(b.first_violation, seed);
            }
        }
    }
};

fn many(io: std.Io, gpa: std.mem.Allocator, out: *std.Io.Writer, name: []const u8, seeds: u64, options: world.Options) !void {
    const threads = try std.Thread.getCpuCount();
    const batches = try gpa.alloc(Batch, threads);
    const handles = try gpa.alloc(std.Thread, threads);
    var next: std.atomic.Value(u64) = .init(0);
    const start = nanos(io);
    for (batches, handles) |*b, *h| {
        b.* = .{};
        h.* = try std.Thread.spawn(.{}, Batch.run, .{ b, &next, seeds, options });
    }
    var total: Batch = .{};
    for (batches, handles) |*b, h| {
        h.join(); // read the counts only after the thread has ended
        total.stats.add(b.stats);
        total.hash ^= b.hash;
        total.first_violation = @min(total.first_violation, b.first_violation);
    }
    const took = seconds(io, start);
    if (total.stats.seeds != seeds) return error.SeedsMissing;
    try out.print("{{\"world\": \"{s}\", \"threads\": {d}, \"seconds\": {d:.3}, \"seeds_per_second\": {d:.0}, \"hash\": \"{x}\", ", .{
        name, threads, took, @as(f64, @floatFromInt(seeds)) / took, total.hash,
    });
    if (total.stats.violating_seeds > 0) try out.print("\"first_violating_seed\": {d}, ", .{total.first_violation});
    try printStats(out, total.stats);
    try out.print("}}\n", .{});
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    var buffer: [4096]u8 = undefined;
    var file_writer = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &file_writer.interface;
    defer out.flush() catch {};

    const command = args[1];
    if (std.mem.eql(u8, command, "sim")) {
        const seed = try std.fmt.parseInt(u64, args[2], 10);
        const bug: gate.Bug = @fromBackingInt(@intCast(try std.fmt.parseInt(u8, args[3], 10)));
        const r = switch (bug) {
            inline else => |b| world.runSeed(b, seed, .{}, out),
        };
        try out.print("seed {d} bug {s} violation {s} trace-hash {x}\n", .{ seed, @tagName(bug), @tagName(r.violation), r.hash });
        return 0;
    }
    if (std.mem.eql(u8, command, "many")) {
        const name = args[2];
        const options: world.Options = .{
            .keys = !std.mem.eql(u8, name, "ignores_keys"),
            .bounded = !std.mem.eql(u8, name, "unbounded"),
            .clock_steps_back = std.mem.eql(u8, name, "clock_steps_back"),
        };
        try many(init.io, gpa, out, name, try std.fmt.parseInt(u64, args[3], 10), options);
        return 0;
    }
    const bug: gate.Bug = @fromBackingInt(@intCast(try std.fmt.parseInt(u8, args[2], 10)));
    if (std.mem.eql(u8, command, "check")) {
        const budget = try std.fmt.parseInt(u64, args[3], 10);
        for (0..budget) |seed| {
            const r = switch (bug) {
                inline else => |b| world.runSeed(b, seed, .{}, null),
            };
            if (r.violation == .none) continue;
            try out.print("bug {s}: seed {d} gives {s}\n", .{ @tagName(bug), seed, @tagName(r.violation) });
            return @intFromBool(bug == .none);
        }
        try out.print("bug {s}: no violation in {d} seeds\n", .{ @tagName(bug), budget });
        return @intFromBool(bug != .none);
    }
    if (std.mem.eql(u8, command, "hunt")) {
        const options: world.Options = .{ .swarm = std.mem.eql(u8, args[3], "swarm") };
        const ranges = try std.fmt.parseInt(usize, args[4], 10);
        const needed = try gpa.alloc(u64, ranges);
        const took = try gpa.alloc(f64, ranges);
        var found: usize = 0;
        var kinds: [@typeInfo(world.Violation).@"enum".field_names.len]u64 = @splat(0);
        const start = nanos(init.io);
        var tried: usize = 0;
        for (0..ranges) |i| {
            // A bug that three ranges in a row cannot show is reported as not found.
            if (i == 3 and found == 0) break;
            tried += 1;
            const f = switch (bug) {
                inline else => |b| hunt(b, init.io, i * range_stride, options),
            };
            kinds[@backingInt(f.violation)] += 1;
            if (f.seeds == 0) continue;
            needed[found] = f.seeds;
            took[found] = f.seconds;
            found += 1;
        }
        try out.print("{{\"bug\": \"{s}\", \"bug_number\": {d}, \"mode\": \"{s}\", \"ranges\": {d}, \"found\": {d}, \"seed_cap\": {d}, \"total_seconds\": {d:.3}", .{
            @tagName(bug), @backingInt(bug), args[3], tried, found, range_cap, seconds(init.io, start),
        });
        if (found > 0) {
            std.mem.sort(u64, needed[0..found], {}, lessThan(u64));
            std.mem.sort(f64, took[0..found], {}, lessThan(f64));
            const n = quantiles(u64, needed[0..found]);
            const t = quantiles(f64, took[0..found]);
            try out.print(", \"seeds_median\": {d}, \"seeds_p95\": {d}, \"seeds_worst\": {d}", .{ n[0], n[1], n[2] });
            try out.print(", \"seconds_median\": {d:.6}, \"seconds_p95\": {d:.6}, \"seconds_worst\": {d:.6}", .{ t[0], t[1], t[2] });
        }
        try out.print(", \"first_violation_kinds\": {{", .{});
        inline for (@typeInfo(world.Violation).@"enum".field_names, 0..) |name, i| {
            try out.print("{s}\"{s}\": {d}", .{ if (i == 0) "" else ", ", name, kinds[i] });
        }
        try out.print("}}}}\n", .{});
        return 0;
    }
    if (std.mem.eql(u8, command, "real")) {
        if (builtin.os.tag != .linux) return error.NeedsLinux;
        const trials = try std.fmt.parseInt(usize, args[3], 10);
        const budget = try std.fmt.parseInt(u64, args[4], 10);
        try out.flush(); // fork copies unflushed buffers
        for (0..trials) |trial| {
            const r = switch (bug) {
                inline else => |b| try real.trial(b, trial, budget),
            };
            try out.print("{{\"bug\": \"{s}\", \"bug_number\": {d}, \"trial\": {d}, \"budget_seconds\": {d}, \"found\": {}, \"seconds\": {d:.3}, \"violation\": \"{s}\", \"episodes\": {d}, \"actions\": {d}, \"kills\": {d}, \"unknown\": {d}, \"gate_panics\": {d}}}\n", .{
                @tagName(bug), @backingInt(bug), trial, budget, r.violation != .none, r.seconds, @tagName(r.violation), r.episodes, r.actions, r.kills, r.unknown, r.panics,
            });
            try out.flush();
        }
        return 0;
    }
    return error.UnknownCommand;
}
