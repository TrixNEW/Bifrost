const std = @import("std");

/// Per-address abuse scores in a fixed table. Not locked, Admission holds its mutex around every call.
const Guard = @This();

pub const Key = [16]u8;
pub const Strike = enum { attempt, incomplete, failed };
pub const Level = enum(u8) { normal, elevated, severe };

pub const capacity = 4096;
const ways = 8;
const sets = capacity / ways;
const decay_ms = 1_000;
const max_score = 1024;
pub const trust_ms = 30 * 60 * 1000;

const Entry = struct {
    key: Key = undefined,
    used: bool = false,
    score: u16 = 0,
    // Decay is counted from here, so it also says how recently the address showed up
    seen_ms: u64 = 0,
    blocked_until_ms: u64 = 0,
    trusted_until_ms: u64 = 0,

    fn kept(self: *const Entry, now_ms: u64) bool {
        return self.blocked_until_ms > now_ms or self.trusted_until_ms > now_ms;
    }
};

pub const Census = struct { tracked: u32 = 0, blocked: u32 = 0, trusted: u32 = 0 };

entries: []Entry,
seed: u64,
block_ms: u32,

pub fn init(gpa: std.mem.Allocator, io: std.Io, block_ms: u32) error{OutOfMemory}!Guard {
    const entries = try gpa.alloc(Entry, capacity);
    @memset(entries, .{});
    var seed: [8]u8 = undefined;
    io.random(&seed);
    return .{ .entries = entries, .seed = std.mem.readInt(u64, &seed, .little), .block_ms = block_ms };
}

pub fn deinit(self: *Guard, gpa: std.mem.Allocator) void {
    gpa.free(self.entries);
}

pub fn threshold(level: Level) u16 {
    return switch (level) {
        .normal => 32,
        .elevated => 16,
        .severe => 8,
    };
}

pub fn blocked(self: *Guard, key: Key, now_ms: u64) bool {
    const entry = self.find(key) orelse return false;
    return entry.blocked_until_ms > now_ms;
}

pub fn trusted(self: *Guard, key: Key, now_ms: u64) bool {
    const entry = self.find(key) orelse return false;
    return entry.trusted_until_ms > now_ms;
}

/// True when this strike blocked the address.
pub fn strike(self: *Guard, key: Key, kind: Strike, level: Level, now_ms: u64) bool {
    const entry = self.slot(key, now_ms);
    decay(entry, now_ms);
    const points: u16 = switch (kind) {
        .attempt => 1,
        .incomplete => 3,
        .failed => 7,
    };
    entry.score = @min(max_score, entry.score + points);
    // An address players verify from keeps the normal bar, so a bad client behind a shared NAT takes far longer to lock out the rest
    const bar = if (entry.trusted_until_ms > now_ms) threshold(.normal) else threshold(level);
    if (entry.score < bar or entry.blocked_until_ms > now_ms) return false;
    entry.blocked_until_ms = now_ms + self.block_ms;
    return true;
}

pub fn verified(self: *Guard, key: Key, now_ms: u64) void {
    const entry = self.slot(key, now_ms);
    decay(entry, now_ms);
    entry.score /= 2;
    entry.trusted_until_ms = now_ms + trust_ms;
}

pub fn census(self: *const Guard, now_ms: u64) Census {
    var result: Census = .{};
    for (self.entries) |*entry| {
        if (!entry.used) continue;
        result.tracked += 1;
        result.blocked += @intFromBool(entry.blocked_until_ms > now_ms);
        result.trusted += @intFromBool(entry.trusted_until_ms > now_ms);
    }
    return result;
}

fn decay(entry: *Entry, now_ms: u64) void {
    const steps = (now_ms -| entry.seen_ms) / decay_ms;
    if (steps >= entry.score) {
        entry.score = 0;
        entry.seen_ms = @max(entry.seen_ms, now_ms);
        return;
    }
    entry.score -= @intCast(steps);
    entry.seen_ms += steps * decay_ms;
}

fn set(self: *const Guard, key: Key) []Entry {
    const index = std.hash.Wyhash.hash(self.seed, &key) % sets;
    return self.entries[index * ways ..][0..ways];
}

fn find(self: *const Guard, key: Key) ?*Entry {
    for (self.set(key)) |*entry| if (entry.used and std.mem.eql(u8, &entry.key, &key)) return entry;
    return null;
}

// A full set gives up its stalest entry, sparing blocked and trusted addresses while it can
fn slot(self: *Guard, key: Key, now_ms: u64) *Entry {
    const entries = self.set(key);
    var victim = &entries[0];
    for (entries) |*entry| {
        if (!entry.used) {
            victim = entry;
            break;
        }
        if (std.mem.eql(u8, &entry.key, &key)) return entry;
        const kept = entry.kept(now_ms);
        const victim_kept = victim.kept(now_ms);
        if (kept != victim_kept) {
            if (!kept) victim = entry;
        } else if (entry.seen_ms < victim.seen_ms) victim = entry;
    }
    victim.* = .{ .key = key, .used = true, .seen_ms = now_ms };
    return victim;
}

fn testKey(i: u32) Key {
    var key: Key = @splat(0);
    std.mem.writeInt(u32, key[12..16], i, .big);
    return key;
}

test "failures block an address for a while, then it decays back" {
    var guard: Guard = try .init(std.testing.allocator, std.testing.io, 10_000);
    defer guard.deinit(std.testing.allocator);
    const key = testKey(1);
    var now: u64 = 1_000;
    var blocked_at: ?usize = null;
    for (0..8) |i| {
        _ = guard.strike(key, .attempt, .normal, now);
        if (guard.strike(key, .failed, .normal, now)) blocked_at = i;
    }
    try std.testing.expectEqual(@as(?usize, 3), blocked_at);
    try std.testing.expect(guard.blocked(key, now + 9_999));
    try std.testing.expect(!guard.blocked(key, now + 10_000));
    now += 120_000;
    try std.testing.expect(!guard.strike(key, .failed, .normal, now));
    try std.testing.expect(!guard.blocked(testKey(2), now));
}

test "pressure lowers the bar, but not for addresses players verify from" {
    var guard: Guard = try .init(std.testing.allocator, std.testing.io, 10_000);
    defer guard.deinit(std.testing.allocator);
    const shared = testKey(1);
    const stranger = testKey(2);
    guard.verified(shared, 1_000);
    try std.testing.expect(guard.trusted(shared, 1_000));
    try std.testing.expect(!guard.strike(shared, .failed, .severe, 1_000));
    try std.testing.expect(!guard.strike(stranger, .failed, .severe, 1_000));
    try std.testing.expect(guard.strike(stranger, .attempt, .severe, 1_000));
    try std.testing.expect(!guard.trusted(shared, 1_000 + trust_ms));
}

test "verified logins halve the score so legitimate reconnects never add up" {
    var guard: Guard = try .init(std.testing.allocator, std.testing.io, 10_000);
    defer guard.deinit(std.testing.allocator);
    const key = testKey(7);
    for (0..1000) |_| {
        try std.testing.expect(!guard.strike(key, .attempt, .normal, 5_000));
        guard.verified(key, 5_000);
    }
    try std.testing.expect(guard.find(key).?.score <= 1);
}

test "the table never grows and keeps blocked addresses over idle ones" {
    var guard: Guard = try .init(std.testing.allocator, std.testing.io, 60_000);
    defer guard.deinit(std.testing.allocator);
    const bad = testKey(0xffff_ffff);
    for (0..3) |_| _ = guard.strike(bad, .failed, .normal, 1_000);
    for (0..4) |_| _ = guard.strike(bad, .failed, .normal, 1_000);
    try std.testing.expect(guard.blocked(bad, 1_000));
    for (0..capacity * 4) |i| _ = guard.strike(testKey(@intCast(i)), .attempt, .normal, 2_000 + i);
    try std.testing.expect(guard.blocked(bad, 50_000));
    const counted = guard.census(50_000);
    try std.testing.expectEqual(@as(u32, capacity), counted.tracked);
    try std.testing.expectEqual(@as(u32, 1), counted.blocked);
}
