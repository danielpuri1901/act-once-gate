//! The gate: one idempotency key per intended action, a write-ahead log, and an honest "unknown".
//! Clock, disk and network come in through `Env`, so the simulator and the real process run this same code.
const std = @import("std");

/// The planted bugs. `none` is the real gate. Each other value compiles its own variant of the gate.
pub const Bug = enum(u8) {
    none,
    send_before_sync,
    new_key_on_retry,
    timeout_is_failed,
    trust_torn_record,
    retry_after_retention,
    /// Extra, not one of the five: stops sending at the retention time and forgets the in-flight bound.
    ignore_flight_bound,
};

pub const Outcome = enum(u8) { done, failed, unknown };

/// Times are in microseconds. `retention` is what the tool documents. `max_flight` is the assumption.
pub const Limits = struct { retention: u64, max_flight: u64, retry_first: u64, retry_max: u64 };

pub const Request = struct { id: u64, key: u128, sent_at: u64 };

/// One WAL record: crc32 (4), kind (1), action id (8), key (16), intent time (8).
pub const record_len = 37;
const kind_intent = 1; // 2, 3, 4 are the three outcomes
pub const max_intents = 128;
pub const max_log = 2 * max_intents * record_len;

pub fn encode(kind: u8, id: u64, key: u128, t0: u64) [record_len]u8 {
    var rec: [record_len]u8 = undefined;
    rec[4] = kind;
    std.mem.writeInt(u64, rec[5..13], id, .little);
    std.mem.writeInt(u128, rec[13..29], key, .little);
    std.mem.writeInt(u64, rec[29..37], t0, .little);
    std.mem.writeInt(u32, rec[0..4], std.hash.Crc32.hash(rec[4..]), .little);
    return rec;
}

pub fn Gate(comptime Env: type, comptime bug: Bug) type {
    return struct {
        const Self = @This();
        const never = std.math.maxInt(u64);
        const Intent = struct {
            id: u64,
            key: u128,
            t0: u64,
            next_send: u64,
            backoff: u64,
            sent: bool,
            outcome: ?Outcome,
        };

        env: *Env,
        limits: Limits,
        intents: [max_intents]Intent,
        len: usize,

        fn find(self: *Self, id: u64) ?*Intent {
            for (self.intents[0..self.len]) |*it| if (it.id == id) return it;
            return null;
        }

        fn add(self: *Self, id: u64, key: u128, t0: u64, sent: bool) ?*Intent {
            if (self.len == max_intents) return null;
            self.intents[self.len] = .{
                .id = id,
                .key = key,
                .t0 = t0,
                .next_send = 0,
                .backoff = self.limits.retry_first,
                .sent = sent,
                .outcome = null,
            };
            self.len += 1;
            return &self.intents[self.len - 1];
        }

        /// Read the log, stop at a torn or corrupt tail, cut the tail off, and make what is left durable.
        /// Pending intents are sent again by the next `tick`.
        pub fn recover(self: *Self, env: *Env, limits: Limits) !void {
            self.env = env;
            self.limits = limits;
            self.len = 0;
            var log: [max_log]u8 = undefined;
            const n = try env.read(&log);
            var off: usize = 0;
            while (off < n) : (off += record_len) {
                if (n - off < record_len) break;
                const rec = log[off..][0..record_len];
                // Planted bug 4: a record with a torn or corrupt body is believed.
                if (bug != .trust_torn_record and
                    std.mem.readInt(u32, rec[0..4], .little) != std.hash.Crc32.hash(rec[4..])) break;
                const kind = rec[4];
                if (kind < kind_intent or kind > kind_intent + 3) break;
                const id = std.mem.readInt(u64, rec[5..13], .little);
                if (kind == kind_intent) {
                    if (self.find(id) == null) {
                        const key = std.mem.readInt(u128, rec[13..29], .little);
                        _ = self.add(id, key, std.mem.readInt(u64, rec[29..37], .little), true);
                    }
                } else if (self.find(id)) |it| {
                    it.outcome = @fromBackingInt(@intCast(kind - kind_intent - 1));
                }
            }
            try env.truncate(@min(off, n / record_len * record_len));
            // A process crash keeps unsynced bytes in the page cache. Sync them before acting on them.
            try env.sync();
        }

        /// The agent asks for an action. Asking again with the same id is safe.
        /// `error.LogFull` means the action was not recorded and was not sent.
        pub fn submit(self: *Self, id: u64) !void {
            if (self.find(id)) |it| {
                if (it.outcome) |o| try self.env.answer(id, o);
                return;
            }
            const key = self.env.newKey();
            const t0 = self.env.now();
            const it = self.add(id, key, t0, false) orelse return error.LogFull;
            try self.env.append(&encode(kind_intent, id, key, t0));
            if (bug == .send_before_sync) {
                try self.transmit(it);
                try self.env.sync();
            } else {
                try self.env.sync();
                try self.transmit(it);
            }
        }

        /// The tool answered: it executed the action, or it refused it and stored the refusal under the key.
        pub fn reply(self: *Self, id: u64, refused: bool) !void {
            const it = self.find(id) orelse return;
            if (it.outcome == null) try self.finish(it, if (refused) .failed else .done);
        }

        /// Retry what is due, and give up on what can no longer be retried safely.
        pub fn tick(self: *Self) !void {
            for (self.intents[0..self.len]) |*it| {
                if (it.outcome != null) continue;
                const now = self.env.now();
                if (bug != .retry_after_retention and now >= it.t0 +| self.limits.retention) {
                    try self.finish(it, .unknown);
                } else if (now >= it.next_send) {
                    if (bug == .timeout_is_failed and it.sent) {
                        try self.finish(it, .failed);
                    } else try self.transmit(it);
                }
            }
        }

        /// The next time `tick` has something to do.
        pub fn nextWake(self: *const Self) u64 {
            var wake: u64 = never;
            for (self.intents[0..self.len]) |it| {
                if (it.outcome != null) continue;
                wake = @min(wake, it.next_send);
                if (bug != .retry_after_retention) wake = @min(wake, it.t0 +| self.limits.retention);
            }
            return wake;
        }

        /// Send only while the request must reach the tool before the tool forgets the key.
        fn transmit(self: *Self, it: *Intent) !void {
            const now = self.env.now();
            const flight = if (bug == .ignore_flight_bound) 0 else self.limits.max_flight;
            if (bug != .retry_after_retention and now +| flight >= it.t0 +| self.limits.retention) {
                it.next_send = never; // wait for a reply until the retention ends, then say unknown
                return;
            }
            if (bug == .new_key_on_retry and it.sent) it.key = self.env.newKey();
            it.sent = true;
            it.next_send = now + it.backoff;
            it.backoff = @min(it.backoff * 2, self.limits.retry_max);
            try self.env.send(.{ .id = it.id, .key = it.key, .sent_at = now });
        }

        /// Record first, answer second.
        fn finish(self: *Self, it: *Intent, o: Outcome) !void {
            try self.env.append(&encode(kind_intent + 1 + @backingInt(o), it.id, it.key, it.t0));
            try self.env.sync();
            it.outcome = o;
            try self.env.answer(it.id, o);
        }
    };
}
