//! One writer per managed worker. Keep timings only, never payloads or identities.
const std = @import("std");
const CombatTrace = @This();
pub const capacity = 4096;
pub const Kind = enum { attack, set_actor_motion, actor_event, update_attributes };
pub const Verdict = enum { pass, cancel, replace };
pub const Entry = struct {
    kind: Kind,
    ingress_ns: u64,
    hook_ns: u64 = 0,
    verdict: Verdict = .pass,
    sent_ns: ?u64 = null,
    flush_ns: ?u64 = null,
    packet: usize,
    waiting: bool = false,
};

entries: [capacity]Entry = undefined,
total: usize = 0,
first_unsent: usize = 0,
first_unflushed: usize = 0,
ingress_ns: u64 = 0,
sent_packets: usize = 0,

pub fn create(gpa: std.mem.Allocator, enabled: bool) !?*CombatTrace {
    if (!enabled) return null;
    const self = try gpa.create(CombatTrace);
    self.* = .{};
    return self;
}

pub fn begin(self: *CombatTrace, now: u64) void {
    self.ingress_ns = now;
    self.first_unsent = self.total;
    self.sent_packets = 0;
}

pub fn record(self: *CombatTrace, kind: Kind, packet: usize) *Entry {
    const entry = &self.entries[self.total % capacity];
    self.total += 1;
    entry.* = .{ .kind = kind, .ingress_ns = self.ingress_ns, .packet = packet };
    return entry;
}

// An encoder may split a batch. Only mark packets in the successful send.
pub fn sent(self: *CombatTrace, count: usize, now: u64, iris: bool) void {
    self.sent_packets += count;
    self.first_unsent = @max(self.first_unsent, self.total -| capacity);
    while (self.first_unsent < self.total) : (self.first_unsent += 1) {
        const entry = &self.entries[self.first_unsent % capacity];
        if (entry.verdict == .cancel) continue;
        if (entry.packet >= self.sent_packets) break;
        entry.sent_ns = now;
        entry.waiting = iris;
    }
}

pub fn flushed(self: *CombatTrace, now: u64) void {
    self.first_unflushed = @max(self.first_unflushed, self.total -| capacity);
    while (self.first_unflushed < self.total) : (self.first_unflushed += 1) {
        const entry = &self.entries[self.first_unflushed % capacity];
        if (entry.waiting) entry.flush_ns = now;
    }
}

pub fn dump(self: *const CombatTrace, worker: u32) void {
    const entries = self.entries[0..@min(self.total, capacity)];
    var counts = std.enums.EnumArray(Verdict, usize).initFill(0);
    for (entries) |entry| counts.getPtr(entry.verdict).* += 1;
    std.debug.print("Combat worker={d} samples={d}/{d} pass={d} cancel={d} replace={d}\n", .{
        worker, entries.len, self.total, counts.get(.pass), counts.get(.cancel), counts.get(.replace),
    });
    var values: [capacity]u64 = undefined;
    const Stage = enum { attack_hook, attack_enqueue, enqueue_to_flush, feedback_send };
    for (std.enums.values(Stage)) |stage| {
        var n: usize = 0;
        for (entries) |entry| {
            values[n] = switch (stage) {
                .attack_hook => if (entry.kind == .attack) entry.hook_ns else continue,
                .attack_enqueue => if (entry.kind == .attack) (entry.sent_ns orelse continue) - entry.ingress_ns else continue,
                .enqueue_to_flush => (entry.flush_ns orelse continue) - entry.sent_ns.?,
                .feedback_send => if (entry.kind != .attack) (entry.sent_ns orelse continue) - entry.ingress_ns else continue,
            };
            n += 1;
        }
        if (n == 0) continue;
        std.mem.sort(u64, values[0..n], {}, std.sort.asc(u64));
        std.debug.print("Combat worker={d} {t} ns n={d} p50={d} p95={d} p99={d} max={d}\n", .{
            worker, stage, n, values[(n * 50 - 1) / 100], values[(n * 95 - 1) / 100], values[(n * 99 - 1) / 100], values[n - 1],
        });
    }
}

test "combat trace skips allocation when disabled and bounds split sends and flush timestamps" {
    const t = std.testing;
    try t.expect(try create(t.failing_allocator, false) == null);
    const trace = (try create(t.allocator, true)).?;
    defer t.allocator.destroy(trace);
    trace.begin(10);
    for (0..capacity) |_| _ = trace.record(.actor_event, 0);
    trace.begin(100);
    const attack = trace.record(.attack, 1);
    try t.expect(attack == &trace.entries[0]);
    const cancel = trace.record(.attack, 2);
    cancel.verdict = .cancel;
    trace.sent(1, 110, true);
    try t.expect(attack.sent_ns == null);
    trace.sent(1, 120, true);
    trace.flushed(130);
    trace.begin(140);
    const feedback = trace.record(.set_actor_motion, 0);
    trace.sent(1, 150, false);
    trace.flushed(160);
    try t.expectEqual(100, attack.ingress_ns);
    try t.expectEqual(120, attack.sent_ns.?);
    try t.expectEqual(130, attack.flush_ns.?);
    try t.expect(cancel.sent_ns == null and cancel.flush_ns == null);
    try t.expectEqual(150, feedback.sent_ns.?);
    try t.expect(feedback.flush_ns == null);
}
