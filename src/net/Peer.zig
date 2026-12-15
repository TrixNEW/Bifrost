const std = @import("std");
const nethernet = @import("nethernet");
const NetherNet = @import("NetherNet.zig");
const Iris = @import("Iris.zig");
const Notify = @import("Notify.zig");

/// One end of a link, the player or a backend. Worker only, except for the callback.
const Peer = @This();

// Long enough for a Disconnect to get out, short enough that a dead peer can't hold a slot
pub const drain_timeout_ms = 2_000;

connection: union(enum) { nethernet: *NetherNet.Connection, iris: *Iris.Channel },
// At least what libdatachannel has queued to send; only refreshed near the mark
buffered_bound: usize = 0,
closing_since_ms: ?u64 = null,
shutting_down: bool = false,

pub fn init(connection: *NetherNet.Connection) Peer {
    return .{ .connection = .{ .nethernet = connection } };
}

/// Runs `notify` on native threads whenever there is something to read, it closed, or sends drained.
pub fn watch(self: *Peer, notify: Notify) void {
    if (self.connection == .iris) return;
    self.connection.nethernet.setCallback(.{ .context = notify.context, .call = notify.call });
}

pub fn destroy(self: *Peer) void {
    if (self.connection == .iris) return self.connection.iris.destroy();
    self.connection.nethernet.setCallback(null);
    self.connection.nethernet.destroy();
}

pub fn open(self: *const Peer) bool {
    return self.closing_since_ms == null and self.connected();
}

pub fn connected(self: *const Peer) bool {
    if (self.connection == .iris) return self.connection.iris.failure == null;
    return self.connection.nethernet.state() == .connected;
}

pub fn send(self: *Peer, bytes: []const u8) !void {
    try self.sendAs(bytes, .reliable);
}

pub fn sendAs(self: *Peer, bytes: []const u8, reliability: nethernet.Reliability) !void {
    if (self.closing_since_ms != null) return error.ConnectionClosed;
    if (self.connection == .iris) {
        if (reliability != .reliable) return error.UnsupportedReliability;
        return self.connection.iris.send(bytes) catch return error.BackendClosed;
    }
    self.connection.nethernet.send(bytes, reliability) catch |err| {
        self.connection.nethernet.close();
        return err;
    };
    self.buffered_bound +|= sendQueueBound(bytes.len, reliability);
}

fn sendQueueBound(len: usize, reliability: nethernet.Reliability) usize {
    // Each reliable segment carries a byte of framing. The negotiated segment size is peer-specific.
    const headers = if (reliability == .reliable) @max(1, @min(len, nethernet.framing.maximum_segments)) else 1;
    return len +| headers;
}

/// Borrowed until the next call. Null when nothing is waiting.
pub fn next(self: *Peer) !?NetherNet.Message {
    if (self.connection == .iris) return self.connection.iris.next();
    while (try self.connection.nethernet.poll()) |event| switch (event) {
        .message => |message| return message,
        .signal => {},
    };
    return null;
}

pub fn backlogged(self: *Peer, mark: usize) bool {
    if (self.connection == .iris) {
        // A redirect or kick can arrive in the same poll as the close. Let next()
        // deliver it before a failed player send tears down the session.
        const ch = self.connection.iris;
        return ch.failure != null or ch.tx.items().len != 0;
    }
    if (self.buffered_bound < mark) return false;
    self.buffered_bound = self.connection.nethernet.bufferedAmount() catch return false;
    return self.buffered_bound >= mark;
}

pub fn buffered(self: *Peer) usize {
    if (self.connection == .iris) return self.connection.iris.buffered();
    // Nothing went out since the queue was last seen empty, so an idle peer costs no native call
    if (self.buffered_bound == 0) return 0;
    self.buffered_bound = self.connection.nethernet.bufferedAmount() catch 0;
    return self.buffered_bound;
}

/// Lets queued sends drain before closing, see `drained`.
pub fn closeSoon(self: *Peer, now_ms: u64) void {
    if (self.closing_since_ms == null) self.closing_since_ms = now_ms;
}

/// True once the peer can be destroyed. Closing with data still in SCTP would abort and drop it,
/// so this waits for libdatachannel's queue and the far end's acknowledgements, then for the close.
/// Acknowledgements raise no event, so the sweep checks again.
pub fn drained(self: *Peer, now_ms: u64) bool {
    const since = self.closing_since_ms orelse return false;
    if (self.connection == .iris) return now_ms -| since >= drain_timeout_ms or self.connection.iris.drain();
    if (now_ms -| since < drain_timeout_ms) {
        if (!self.shutting_down) {
            if (self.buffered() != 0 or self.connection.nethernet.unackedAmount() != 0) return false;
            self.connection.nethernet.shutdown();
            self.shutting_down = true;
        }
        if (self.connection.nethernet.state() == .connected) return false;
    }
    self.connection.nethernet.close();
    return true;
}

pub fn identityKey(self: *const Peer) ?NetherNet.PublicKey {
    return switch (self.connection) {
        .iris => |ch| ch.backend.identity_key,
        .nethernet => |conn| conn.public_key,
    };
}

test "send backlog accounting covers empty and fragmented frames" {
    try std.testing.expectEqual(@as(usize, 1), sendQueueBound(0, .reliable));
    try std.testing.expectEqual(@as(usize, 2), sendQueueBound(1, .reliable));
    try std.testing.expectEqual(@as(usize, 1025), sendQueueBound(1024, .unreliable));
    try std.testing.expectEqual(1024 + nethernet.framing.maximum_segments, sendQueueBound(1024, .reliable));
}

test "an Iris close stops player sends before the last backend messages are consumed" {
    if (!Iris.supported) return error.SkipZigTest;
    var channel: Iris.Channel = undefined;
    channel.failure = null;
    channel.tx = .init(1, 64, null);
    channel.rx = .init(2, 64, null);
    channel.read = 0;
    defer channel.rx.deinit(std.testing.allocator);
    var peer: Peer = .{ .connection = .{ .iris = &channel } };
    try std.testing.expect(!peer.backlogged(NetherNet.backlog_bytes));
    try channel.rx.push(std.testing.allocator, "redirect");
    try channel.rx.push(std.testing.allocator, "kick");
    channel.failure = error.BackendClosed;
    try std.testing.expect(peer.backlogged(NetherNet.backlog_bytes));
    try std.testing.expectEqualStrings("redirect", (try peer.next()).?.data);
    try std.testing.expectEqualStrings("kick", (try peer.next()).?.data);
}
