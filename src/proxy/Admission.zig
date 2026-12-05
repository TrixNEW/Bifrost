const std = @import("std");
const Guard = @import("Guard.zig");
const Rate = @import("Rate.zig");
const abi = @import("../plugin/abi.zig");
const Plugins = @import("../plugin/Plugins.zig");
const IpAddress = std.Io.net.IpAddress;

/// Who gets a session, shared by every worker. Hard caps always hold; the abuse scores and the pressure level
/// only refuse anyone in enforce mode.
const Admission = @This();

pub const Refusal = error{ ServerFull, TooManyFromAddress, TooManyPending, TooManyPendingFromAddress, AddressBlocked, Overloaded };
pub const Reason = enum { server_full, address_full, pending_full, address_pending, blocked, overloaded };
pub const Level = Guard.Level;
pub const Mode = enum(u8) { off, monitor, enforce };
pub const Cause = enum(u8) { none, pending, workers, queues, failures, signaling };
/// How a session that never got past login ended, `passed` for one that did.
pub const Exit = enum { passed, neutral, incomplete, failed };
pub const Owner = struct { worker: u32, link: u64 };

pub const Evictor = struct {
    context: *anyopaque,
    evict: *const fn (context: *anyopaque, owner: Owner) void,
};

pub const Options = struct {
    players: u32,
    per_address: u32 = 0,
    pending: u32 = std.math.maxInt(u32),
    pending_per_address: u32 = 0,
    mode: Mode = .off,
    block_ms: u32 = 60_000,
    new_addresses_per_second: u32 = 8,
};

const Count = struct { players: u32 = 0, pending: u32 = 0 };

pub const Counters = struct {
    admitted: std.atomic.Value(u64) = .init(0),
    refused: std.EnumArray(Reason, std.atomic.Value(u64)) = .initFill(.init(0)),
    would_refuse: std.atomic.Value(u64) = .init(0),
    blocks: std.atomic.Value(u64) = .init(0),
    passed: std.atomic.Value(u64) = .init(0),
    verified: std.atomic.Value(u64) = .init(0),
    incomplete: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(u64) = .init(0),
    displaced: std.atomic.Value(u64) = .init(0),
};

gpa: std.mem.Allocator,
limit: u32,
per_address: u32,
pending_limit: u32,
pending_per_address: u32,
mode: Mode,
active: std.atomic.Value(u32) = .init(0),
pending: std.atomic.Value(u32) = .init(0),
hostname_dials: std.atomic.Value(u32) = .init(0),
level: std.atomic.Value(Level) = .init(.normal),
cause: std.atomic.Value(Cause) = .init(.none),
census: struct {
    tracked: std.atomic.Value(u32) = .init(0),
    blocked: std.atomic.Value(u32) = .init(0),
    trusted: std.atomic.Value(u32) = .init(0),
} = .{},
counters: Counters = .{},
evictor: ?Evictor = null,
// ponytail: one mutex for every accept; joins arrive after a WebRTC handshake each, far below what it can take
mutex: std.Io.Mutex = .init,
by_address: std.AutoArrayHashMapUnmanaged(Guard.Key, Count) = .empty,
accounts: std.AutoHashMapUnmanaged(u64, Owner) = .empty,
guard: ?Guard = null,
newcomers: Rate,

pub fn init(gpa: std.mem.Allocator, io: std.Io, options: Options) error{OutOfMemory}!Admission {
    var self: Admission = .{
        .gpa = gpa,
        .limit = options.players,
        .per_address = options.per_address,
        .pending_limit = @min(options.pending, options.players),
        .pending_per_address = options.pending_per_address,
        .mode = options.mode,
        .newcomers = .init(options.new_addresses_per_second, 2 * @as(u64, options.new_addresses_per_second)),
    };
    errdefer self.deinit();
    // Every entry holds a player, so neither map grows while players connect
    try self.by_address.ensureTotalCapacity(gpa, options.players);
    try self.accounts.ensureTotalCapacity(gpa, options.players);
    if (options.mode != .off) self.guard = try .init(gpa, io, options.block_ms);
    return self;
}

pub fn deinit(self: *Admission) void {
    std.debug.assert(self.hostname_dials.load(.monotonic) == 0);
    self.by_address.deinit(self.gpa);
    self.accounts.deinit(self.gpa);
    if (self.guard) |*guard| guard.deinit(self.gpa);
}

pub fn enter(self: *Admission, io: std.Io, address: IpAddress, now_ms: u64) Refusal!void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    const reason = self.admit(address, now_ms) orelse {
        _ = self.counters.admitted.fetchAdd(1, .monotonic);
        return;
    };
    _ = self.counters.refused.getPtr(reason).fetchAdd(1, .monotonic);
    return switch (reason) {
        .server_full => error.ServerFull,
        .address_full => error.TooManyFromAddress,
        .pending_full => error.TooManyPending,
        .address_pending => error.TooManyPendingFromAddress,
        .blocked => error.AddressBlocked,
        .overloaded => error.Overloaded,
    };
}

fn admit(self: *Admission, address: IpAddress, now_ms: u64) ?Reason {
    const bucket = key(address);
    const exempt = shared(address);
    const level = self.level.load(.monotonic);
    const pending = self.pending.load(.monotonic);
    var trusted = loopback(address);
    if (self.guard) |*guard| {
        var verdict: ?Reason = null;
        if (!exempt) {
            trusted = guard.trusted(bucket, now_ms);
            if (guard.blocked(bucket, now_ms)) verdict = .blocked;
            if (guard.strike(bucket, .attempt, level, now_ms)) _ = self.counters.blocks.fetchAdd(1, .monotonic);
        }
        // Players who verified recently keep the other half and skip the trickle new addresses get
        if (verdict == null and level == .severe and !trusted and (pending >= self.pending_limit / 2 or !self.newcomers.take(now_ms, 1)))
            verdict = .overloaded;
        if (verdict) |reason| {
            if (self.mode == .enforce) return reason;
            _ = self.counters.would_refuse.fetchAdd(1, .monotonic);
        }
    }

    if (self.active.load(.monotonic) >= self.limit) return .server_full;
    if (pending >= self.pending_limit) return .pending_full;
    const count = self.by_address.get(bucket) orelse Count{};
    if (self.per_address != 0 and !unknown(address) and count.players >= self.per_address) return .address_full;
    if (self.pending_per_address != 0 and !exempt) {
        if (count.pending >= self.pending_per_address) return .address_pending;
        if (count.pending >= pendingShare(self.pending_per_address, level, trusted) and self.mode != .off) {
            if (self.mode == .enforce) return .address_pending;
            _ = self.counters.would_refuse.fetchAdd(1, .monotonic);
        }
    }

    const entry = self.by_address.getOrPutAssumeCapacity(bucket);
    if (!entry.found_existing) entry.value_ptr.* = .{};
    entry.value_ptr.players += 1;
    entry.value_ptr.pending += 1;
    self.pending.store(pending + 1, .monotonic);
    self.active.store(self.active.load(.monotonic) + 1, .monotonic);
    return null;
}

fn pendingShare(limit: u32, level: Level, trusted: bool) u32 {
    const shift: u5 = switch (level) {
        .normal => 0,
        .elevated => 1,
        .severe => if (trusted) 1 else 2,
    };
    return @max(1, limit >> shift);
}

/// The session got through login. Only a login Microsoft vouched for earns its address any trust.
pub fn passed(self: *Admission, io: std.Io, address: IpAddress, verified: bool, now_ms: u64) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    const bucket = key(address);
    self.by_address.getPtr(bucket).?.pending -= 1;
    self.pending.store(self.pending.load(.monotonic) - 1, .monotonic);
    _ = self.counters.passed.fetchAdd(1, .monotonic);
    if (!verified) return;
    _ = self.counters.verified.fetchAdd(1, .monotonic);
    if (self.guard) |*guard| if (!shared(address)) guard.verified(bucket, now_ms);
}

pub fn leave(self: *Admission, io: std.Io, address: IpAddress, exit: Exit, now_ms: u64) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    const bucket = key(address);
    const entry = self.by_address.getEntry(bucket).?;
    entry.value_ptr.players -= 1;
    if (exit != .passed) {
        entry.value_ptr.pending -= 1;
        self.pending.store(self.pending.load(.monotonic) - 1, .monotonic);
    }
    if (entry.value_ptr.players == 0) _ = self.by_address.swapRemove(bucket);
    self.active.store(self.active.load(.monotonic) - 1, .monotonic);

    const strike: Guard.Strike = switch (exit) {
        .passed, .neutral => return,
        .incomplete => .incomplete,
        .failed => .failed,
    };
    _ = (if (strike == .failed) &self.counters.failed else &self.counters.incomplete).fetchAdd(1, .monotonic);
    if (self.guard) |*guard| if (!shared(address)) {
        if (guard.strike(bucket, strike, self.level.load(.monotonic), now_ms)) _ = self.counters.blocks.fetchAdd(1, .monotonic);
    };
}

/// Records which session holds a verified account, and ends the one that held it before.
pub fn claimAccount(self: *Admission, io: std.Io, xuid: u64, owner: Owner) void {
    const previous = previous: {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const result = self.accounts.fetchPutAssumeCapacity(xuid, owner) orelse return;
        break :previous result.value;
    };
    _ = self.counters.displaced.fetchAdd(1, .monotonic);
    if (self.evictor) |evictor| evictor.evict(evictor.context, previous);
}

pub fn releaseAccount(self: *Admission, io: std.Io, xuid: u64, owner: Owner) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    const held = self.accounts.get(xuid) orelse return;
    if (std.meta.eql(held, owner)) _ = self.accounts.remove(xuid);
}

/// Refreshes the address counts that stats and plugins read without the lock.
pub fn refresh(self: *Admission, io: std.Io, now_ms: u64) void {
    const census = census: {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const guard = if (self.guard) |*guard| guard else return;
        break :census guard.census(now_ms);
    };
    self.census.tracked.store(census.tracked, .monotonic);
    self.census.blocked.store(census.blocked, .monotonic);
    self.census.trusted.store(census.trusted, .monotonic);
}

pub fn security(self: *Admission) Plugins.Security {
    return .{ .context = self, .read = readSecurity };
}

fn readSecurity(context: *anyopaque, out: *abi.SecurityStats) void {
    const self: *Admission = @ptrCast(@alignCast(context));
    const counters = &self.counters;
    var refused: u64 = 0;
    for (std.enums.values(Reason)) |reason| refused += counters.refused.getPtrConst(reason).load(.monotonic);
    out.* = .{
        .level = @fromBackingInt(@intCast(@backingInt(self.level.load(.monotonic)))),
        .mode = @fromBackingInt(@intCast(@backingInt(self.mode))),
        .cause = @fromBackingInt(@intCast(@backingInt(self.cause.load(.monotonic)))),
        .players = self.active.load(.monotonic),
        .pending_logins = self.pending.load(.monotonic),
        .max_pending_logins = self.pending_limit,
        .tracked_addresses = self.census.tracked.load(.monotonic),
        .blocked_addresses = self.census.blocked.load(.monotonic),
        .trusted_addresses = self.census.trusted.load(.monotonic),
        .admitted = counters.admitted.load(.monotonic),
        .refused = refused,
        .refused_blocked = counters.refused.getPtrConst(.blocked).load(.monotonic),
        .refused_overloaded = counters.refused.getPtrConst(.overloaded).load(.monotonic),
        .refused_pending = counters.refused.getPtrConst(.pending_full).load(.monotonic) + counters.refused.getPtrConst(.address_pending).load(.monotonic),
        .would_refuse = counters.would_refuse.load(.monotonic),
        .logins_passed = counters.passed.load(.monotonic),
        .logins_verified = counters.verified.load(.monotonic),
        .incomplete_logins = counters.incomplete.load(.monotonic),
        .failed_logins = counters.failed.load(.monotonic),
        .blocks = counters.blocks.load(.monotonic),
        .displaced_sessions = counters.displaced.load(.monotonic),
    };
}

/// The shorter login deadline enforce mode gives sessions that haven't proven anything yet.
pub fn loginDeadline(self: *const Admission, configured_ms: u32) u32 {
    if (self.mode != .enforce) return configured_ms;
    return switch (self.level.load(.monotonic)) {
        .normal => configured_ms,
        .elevated => @min(configured_ms, 20_000),
        .severe => @min(configured_ms, 10_000),
    };
}

// Same rule as NetherNet's own signaling limits: local tools and test rigs share loopback
pub fn loopback(address: IpAddress) bool {
    return switch (address) {
        .ip4 => |ip4| ip4.bytes[0] == 127,
        .ip6 => |ip6| std.mem.eql(u8, &ip6.bytes, &(@as([15]u8, @splat(0)) ++ [_]u8{1})) or
            (std.mem.startsWith(u8, &ip6.bytes, &mapped_prefix) and ip6.bytes[12] == 127),
    };
}

// Players ICE couldn't place, counted together in one bucket
fn unknown(address: IpAddress) bool {
    return std.mem.allEqual(u8, &rawKey(address), 0) or std.mem.eql(u8, &rawKey(address), &rawKey(.{ .ip4 = .unspecified(0) }));
}

// Scores and per-address caps would lump everyone behind these together
fn shared(address: IpAddress) bool {
    return loopback(address) or unknown(address);
}

const mapped_prefix = @as([10]u8, @splat(0)) ++ [_]u8{ 0xff, 0xff };

fn key(address: IpAddress) Guard.Key {
    return if (unknown(address)) @splat(0) else rawKey(address);
}

// IPv6 counts per /64, since one subscriber is handed a whole /64 to pick addresses from
fn rawKey(address: IpAddress) Guard.Key {
    return switch (address) {
        .ip4 => |ip4| mapped_prefix ++ ip4.bytes,
        .ip6 => |ip6| if (std.mem.startsWith(u8, &ip6.bytes, &mapped_prefix)) ip6.bytes else ip6.bytes[0..8].* ++ @as([8]u8, @splat(0)),
    };
}

fn at(a: u8, b: u8, c: u8, d: u8) IpAddress {
    return .{ .ip4 = .{ .bytes = .{ a, b, c, d }, .port = 1 } };
}

test "never admits past the global limit" {
    const io = std.testing.io;
    var admission: Admission = try .init(std.testing.allocator, io, .{ .players = 2 });
    defer admission.deinit();
    const player: IpAddress = .{ .ip4 = .loopback(1) };
    try admission.enter(io, player, 0);
    try admission.enter(io, player, 0);
    try std.testing.expectError(error.ServerFull, admission.enter(io, player, 0));
    admission.leave(io, player, .neutral, 0);
    try admission.enter(io, player, 0);
}

test "caps players per address, ignoring the port" {
    const io = std.testing.io;
    var admission: Admission = try .init(std.testing.allocator, io, .{ .players = 10, .per_address = 2 });
    defer admission.deinit();
    const home = at(10, 0, 0, 1);
    var same_home = at(10, 0, 0, 1);
    same_home.setPort(2);
    const elsewhere = at(10, 0, 0, 2);

    try admission.enter(io, home, 0);
    try admission.enter(io, same_home, 0);
    try std.testing.expectError(error.TooManyFromAddress, admission.enter(io, home, 0));
    try admission.enter(io, elsewhere, 0);
    admission.leave(io, home, .neutral, 0);
    try admission.enter(io, same_home, 0);

    for (0..2) |_| admission.leave(io, home, .neutral, 0);
    admission.leave(io, elsewhere, .neutral, 0);
    try std.testing.expectEqual(@as(usize, 0), admission.by_address.count());
    try std.testing.expectEqual(@as(u32, 0), admission.active.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), admission.pending.load(.monotonic));
}

test "IPv6 players share their /64, while mapped IPv4 stays per address" {
    const io = std.testing.io;
    var admission: Admission = try .init(std.testing.allocator, io, .{ .players = 10, .per_address = 1 });
    defer admission.deinit();
    const home = try IpAddress.parseLiteral("[2001:db8:1:2::1]:1");
    const same_home = try IpAddress.parseLiteral("[2001:db8:1:2:aaaa:bbbb:cccc:dddd]:2");
    const neighbour = try IpAddress.parseLiteral("[2001:db8:1:3::1]:1");
    const mapped = try IpAddress.parseLiteral("[::ffff:10.0.0.1]:1");
    const mapped_elsewhere = try IpAddress.parseLiteral("[::ffff:10.0.0.2]:1");

    try admission.enter(io, home, 0);
    try std.testing.expectError(error.TooManyFromAddress, admission.enter(io, same_home, 0));
    try admission.enter(io, neighbour, 0);
    try admission.enter(io, mapped, 0);
    try admission.enter(io, mapped_elsewhere, 0);
    try std.testing.expectError(error.TooManyFromAddress, admission.enter(io, at(10, 0, 0, 1), 0));
    for ([_]IpAddress{ same_home, neighbour, mapped, mapped_elsewhere }) |player| admission.leave(io, player, .neutral, 0);
    try std.testing.expectEqual(@as(usize, 0), admission.by_address.count());
}

test "players without a known address are only held to the global limits" {
    const io = std.testing.io;
    var admission: Admission = try .init(std.testing.allocator, io, .{ .players = 3, .per_address = 1, .pending_per_address = 1, .mode = .enforce });
    defer admission.deinit();
    const nowhere: IpAddress = .{ .ip4 = .unspecified(0) };
    for (0..3) |_| try admission.enter(io, nowhere, 0);
    try std.testing.expectError(error.ServerFull, admission.enter(io, nowhere, 0));
    for (0..3) |_| admission.leave(io, nowhere, .failed, 0);
    try std.testing.expectEqual(@as(u32, 0), admission.guard.?.census(0).tracked);
    try std.testing.expectEqual(@as(u32, 0), admission.active.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), admission.by_address.count());
}

test "unverified sessions are capped globally and per address, loopback aside" {
    const io = std.testing.io;
    var admission: Admission = try .init(std.testing.allocator, io, .{ .players = 10, .pending = 3, .pending_per_address = 2 });
    defer admission.deinit();
    const home = at(10, 0, 0, 1);
    const nowhere: IpAddress = .{ .ip4 = .unspecified(0) };
    const local: IpAddress = .{ .ip4 = .loopback(5) };

    try admission.enter(io, home, 0);
    try admission.enter(io, home, 0);
    try std.testing.expectError(error.TooManyPendingFromAddress, admission.enter(io, home, 0));
    admission.passed(io, home, true, 0);
    try admission.enter(io, home, 0);

    try admission.enter(io, nowhere, 0);
    try std.testing.expectError(error.TooManyPending, admission.enter(io, local, 0));
    admission.passed(io, nowhere, false, 0);
    try admission.enter(io, local, 0);
    try std.testing.expectEqual(@as(u32, 3), admission.pending.load(.monotonic));

    admission.leave(io, home, .passed, 0);
    admission.leave(io, home, .incomplete, 0);
    admission.leave(io, home, .failed, 0);
    admission.leave(io, nowhere, .passed, 0);
    admission.leave(io, local, .neutral, 0);
    try std.testing.expectEqual(@as(u32, 0), admission.pending.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), admission.active.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), admission.by_address.count());
    try std.testing.expectEqual(@as(u64, 1), admission.counters.failed.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), admission.counters.incomplete.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 2), admission.counters.refused.getPtrConst(.address_pending).load(.monotonic) + admission.counters.refused.getPtrConst(.pending_full).load(.monotonic));
}

test "an address that keeps failing is blocked only in enforce mode" {
    const io = std.testing.io;
    inline for (.{ Mode.monitor, Mode.enforce }) |mode| {
        var admission: Admission = try .init(std.testing.allocator, io, .{ .players = 10, .mode = mode, .block_ms = 5_000 });
        defer admission.deinit();
        const bad = at(198, 51, 100, 7);
        const good = at(198, 51, 100, 8);
        var refused: ?usize = null;
        for (0..10) |i| {
            admission.enter(io, bad, 1_000) catch |err| {
                try std.testing.expectEqual(error.AddressBlocked, err);
                refused = i;
                break;
            };
            admission.leave(io, bad, .failed, 1_000);
        }
        try admission.enter(io, good, 1_000);
        admission.leave(io, good, .neutral, 1_000);
        admission.refresh(io, 1_000);
        try std.testing.expectEqual(@as(u32, 1), admission.census.blocked.load(.monotonic));
        if (mode == .enforce) {
            try std.testing.expectEqual(@as(?usize, 4), refused);
            try admission.enter(io, bad, 6_000);
            admission.leave(io, bad, .neutral, 6_000);
        } else {
            try std.testing.expectEqual(@as(?usize, null), refused);
            try std.testing.expect(admission.counters.would_refuse.load(.monotonic) > 0);
        }
    }
}

test "under severe pressure new addresses trickle in while verified ones keep coming" {
    const io = std.testing.io;
    var admission: Admission = try .init(std.testing.allocator, io, .{ .players = 100, .mode = .enforce, .new_addresses_per_second = 2 });
    defer admission.deinit();
    const regular = at(203, 0, 113, 1);
    try admission.enter(io, regular, 1_000);
    admission.passed(io, regular, true, 1_000);
    admission.level.store(.severe, .monotonic);

    var admitted: usize = 0;
    for (0..20) |i| {
        if (admission.enter(io, at(192, 0, 2, @intCast(i)), 1_000)) |_| {
            admitted += 1;
        } else |err| try std.testing.expectEqual(error.Overloaded, err);
    }
    try std.testing.expectEqual(@as(usize, 4), admitted);
    for (0..10) |_| try admission.enter(io, regular, 1_000);
    try std.testing.expectEqual(@as(u32, 10_000), admission.loginDeadline(30_000));
}

test "a verified account held elsewhere is handed over" {
    const io = std.testing.io;
    const Evicted = struct {
        var last: ?Owner = null;
        fn evict(_: *anyopaque, owner: Owner) void {
            last = owner;
        }
    };
    var admission: Admission = try .init(std.testing.allocator, io, .{ .players = 4 });
    defer admission.deinit();
    var context: u8 = 0;
    admission.evictor = .{ .context = &context, .evict = Evicted.evict };
    const first: Owner = .{ .worker = 0, .link = 1 };
    const second: Owner = .{ .worker = 1, .link = 2 };
    admission.claimAccount(io, 2535400000000001, first);
    try std.testing.expectEqual(@as(?Owner, null), Evicted.last);
    admission.claimAccount(io, 2535400000000001, second);
    try std.testing.expectEqual(@as(?Owner, first), Evicted.last);
    admission.releaseAccount(io, 2535400000000001, first);
    try std.testing.expectEqual(second, admission.accounts.get(2535400000000001).?);
    admission.releaseAccount(io, 2535400000000001, second);
    try std.testing.expectEqual(@as(usize, 0), admission.accounts.count());
}

test "admitting never allocates" {
    const io = std.testing.io;
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var admission: Admission = try .init(failing.allocator(), io, .{ .players = 64, .per_address = 1, .pending_per_address = 1, .mode = .enforce });
    defer admission.deinit();
    failing.fail_index = failing.alloc_index;
    for (0..64) |i| try admission.enter(io, at(10, 0, 0, @intCast(i)), 0);
    for (0..64) |i| admission.claimAccount(io, i, .{ .worker = 0, .link = i });
    for (0..64) |i| admission.passed(io, at(10, 0, 0, @intCast(i)), true, 0);
    for (0..64) |i| admission.leave(io, at(10, 0, 0, @intCast(i)), .passed, 0);
}
