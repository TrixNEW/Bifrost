const std = @import("std");
const Admission = @import("Admission.zig");

/// Turns a second of pressure signals into a protection level. Rises only once pressure holds for a moment, and
/// steps back down one level per quiet `recovery_ms`, so a burst can't make it flap.
const Protection = @This();

pub const Level = Admission.Level;
pub const Cause = Admission.Cause;

/// One interval's worth of signals. Ratios are per mille of their limit.
pub const Sample = struct {
    attempts: u64 = 0,
    passed: u64 = 0,
    failures: u64 = 0,
    signaling_rejections: u64 = 0,
    pending: u32 = 0,
    busy: u32 = 0,
    queued: u32 = 0,
};

pub const Change = struct { level: Level, previous: Level, cause: Cause };

const confirm_samples = 2;

recovery_ms: u64,
level: Level = .normal,
cause: Cause = .none,
streak: u8 = 0,
calm_since_ms: ?u64 = null,

pub fn assess(sample: Sample) struct { Level, Cause } {
    const severe: Cause = if (sample.pending >= 900)
        .pending
    else if (sample.busy >= 900)
        .workers
    else if (sample.queued >= 900)
        .queues
    else if (sample.failures >= 50 and sample.failures > 9 * sample.passed)
        .failures
    else if (sample.signaling_rejections >= 200)
        .signaling
    else
        .none;
    if (severe != .none) return .{ .severe, severe };
    // Connection volume alone never counts: a reconnect wave of real players logs in, and an attack doesn't
    const elevated: Cause = if (sample.pending >= 600)
        .pending
    else if (sample.busy >= 700)
        .workers
    else if (sample.queued >= 700)
        .queues
    else if (sample.failures >= 10 and sample.failures > 2 * sample.passed)
        .failures
    else if (sample.signaling_rejections >= 50)
        .signaling
    else
        .none;
    return if (elevated != .none) .{ .elevated, elevated } else .{ .normal, .none };
}

pub fn update(self: *Protection, sample: Sample, now_ms: u64) ?Change {
    const target, const cause = assess(sample);
    const previous = self.level;
    if (@backingInt(target) > @backingInt(self.level)) {
        self.calm_since_ms = null;
        self.streak +|= 1;
        if (self.streak < confirm_samples) return null;
        self.streak = 0;
        self.level = target;
        self.cause = cause;
        return .{ .level = target, .previous = previous, .cause = cause };
    }
    self.streak = 0;
    if (target == self.level) {
        self.calm_since_ms = null;
        return null;
    }
    const since = self.calm_since_ms orelse {
        self.calm_since_ms = now_ms;
        return null;
    };
    if (now_ms -| since < self.recovery_ms) return null;
    self.level = @fromBackingInt(@intCast(@backingInt(self.level) - 1));
    self.calm_since_ms = if (self.level == target) null else now_ms;
    self.cause = if (self.level == .normal) .none else self.cause;
    return .{ .level = self.level, .previous = previous, .cause = self.cause };
}

test "a wave of players who log in stays normal" {
    var protection: Protection = .{ .recovery_ms = 30_000 };
    for (0..30) |i| try std.testing.expectEqual(@as(?Change, null), protection.update(.{ .attempts = 2000, .passed = 1900, .failures = 100 }, i * 1000));
}

test "pressure has to hold before the level rises, and it falls one step per recovery" {
    var protection: Protection = .{ .recovery_ms = 10_000 };
    const flood: Sample = .{ .attempts = 500, .failures = 400, .passed = 5 };
    try std.testing.expectEqual(@as(?Change, null), protection.update(flood, 0));
    try std.testing.expectEqual(@as(?Change, null), protection.update(.{}, 1_000));
    try std.testing.expectEqual(@as(?Change, null), protection.update(flood, 2_000));
    const raised = protection.update(flood, 3_000).?;
    try std.testing.expectEqual(Level.severe, raised.level);
    try std.testing.expectEqual(Cause.failures, raised.cause);

    var now: u64 = 4_000;
    // A brief lull followed by more of the same restarts the recovery clock
    try std.testing.expectEqual(@as(?Change, null), protection.update(.{}, now));
    now += 9_000;
    try std.testing.expectEqual(@as(?Change, null), protection.update(flood, now));
    var steps: [2]Change = undefined;
    var taken: usize = 0;
    while (taken < 2) : (now += 1_000) {
        if (protection.update(.{}, now)) |change| {
            steps[taken] = change;
            taken += 1;
        }
    }
    try std.testing.expectEqual(Level.elevated, steps[0].level);
    try std.testing.expectEqual(Level.normal, steps[1].level);
    try std.testing.expectEqual(Cause.none, steps[1].cause);
}

test "resource pressure raises the level even when every login succeeds" {
    try std.testing.expectEqual(Level.severe, assess(.{ .busy = 950, .passed = 10 })[0]);
    try std.testing.expectEqual(Level.elevated, assess(.{ .pending = 650 })[0]);
    try std.testing.expectEqual(Level.elevated, assess(.{ .queued = 750 })[0]);
    try std.testing.expectEqual(Level.elevated, assess(.{ .signaling_rejections = 60 })[0]);
    try std.testing.expectEqual(Level.normal, assess(.{ .failures = 9 })[0]);
}
