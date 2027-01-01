const std = @import("std");
const nethernet = @import("nethernet");
const NetherNet = @import("NetherNet.zig");
const Iris = @import("Iris.zig");
const RakNet = @import("RakNet.zig");
const Notify = @import("Notify.zig");

/// One end of a link, the player or a backend. Worker only, except for the callback.
const Peer = @This();

// Long enough for a Disconnect to get out, short enough that a dead peer can't hold a slot
pub const drain_timeout_ms = 2_000;

pub const Connection = union(enum) { nethernet: *NetherNet.Connection, iris: *Iris.Channel, raknet: *RakNet.Connection };

/// What a Bedrock session has to add to its transport.
pub const Security = enum {
    /// Encrypted by the transport, and Bedrock frames go without their header
    transport,
    /// RakNet carries plain bytes, so Bedrock's own encryption runs on top
    bedrock,
    /// Backends that turned encryption off
    none,
};

connection: Connection,
// At least what the transport has queued to send; only refreshed near the mark
buffered_bound: usize = 0,
closing_since_ms: ?u64 = null,
shutting_down: bool = false,

pub fn init(connection: *NetherNet.Connection) Peer {
    return .{ .connection = .{ .nethernet = connection } };
}

/// Runs `notify` on native threads whenever there is something to read, it closed, or sends drained.
pub fn watch(self: *Peer, notify: Notify) void {
    switch (self.connection) {
        .iris => {},
        .raknet => |connection| connection.setCallback(notify),
        .nethernet => |connection| connection.setCallback(.{ .context = notify.context, .call = notify.call }),
    }
}

pub fn destroy(self: *Peer) void {
    switch (self.connection) {
        .iris => |channel| channel.destroy(),
        .raknet => |connection| connection.destroy(),
        .nethernet => |connection| {
            connection.setCallback(null);
            connection.destroy();
        },
    }
}

pub fn open(self: *const Peer) bool {
    return self.closing_since_ms == null and self.connected();
}

pub fn connected(self: *const Peer) bool {
    return switch (self.connection) {
        .iris => |channel| channel.failure == null,
        .raknet => |connection| connection.connected(),
        .nethernet => |connection| connection.state() == .connected,
    };
}

pub fn send(self: *Peer, bytes: []const u8) !void {
    try self.sendAs(bytes, .reliable);
}

pub fn sendAs(self: *Peer, bytes: []const u8, reliability: nethernet.Reliability) !void {
    if (self.closing_since_ms != null) return error.ConnectionClosed;
    switch (self.connection) {
        .iris => |channel| {
            if (reliability != .reliable) return error.UnsupportedReliability;
            return channel.send(bytes) catch return error.BackendClosed;
        },
        .raknet => |connection| {
            if (reliability != .reliable) return error.UnsupportedReliability;
            try connection.send(bytes);
        },
        .nethernet => |connection| connection.send(bytes, reliability) catch |err| {
            connection.close();
            return err;
        },
    }
    self.buffered_bound +|= sendQueueBound(bytes.len, reliability);
}

fn sendQueueBound(len: usize, reliability: nethernet.Reliability) usize {
    // Each reliable segment carries a byte of framing. The negotiated segment size is peer-specific.
    const headers = if (reliability == .reliable) @max(1, @min(len, nethernet.framing.maximum_segments)) else 1;
    return len +| headers;
}

/// Borrowed until the next call. Null when nothing is waiting.
pub fn next(self: *Peer) !?NetherNet.Message {
    switch (self.connection) {
        .iris => |channel| return channel.next(),
        .raknet => |connection| return .{ .reliability = .reliable, .data = try connection.next() orelse return null },
        .nethernet => |connection| while (try connection.poll()) |event| switch (event) {
            .message => |message| return message,
            .signal => {},
        },
    }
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
    self.buffered_bound = switch (self.connection) {
        .iris => unreachable,
        .raknet => |connection| connection.bufferedAmount(),
        .nethernet => |connection| connection.bufferedAmount() catch return false,
    };
    return self.buffered_bound >= mark;
}

pub fn buffered(self: *Peer) usize {
    if (self.connection == .iris) return self.connection.iris.buffered();
    // Nothing went out since the queue was last seen empty, so an idle peer costs no native call
    if (self.buffered_bound == 0) return 0;
    self.buffered_bound = switch (self.connection) {
        .iris => unreachable,
        .raknet => |connection| connection.bufferedAmount(),
        .nethernet => |connection| connection.bufferedAmount() catch 0,
    };
    return self.buffered_bound;
}

/// Sent but not acknowledged. Iris has no such count.
pub fn unacked(self: *Peer) usize {
    return switch (self.connection) {
        .iris => 0,
        .raknet => |connection| connection.unackedAmount(),
        .nethernet => |connection| connection.unackedAmount(),
    };
}

// SCTP takes whole messages from the send queue, so on a slow link only the unacknowledged count shows each ack
pub fn outstanding(self: *Peer) usize {
    if (@hasDecl(NetherNet.Connection, "outstandingAmount") and self.connection == .nethernet) return self.connection.nethernet.outstandingAmount();
    return self.buffered() +| self.unacked();
}

/// The key a backend has to prove in the encryption handshake, for transports that can't check it themselves.
pub fn pinnedKey(self: *const Peer) ?NetherNet.PublicKey {
    return if (self.connection == .raknet) self.connection.raknet.pinned_key else null;
}

pub fn security(self: *const Peer) Security {
    return switch (self.connection) {
        .iris, .nethernet => .transport,
        .raknet => |connection| if (connection.encrypted) .bedrock else .none,
    };
}

/// Tells two connections of one player's backend apart.
pub fn token(self: *const Peer) usize {
    return switch (self.connection) {
        inline else => |connection| @intFromPtr(connection),
    };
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
    if (self.connection == .raknet) {
        const connection = self.connection.raknet;
        // RakNet drains its own queue before it says goodbye
        if (!self.shutting_down) connection.shutdown();
        self.shutting_down = true;
        return now_ms -| since >= drain_timeout_ms or !connection.connected();
    }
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

/// Where the player is, if the transport can tell.
pub fn address(self: *const Peer) ?std.Io.net.IpAddress {
    return switch (self.connection) {
        .iris => null,
        .raknet => |connection| connection.address,
        .nethernet => |connection| NetherNet.remoteAddress(connection),
    };
}

/// The key the transport itself proved. RakNet proves none, the encryption handshake does that.
pub fn identityKey(self: *const Peer) ?NetherNet.PublicKey {
    return switch (self.connection) {
        .raknet => null,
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
