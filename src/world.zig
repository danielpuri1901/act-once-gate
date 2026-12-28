//! One simulated world from one seed: clock, disk, network, crashing gate process, agent and tool.
//! The tool keeps an effect ledger that the gate never reads. The invariants are checked here.
const std = @import("std");
const gate = @import("gate.zig");

pub const ms: u64 = 1000;
pub const second: u64 = 1000 * ms;

pub const limits: gate.Limits = .{
    .retention = 60 * second,
    .max_flight = 20 * second,
    .retry_first = 1 * second,
    .retry_max = 8 * second,
};
const faults_end = 150 * second;
const give_up = faults_end + 10 * limits.retention;
const max_actions = 8;
const max_crashes = 24;

pub const Options = struct {
    /// false: one fixed fault rate and crashes at uniformly random times.
    swarm: bool = true,
    /// false: the tool ignores idempotency keys.
    keys: bool = true,
    /// false: the in-flight assumption is violated. Delays reach past the retention time.
    bounded: bool = true,
    /// true: the gate's clock can step back while the gate is down.
    clock_steps_back: bool = false,
};
/// The gate's clock starts here, so that it has room to step back.
const epoch = 10_000 * second;

pub const Violation = enum { none, fired_twice, done_without_one_effect, failed_with_effect, unfinished, unrequested_effect };

/// Counts over one seed or many. "fired_once", "fired_twice", "lost" and "unknown" are defined in the README.
pub const Stats = struct {
    seeds: u64 = 0,
    violating_seeds: u64 = 0,
    actions: u64 = 0,
    fired_once: u64 = 0,
    fired_twice: u64 = 0,
    max_effects: u64 = 0,
    lost_failed: u64 = 0,
    lost_unknown: u64 = 0,
    unknown: u64 = 0,
    unknown_fired: u64 = 0,
    unknown_lost: u64 = 0,
    done: u64 = 0,
    failed: u64 = 0,
    unfinished: u64 = 0,
    process_crashes: u64 = 0,
    power_losses: u64 = 0,
    damaged_log_tails: u64 = 0,
    requests_sent: u64 = 0,
    requests_lost: u64 = 0,
    acks_lost: u64 = 0,
    redeliveries: u64 = 0,
    late_commits: u64 = 0,
    key_replays: u64 = 0,
    expired_key_arrivals: u64 = 0,
    refusals: u64 = 0,
    /// Seeds with an outage or a gate downtime longer than the retention time, and the actions of all other seeds.
    seeds_with_long_blackout: u64 = 0,
    calm_actions: u64 = 0,
    calm_unknown: u64 = 0,

    pub fn add(a: *Stats, b: Stats) void {
        inline for (@typeInfo(Stats).@"struct".field_names) |name| {
            if (comptime std.mem.eql(u8, name, "max_effects")) {
                a.max_effects = @max(a.max_effects, b.max_effects);
            } else @field(a, name) += @field(b, name);
        }
    }
};

const Event = struct {
    t: u64,
    seq: u64 = 0,
    kind: enum { submit, arrive, reply, restart },
    id: u64 = 0,
    key: u128 = 0,
    sent_at: u64 = 0,
    refused: bool = false,
};

/// Earliest event first, ties in the order they were made.
pub const Queue = struct {
    items: [512]Event = undefined,
    len: usize = 0,
    seq: u64 = 0,

    pub fn push(q: *Queue, e: Event) void {
        if (q.len == q.items.len) return; // a full network loses the message
        q.items[q.len] = e;
        q.items[q.len].seq = q.seq;
        q.seq += 1;
        q.len += 1;
    }

    fn best(q: *const Queue) ?usize {
        var found: ?usize = null;
        for (q.items[0..q.len], 0..) |e, i| {
            const b = if (found) |f| q.items[f] else {
                found = i;
                continue;
            };
            if (e.t < b.t or (e.t == b.t and e.seq < b.seq)) found = i;
        }
        return found;
    }

    pub fn nextTime(q: *const Queue) u64 {
        return if (q.best()) |i| q.items[i].t else std.math.maxInt(u64);
    }

    pub fn pop(q: *Queue) Event {
        const i = q.best().?;
        const e = q.items[i];
        q.len -= 1;
        q.items[i] = q.items[q.len];
        return e;
    }
};

/// The tool. It executes, or refuses some actions, and remembers each key for the retention time.
pub const Tool = struct {
    const Stored = struct { key: u128, expires: u64, refused: bool };
    stored: [1024]Stored = undefined,
    len: usize = 0,
    effects: [64][2]u32 = @splat(@splat(0)),
    unrequested: u32 = 0,

    pub const Result = struct { refused: bool, replay: bool = false, expired: bool = false };

    /// `id` is (action << 8 | attempt). `asked` says whether the agent ever asked for this id.
    pub fn call(t: *Tool, now: u64, id: u64, key: u128, asked: bool, refuses: bool, honour_keys: bool, retention: u64) Result {
        var expired = false;
        var slot: usize = t.len;
        for (t.stored[0..t.len], 0..) |s, i| {
            if (s.key != key) continue;
            if (honour_keys and now < s.expires) return .{ .refused = s.refused, .replay = true };
            expired = honour_keys;
            slot = i;
        }
        if (!refuses) {
            if (asked) t.effects[@intCast(id >> 8)][@intCast(id & 0xff)] += 1 else t.unrequested += 1;
        }
        if (slot < t.stored.len) {
            t.stored[slot] = .{ .key = key, .expires = now + retention, .refused = refuses };
            if (slot == t.len) t.len += 1;
        }
        return .{ .refused = refuses, .expired = expired };
    }
};

pub const Disk = struct {
    data: [gate.max_log * 2]u8 = undefined,
    len: usize = 0,
    synced: usize = 0,
};

const Faults = struct {
    lose_request: f64,
    lose_ack: f64,
    duplicate: f64,
    tail: f64,
    refuse: f64,
    crash_per_io: f64,
    power_share: f64,
    garble: f64,
    slow_sync: f64,
};

pub fn World(comptime bug: gate.Bug) type {
    return struct {
        const Self = @This();
        const Gate = gate.Gate(Self, bug);
        const Error = error{Crash};

        prng: std.Random.DefaultPrng,
        options: Options,
        faults: Faults,
        clock: u64,
        crash_at: u64,
        crashes: u32,
        /// How far the gate's clock is behind.
        skew: u64,
        long_blackout: bool,
        alive: bool,
        gate_state: Gate,
        disk: Disk,
        queue: Queue,
        tool: Tool,
        stats: Stats,
        outages: [2][2]u64,
        actions: usize,
        asked: [max_actions][2]bool,
        answers: [max_actions][2]?gate.Outcome,
        refused_action: [max_actions]bool,
        hash: std.hash.Wyhash,
        trace: ?*std.Io.Writer,

        fn rand(w: *Self) std.Random {
            return w.prng.random();
        }
        fn chance(w: *Self, p: f64) bool {
            return w.rand().float(f64) < p;
        }
        fn between(w: *Self, lo: u64, hi: u64) u64 {
            return w.rand().intRangeLessThan(u64, lo, hi);
        }
        /// Every order of magnitude between `lo` and `hi` is equally likely.
        fn heavyTail(w: *Self, lo: u64, hi: u64) u64 {
            const x = @as(f64, @floatFromInt(lo)) *
                std.math.pow(f64, @as(f64, @floatFromInt(hi)) / @as(f64, @floatFromInt(lo)), w.rand().float(f64));
            return @min(hi - 1, @as(u64, @intFromFloat(x)));
        }
        fn faulty(w: *const Self) bool {
            return w.clock < faults_end;
        }

        fn note(w: *Self, what: []const u8, a: u64, b: u64) void {
            w.hash.update(what);
            w.hash.update(std.mem.asBytes(&[3]u64{ w.clock, a, b }));
            if (w.trace) |out| out.print("{d:>12} {s} {x} {x}\n", .{ w.clock, what, a, b }) catch {};
        }

        /// Swarm testing: each seed draws its own mix, and switches some fault kinds off.
        fn rate(w: *Self, max: f64) f64 {
            return if (w.chance(0.3)) 0 else w.rand().float(f64) * max;
        }

        pub fn init(w: *Self, seed: u64, options: Options, trace: ?*std.Io.Writer) void {
            w.prng = .init(seed);
            w.options = options;
            w.clock = 0;
            w.crashes = 0;
            w.skew = 0;
            w.long_blackout = false;
            w.alive = false;
            w.disk.len = 0;
            w.disk.synced = 0;
            w.queue.len = 0;
            w.queue.seq = 0;
            w.tool.len = 0;
            w.tool.effects = @splat(@splat(0));
            w.tool.unrequested = 0;
            w.stats = .{ .seeds = 1 };
            w.outages = @splat(.{ 0, 0 });
            w.asked = @splat(@splat(false));
            w.answers = @splat(@splat(null));
            w.hash = .init(0);
            w.trace = trace;
            if (options.swarm) {
                w.faults = .{
                    .lose_request = w.rate(0.6),
                    .lose_ack = w.rate(0.6),
                    .duplicate = w.rate(0.5),
                    .tail = w.rate(0.6),
                    .refuse = w.rate(0.3),
                    .crash_per_io = w.rate(0.08),
                    .power_share = w.rand().float(f64),
                    .garble = w.rand().float(f64),
                    .slow_sync = w.rate(0.3),
                };
                for (&w.outages) |*o| if (w.chance(0.25)) {
                    const start = w.between(0, 90 * second);
                    o.* = .{ start, start + w.heavyTail(1 * second, 2 * limits.retention) };
                    if (o[1] - start > limits.retention) w.long_blackout = true;
                };
                w.crash_at = std.math.maxInt(u64);
            } else {
                w.faults = .{
                    .lose_request = 0.1,
                    .lose_ack = 0.1,
                    .duplicate = 0.1,
                    .tail = 0.1,
                    .refuse = 0.05,
                    .crash_per_io = 0,
                    .power_share = 0.5,
                    .garble = 0.5,
                    .slow_sync = 0.1,
                };
                w.crash_at = w.between(0, 20 * second);
            }
            w.actions = w.between(1, max_actions + 1);
            for (0..w.actions) |a| {
                w.refused_action[a] = w.chance(w.faults.refuse);
                w.queue.push(.{ .t = w.between(0, 60 * second), .kind = .submit, .id = a << 8 });
            }
            w.queue.push(.{ .t = 0, .kind = .restart });
        }

        // ---- the Env the gate sees ----

        pub fn now(w: *Self) u64 {
            return epoch + w.clock - w.skew;
        }

        pub fn newKey(w: *Self) u128 {
            return w.rand().int(u128);
        }

        /// A crash can hit before or after any I/O step, or at a random moment while the step runs.
        fn crashPoint(w: *Self) Error!void {
            if (w.faulty() and w.crashes < max_crashes and w.chance(w.faults.crash_per_io)) return error.Crash;
        }
        fn spend(w: *Self, cost: u64) Error!void {
            if (w.faulty() and w.crashes < max_crashes and w.crash_at <= w.clock + cost) {
                w.clock = @max(w.clock, w.crash_at);
                return error.Crash;
            }
            w.clock += cost;
        }

        pub fn append(w: *Self, bytes: []const u8) Error!void {
            try w.crashPoint();
            if (w.disk.len + bytes.len > w.disk.data.len) return;
            @memcpy(w.disk.data[w.disk.len..][0..bytes.len], bytes);
            w.disk.len += bytes.len;
            w.note("append", bytes[4], std.mem.readInt(u64, bytes[5..13], .little));
            try w.spend(10);
            try w.crashPoint();
        }

        pub fn sync(w: *Self) Error!void {
            try w.crashPoint();
            const slow = w.faulty() and w.chance(w.faults.slow_sync);
            try w.spend(if (slow) w.heavyTail(20 * ms, 2 * second) else w.between(1 * ms, 10 * ms));
            w.disk.synced = w.disk.len;
            w.note("sync", w.disk.len, 0);
            try w.crashPoint();
        }

        pub fn read(w: *Self, buf: []u8) Error!usize {
            try w.spend(100);
            const n = @min(buf.len, w.disk.len);
            @memcpy(buf[0..n], w.disk.data[0..n]);
            return n;
        }

        pub fn truncate(w: *Self, len: usize) Error!void {
            try w.crashPoint();
            w.disk.len = len;
            w.disk.synced = @min(w.disk.synced, len);
            w.note("truncate", len, 0);
            try w.spend(10);
        }

        fn inOutage(w: *const Self) bool {
            for (w.outages) |o| if (w.clock >= o[0] and w.clock < o[1]) return true;
            return false;
        }

        fn flight(w: *Self) u64 {
            if (w.faulty() and w.chance(w.faults.tail)) {
                const max = if (w.options.bounded) limits.max_flight else 3 * limits.retention;
                return w.heavyTail(100 * ms, max);
            }
            return w.between(1 * ms, 100 * ms);
        }

        pub fn send(w: *Self, r: gate.Request) Error!void {
            try w.crashPoint();
            try w.spend(50);
            w.stats.requests_sent += 1;
            w.note("send", r.id, @truncate(r.key));
            var copies: u32 = 1;
            const decided = r.sent_at + w.skew - epoch; // on the world's clock
            if (w.faulty() and (w.inOutage() or w.chance(w.faults.lose_request))) {
                copies = 0;
                w.stats.requests_lost += 1;
            }
            if (copies == 1 and w.faulty() and w.chance(w.faults.duplicate)) {
                copies = 2;
                w.stats.redeliveries += 1;
            }
            for (0..copies) |_| w.queue.push(.{
                .t = decided + w.flight(),
                .kind = .arrive,
                .id = r.id,
                .key = r.key,
                .sent_at = decided,
            });
            try w.crashPoint();
        }

        pub fn answer(w: *Self, id: u64, o: gate.Outcome) Error!void {
            try w.crashPoint();
            const a: usize = @intCast(id >> 8);
            const attempt: usize = @intCast(id & 0xff);
            if (a >= w.actions or attempt > 1 or !w.asked[a][attempt] or w.answers[a][attempt] != null) return;
            w.answers[a][attempt] = o;
            w.note("answer", id, @backingInt(o));
            // An agent that is told "failed" starts the task over, once.
            if (o == .failed and attempt == 0) w.queue.push(.{ .t = w.clock + 1 * second, .kind = .submit, .id = id + 1 });
        }

        // ---- the world around the gate ----

        fn crash(w: *Self) void {
            w.alive = false;
            w.crashes += 1;
            const power = w.chance(w.faults.power_share);
            if (power) {
                w.stats.power_losses += 1;
                const d = &w.disk;
                if (d.len > d.synced) {
                    // Unsynced bytes: a prefix survives, and part of that prefix can be garbage.
                    const keep = d.synced + w.between(0, d.len - d.synced + 1);
                    if (keep > d.synced and w.chance(w.faults.garble)) {
                        const from = w.between(d.synced, keep);
                        const to = w.between(from, keep) + 1;
                        if (w.chance(0.5)) @memset(d.data[from..to], 0) else w.rand().bytes(d.data[from..to]);
                        w.stats.damaged_log_tails += 1;
                    } else if ((keep - d.synced) % gate.record_len != 0) w.stats.damaged_log_tails += 1;
                    d.len = keep;
                    d.synced = keep;
                }
            } else w.stats.process_crashes += 1;
            w.note("crash", @intFromBool(power), w.disk.len);
            const down = if (w.chance(0.9)) w.between(1 * ms, 2 * second) else w.heavyTail(2 * second, 2 * limits.retention);
            w.queue.push(.{ .t = w.clock + down, .kind = .restart });
            if (down > limits.retention) w.long_blackout = true;
            if (w.options.clock_steps_back and w.chance(0.5)) w.skew += w.between(0, limits.retention);
            if (!w.options.swarm) w.crash_at = w.clock + down + w.between(0, 20 * second);
        }

        fn restart(w: *Self) Error!void {
            w.note("restart", w.crashes, 0);
            w.alive = true;
            try w.gate_state.recover(w, limits);
            // The agent asks again for everything it got no answer to.
            for (0..w.actions) |a| for (0..2) |attempt| {
                if (w.asked[a][attempt] and w.answers[a][attempt] == null)
                    w.queue.push(.{ .t = w.clock, .kind = .submit, .id = a << 8 | attempt });
            };
        }

        fn arrive(w: *Self, e: Event) void {
            const a: usize = @intCast(e.id >> 8);
            const attempt: usize = @intCast(e.id & 0xff);
            const asked = a < w.actions and attempt < 2 and w.asked[a][attempt];
            const refuses = asked and w.refused_action[a];
            const r = w.tool.call(e.t, e.id, e.key, asked, refuses, w.options.keys, limits.retention);
            if (r.replay) w.stats.key_replays += 1;
            if (r.expired) w.stats.expired_key_arrivals += 1;
            if (r.refused and !r.replay) w.stats.refusals += 1;
            // A late commit: the effect lands after the gate has already given up waiting for this send.
            if (!r.replay and !r.refused and e.t - e.sent_at > limits.retry_first) w.stats.late_commits += 1;
            w.note(if (r.replay) "tool-replay" else if (r.refused) "tool-refuse" else "tool-execute", e.id, @truncate(e.key));
            if (w.faulty() and (w.inOutage() or w.chance(w.faults.lose_ack))) {
                w.stats.acks_lost += 1;
                return;
            }
            w.queue.push(.{ .t = e.t + w.flight(), .kind = .reply, .id = e.id, .refused = r.refused });
        }

        fn step(w: *Self, e: Event) Error!void {
            switch (e.kind) {
                .restart => try w.restart(),
                .submit => {
                    const a: usize = @intCast(e.id >> 8);
                    const attempt: usize = @intCast(e.id & 0xff);
                    w.asked[a][attempt] = true;
                    if (w.alive and w.answers[a][attempt] == null) w.gate_state.submit(e.id) catch |err| switch (err) {
                        error.LogFull => try w.answer(e.id, .failed), // not recorded, not sent
                        error.Crash => return error.Crash,
                    };
                },
                .arrive => w.arrive(e),
                .reply => if (w.alive) {
                    w.note("reply", e.id, @intFromBool(e.refused));
                    try w.gate_state.reply(e.id, e.refused);
                },
            }
        }

        pub fn run(w: *Self) Violation {
            while (true) {
                const event = w.queue.nextTime();
                var wake: u64 = std.math.maxInt(u64);
                if (w.alive) {
                    const at = w.gate_state.nextWake(); // on the gate's clock
                    if (at != std.math.maxInt(u64)) wake = (at +| w.skew) -| epoch;
                }
                const timed = if (w.alive and w.faulty() and w.crashes < max_crashes) w.crash_at else std.math.maxInt(u64);
                const next = @min(event, wake, timed);
                if (next == std.math.maxInt(u64) or next > give_up) break;
                // The tool and the network do not wait for a slow gate, so arrivals keep their own time.
                w.clock = @max(w.clock, next);
                if (timed == next and timed <= @min(event, wake)) {
                    w.crash();
                } else if (event <= wake) {
                    w.step(w.queue.pop()) catch w.crash();
                } else {
                    w.gate_state.tick() catch w.crash();
                }
            }
            return w.check();
        }

        /// I1: no intended action has two effects. I2: "done" means one effect, "failed" means none.
        /// I3: every action the agent asked for ends in done, failed or unknown.
        fn check(w: *Self) Violation {
            var v: Violation = .none;
            if (w.tool.unrequested > 0) v = .unrequested_effect;
            const s = &w.stats;
            for (0..w.actions) |a| {
                const fx = w.tool.effects[a];
                const total: u64 = fx[0] + fx[1];
                var last: ?gate.Outcome = null;
                for (0..2) |attempt| {
                    if (!w.asked[a][attempt]) continue;
                    last = w.answers[a][attempt];
                    const o = last orelse {
                        v = .unfinished;
                        continue;
                    };
                    if (o == .done and total != 1) v = .done_without_one_effect;
                    if (o == .failed and fx[attempt] != 0) v = .failed_with_effect;
                }
                s.actions += 1;
                if (!w.long_blackout) {
                    s.calm_actions += 1;
                    if (last == .unknown) s.calm_unknown += 1;
                }
                s.max_effects = @max(s.max_effects, total);
                if (total == 1) s.fired_once += 1;
                if (total >= 2) {
                    s.fired_twice += 1;
                    v = .fired_twice;
                }
                const o = last orelse {
                    s.unfinished += 1;
                    continue;
                };
                switch (o) {
                    .done => s.done += 1,
                    .failed => {
                        s.failed += 1;
                        if (total == 0) s.lost_failed += 1;
                    },
                    .unknown => {
                        s.unknown += 1;
                        if (total == 0) {
                            s.unknown_lost += 1;
                            s.lost_unknown += 1;
                        } else s.unknown_fired += 1;
                    },
                }
            }
            if (w.long_blackout) s.seeds_with_long_blackout = 1;
            if (v != .none) s.violating_seeds = 1;
            return v;
        }
    };
}

pub const SeedResult = struct { violation: Violation, stats: Stats, hash: u64 };

pub fn runSeed(comptime bug: gate.Bug, seed: u64, options: Options, trace: ?*std.Io.Writer) SeedResult {
    var w: World(bug) = undefined;
    w.init(seed, options, trace);
    const v = w.run();
    return .{ .violation = v, .stats = w.stats, .hash = w.hash.final() };
}

test "the real gate holds the invariants on 2000 seeds" {
    var total: Stats = .{};
    for (0..2000) |seed| {
        const r = runSeed(.none, seed, .{}, null);
        try std.testing.expectEqual(Violation.none, r.violation);
        total.add(r.stats);
    }
    // The worlds must really contain the faults.
    try std.testing.expect(total.process_crashes > 0 and total.power_losses > 0 and total.damaged_log_tails > 0);
    try std.testing.expect(total.late_commits > 0 and total.redeliveries > 0 and total.key_replays > 0);
    try std.testing.expect(total.unknown > 0 and total.done > 0 and total.failed > 0);
    try std.testing.expectEqual(0, total.expired_key_arrivals);
}

test "a damaged record with a huge action id is an unrequested effect, not a panic" {
    var t: Tool = .{};
    _ = t.call(0, 1 << 60, 1, false, false, true, 1);
    try std.testing.expectEqual(1, t.unrequested);
    for (0..20000) |seed| _ = runSeed(.trust_torn_record, seed, .{}, null);
}

test "same seed, same trace hash" {
    try std.testing.expectEqual(runSeed(.none, 7, .{}, null).hash, runSeed(.none, 7, .{}, null).hash);
}

test "a tool that ignores keys gets double actions" {
    var total: Stats = .{};
    for (0..500) |seed| total.add(runSeed(.none, seed, .{ .keys = false }, null).stats);
    try std.testing.expect(total.fired_twice > 0);
}

test "recovery stops at a torn tail and at a flipped bit" {
    var w: World(.none) = undefined;
    for ([_]usize{ 1, gate.record_len - 1, gate.record_len }) |tail| {
        w.init(1, .{}, null);
        w.faults.crash_per_io = 0;
        const first = gate.encode(1, 0, 5, 0);
        var second_rec = gate.encode(1, 1 << 8, 6, 0);
        if (tail == gate.record_len) second_rec[20] ^= 1;
        @memcpy(w.disk.data[0..first.len], &first);
        @memcpy(w.disk.data[first.len..][0..tail], second_rec[0..tail]);
        w.disk.len = first.len + tail;
        var g: gate.Gate(World(.none), .none) = undefined;
        try g.recover(&w, limits);
        try std.testing.expectEqual(1, g.len);
        try std.testing.expectEqual(gate.record_len, w.disk.len);
    }
}

test "a full log is an error the agent hears" {
    var w: World(.none) = undefined;
    w.init(1, .{}, null);
    w.faults.crash_per_io = 0;
    var g: gate.Gate(World(.none), .none) = undefined;
    try g.recover(&w, limits);
    for (0..gate.max_intents) |id| try g.submit(id);
    try std.testing.expectError(error.LogFull, g.submit(gate.max_intents));
}

test "a clock that steps back breaks the real gate" {
    var total: Stats = .{};
    for (0..5000) |seed| total.add(runSeed(.none, seed, .{ .clock_steps_back = true }, null).stats);
    try std.testing.expect(total.fired_twice > 0);
}
