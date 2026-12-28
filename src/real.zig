//! Baseline: the same gate code as a real Linux process, with a real clock, a real file and real pipes.
//! The parent is the agent, the network and the tool. It drops and delays messages at random
//! and kills the gate with SIGKILL at random moments.
const std = @import("std");
const linux = std.os.linux;
const gate = @import("gate.zig");
const world = @import("world.zig");

const ms = world.ms;
const limits: gate.Limits = .{ .retention = 400 * ms, .max_flight = 100 * ms, .retry_first = 10 * ms, .retry_max = 80 * ms };
const faults_end = 1000 * ms;
const give_up = faults_end + 10 * limits.retention;
const actions = 32;
const log_path = "act-once-gate.wal";

const Message = extern struct {
    key: [2]u64 = .{ 0, 0 },
    id: u64 = 0,
    t: u64 = 0,
    tag: enum(u8) { submit, reply, tick, send, answer },
    value: u8 = 0,
    padding: [6]u8 = @splat(0),
};

fn must(rc: usize) !usize {
    if (linux.errno(rc) != .SUCCESS) return error.Syscall;
    return rc;
}

fn clock() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000 + @as(u64, @intCast(ts.nsec)) / 1000;
}

fn writeMessage(fd: i32, m: Message) !void {
    const bytes = std.mem.asBytes(&m);
    if (try must(linux.write(fd, bytes.ptr, bytes.len)) != bytes.len) return error.ShortWrite;
}

/// False at end of file.
fn readMessage(fd: i32, m: *Message) !bool {
    const bytes = std.mem.asBytes(m);
    return try must(linux.read(fd, bytes.ptr, bytes.len)) == bytes.len;
}

/// The Env of the real process.
const Process = struct {
    file: i32,
    in: i32,
    out: i32,

    pub fn now(_: *Process) u64 {
        return clock();
    }
    pub fn newKey(_: *Process) u128 {
        var key: u128 = 0;
        _ = linux.getrandom(std.mem.asBytes(&key).ptr, 16, 0);
        return key;
    }
    pub fn append(p: *Process, bytes: []const u8) !void {
        if (try must(linux.write(p.file, bytes.ptr, bytes.len)) != bytes.len) return error.ShortWrite;
    }
    pub fn sync(p: *Process) !void {
        _ = try must(linux.fdatasync(p.file));
    }
    pub fn read(p: *Process, buf: []u8) !usize {
        return must(linux.pread(p.file, buf.ptr, buf.len, 0));
    }
    pub fn truncate(p: *Process, len: usize) !void {
        _ = try must(linux.ftruncate(p.file, @intCast(len)));
    }
    pub fn send(p: *Process, r: gate.Request) !void {
        try writeMessage(p.out, .{ .tag = .send, .id = r.id, .key = @bitCast(r.key), .t = r.sent_at });
    }
    pub fn answer(p: *Process, id: u64, o: gate.Outcome) !void {
        try writeMessage(p.out, .{ .tag = .answer, .id = id, .value = @intFromEnum(o) });
    }
};

fn serve(comptime bug: gate.Bug, in: i32, out: i32) !void {
    const file = try must(linux.open(log_path, .{ .ACCMODE = .RDWR, .CREAT = true, .APPEND = true }, 0o600));
    var env: Process = .{ .file = @intCast(file), .in = in, .out = out };
    var g: gate.Gate(Process, bug) = undefined;
    try g.recover(&env, limits);
    var m: Message = undefined;
    while (try readMessage(in, &m)) switch (m.tag) {
        .submit => g.submit(m.id) catch |err| switch (err) {
            error.LogFull => try env.answer(m.id, .failed), // not recorded, not sent
            else => return err,
        },
        .reply => try g.reply(m.id, m.value != 0),
        .tick => try g.tick(),
        else => unreachable,
    };
}

const Child = struct { pid: i32, to: i32, from: i32 };

fn spawn(comptime bug: gate.Bug) !Child {
    var down: [2]i32 = undefined;
    var up: [2]i32 = undefined;
    _ = try must(linux.pipe2(&down, .{}));
    _ = try must(linux.pipe2(&up, .{}));
    const pid = try must(linux.fork());
    if (pid == 0) {
        _ = linux.close(down[1]);
        _ = linux.close(up[0]);
        serve(bug, down[0], up[1]) catch linux.exit_group(3);
        linux.exit_group(0);
    }
    _ = linux.close(down[0]);
    _ = linux.close(up[1]);
    return .{ .pid = @intCast(pid), .to = down[1], .from = up[0] };
}

fn readable(fd: i32, timeout_ms: i32) !bool {
    var fds = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    return try must(linux.poll(&fds, 1, timeout_ms)) > 0;
}

pub const Result = struct {
    violation: world.Violation = .none,
    seconds: f64 = 0,
    episodes: u64 = 0,
    actions: u64 = 0,
    kills: u64 = 0,
    unknown: u64 = 0,
    panics: u64 = 0,
};

/// One run of the gate from an empty log until every action is answered and the network is quiet.
fn episode(comptime bug: gate.Bug, random: std.Random, total: *Result) !world.Violation {
    _ = linux.unlink(log_path);
    var queue: world.Queue = .{};
    var tool: world.Tool = .{};
    var asked: [actions][2]bool = @splat(@splat(false));
    var answers: [actions][2]?gate.Outcome = @splat(@splat(null));
    var refuses: [actions]bool = undefined;
    const start = clock();
    for (0..actions) |a| {
        refuses[a] = random.float(f64) < 0.05;
        queue.push(.{ .t = start + random.uintLessThan(u64, 500 * ms), .kind = .submit, .id = a << 8 });
    }
    var child: ?Child = null;
    var kill_at: u64 = 0;
    var next_tick: u64 = 0;
    queue.push(.{ .t = start, .kind = .restart });

    const Net = struct {
        fn delay(r: std.Random) u64 {
            if (r.float(f64) >= 0.1) return r.uintLessThan(u64, 2 * ms);
            const x = 2000.0 * std.math.pow(f64, 50.0, r.float(f64)); // 2 ms to 100 ms, heavy tail
            return @min(limits.max_flight - 1, @as(u64, @intFromFloat(x)));
        }
    };

    while (true) {
        var now = clock();
        const faulty = now - start < faults_end;
        if (child) |c| {
            // Take what the gate has written.
            var ended = false;
            var m: Message = undefined;
            var timeout: i32 = 1;
            while (try readable(c.from, timeout)) : (timeout = 0) {
                if (!try readMessage(c.from, &m)) {
                    ended = true;
                    break;
                }
                const a: usize = @intCast(m.id >> 8 & 0xffff);
                const attempt: usize = @intCast(m.id & 0xff);
                switch (m.tag) {
                    .send => {
                        if (faulty and random.float(f64) < 0.1) continue; // request lost
                        const copies: u32 = if (faulty and random.float(f64) < 0.1) 2 else 1;
                        for (0..copies) |_| queue.push(.{ .t = clock() + Net.delay(random), .kind = .arrive, .id = m.id, .key = @bitCast(m.key), .sent_at = m.t });
                    },
                    .answer => {
                        if (a >= actions or attempt > 1 or !asked[a][attempt] or answers[a][attempt] != null) continue;
                        answers[a][attempt] = @enumFromInt(m.value);
                        if (m.value == @intFromEnum(gate.Outcome.failed) and attempt == 0)
                            queue.push(.{ .t = clock() + 1 * ms, .kind = .submit, .id = m.id + 1 });
                    },
                    else => unreachable,
                }
            }
            now = clock();
            if (ended or (faulty and now >= kill_at)) {
                if (!ended) {
                    _ = linux.kill(c.pid, .KILL);
                    total.kills += 1;
                } else total.panics += 1;
                var status: i32 = 0;
                _ = linux.waitpid(c.pid, &status, 0);
                // Messages that were already written stay on their way.
                while (!ended and try readMessage(c.from, &m)) {
                    if (m.tag == .send) queue.push(.{ .t = clock() + Net.delay(random), .kind = .arrive, .id = m.id, .key = @bitCast(m.key), .sent_at = m.t });
                    if (m.tag == .answer) {
                        const a: usize = @intCast(m.id >> 8 & 0xffff);
                        const attempt: usize = @intCast(m.id & 0xff);
                        if (a < actions and attempt < 2 and asked[a][attempt] and answers[a][attempt] == null) {
                            answers[a][attempt] = @enumFromInt(m.value);
                            if (m.value == @intFromEnum(gate.Outcome.failed) and attempt == 0)
                                queue.push(.{ .t = clock() + 1 * ms, .kind = .submit, .id = m.id + 1 });
                        }
                    }
                }
                _ = linux.close(c.to);
                _ = linux.close(c.from);
                child = null;
                const down = if (random.float(f64) < 0.9) random.uintLessThan(u64, 5 * ms) else random.uintLessThan(u64, 2 * limits.retention);
                queue.push(.{ .t = clock() + down, .kind = .restart });
            } else if (now >= next_tick) {
                try writeMessage(c.to, .{ .tag = .tick });
                next_tick = now + 2 * ms;
            }
        } else {
            var none: [0]linux.pollfd = .{};
            _ = linux.poll(&none, 0, 1);
        }

        while (queue.len > 0 and queue.nextTime() <= clock()) {
            const e = queue.pop();
            const a: usize = @intCast(e.id >> 8 & 0xffff);
            const attempt: usize = @intCast(e.id & 0xff);
            switch (e.kind) {
                .restart => {
                    child = try spawn(bug);
                    kill_at = clock() + random.uintLessThan(u64, 60 * ms);
                    for (0..actions) |i| for (0..2) |j| {
                        if (asked[i][j] and answers[i][j] == null) try writeMessage(child.?.to, .{ .tag = .submit, .id = i << 8 | j });
                    };
                },
                .submit => {
                    asked[a][attempt] = true;
                    if (child) |c| try writeMessage(c.to, .{ .tag = .submit, .id = e.id });
                },
                .arrive => {
                    // The network keeps the in-flight bound: a copy that would be late is lost.
                    const at = clock();
                    if (at >= e.sent_at + limits.max_flight) continue;
                    const known = a < actions and attempt < 2 and asked[a][attempt];
                    const r = tool.call(at, e.id, e.key, known, known and refuses[a], true, limits.retention);
                    if (faulty and random.float(f64) < 0.1) continue; // ack lost
                    queue.push(.{ .t = clock() + Net.delay(random), .kind = .reply, .id = e.id, .refused = r.refused });
                },
                .reply => if (child) |c| try writeMessage(c.to, .{ .tag = .reply, .id = e.id, .value = @intFromBool(e.refused) }),
            }
        }

        var open = false;
        for (0..actions) |i| for (0..2) |j| {
            if (asked[i][j] and answers[i][j] == null) open = true;
        };
        // Restart events and ticks aside, the network is quiet when nothing is queued.
        if (!open and queue.len == 0) break;
        if (clock() - start > give_up) break;
    }
    if (child) |c| {
        _ = linux.kill(c.pid, .KILL);
        var status: i32 = 0;
        _ = linux.waitpid(c.pid, &status, 0);
        _ = linux.close(c.to);
        _ = linux.close(c.from);
    }

    // The same invariants as the simulator.
    var v: world.Violation = if (tool.unrequested > 0) .unrequested_effect else .none;
    for (0..actions) |a| {
        total.actions += 1;
        const fx = tool.effects[a];
        for (0..2) |j| {
            if (!asked[a][j]) continue;
            const o = answers[a][j] orelse {
                v = .unfinished;
                continue;
            };
            if (o == .unknown) total.unknown += 1;
            if (o == .done and fx[0] + fx[1] != 1) v = .done_without_one_effect;
            if (o == .failed and fx[j] != 0) v = .failed_with_effect;
        }
        if (fx[0] + fx[1] >= 2) v = .fired_twice;
    }
    return v;
}

/// Run episodes until one breaks an invariant or the time budget is spent.
pub fn trial(comptime bug: gate.Bug, number: u64, budget_seconds: u64) !Result {
    var prng: std.Random.DefaultPrng = .init(clock() ^ number);
    var total: Result = .{};
    const start = clock();
    while (clock() - start < budget_seconds * 1_000_000) {
        const v = try episode(bug, prng.random(), &total);
        total.episodes += 1;
        if (v != .none) {
            total.violation = v;
            break;
        }
    }
    total.seconds = @as(f64, @floatFromInt(clock() - start)) / 1e6;
    _ = linux.unlink(log_path);
    return total;
}
