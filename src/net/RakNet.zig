//! RakNet beside NetherNet: a listener for players and dials to backends that only speak RakNet.
//!
//! The listener runs on its own thread, so no worker's turn holds up acknowledgements. That thread and the workers
//! share the RakNet state under `Listener.mutex`; it is never held while the thread waits for the network.
const std = @import("std");
const nethernet = @import("nethernet");
const raknet = @import("raknet");
const Backend = @import("../backend/Backend.zig");
const NetherNet = @import("NetherNet.zig");
const Notify = @import("Notify.zig");
const Peer = @import("Peer.zig");

const log = @import("../log.zig").scoped(.network);
const IpAddress = std.Io.net.IpAddress;
const Mutex = std.Io.Mutex;

const max_message_bytes = NetherNet.max_message_bytes;
const backlog_bytes = NetherNet.backlog_bytes;
// Raw UDP and foreign threads, so locks shared with the listener thread block it for real instead of suspending a task
const thread_io = std.Io.Threaded.global_single_threaded.io();

// A worker's send can arm a timer earlier than the one being waited for, so waits stay well under the smallest timeout
const busy_wait_ms = 10;
const idle_wait_ms = 100;
const dialed_wait_ms = 50;
const advertise_interval_ms = 1_000;
const handshake_timeout_ms = 5_000;
const max_arrivals = 256;

const config: raknet.Config = blk: {
    var value: raknet.Config = .{};
    value.protocol.maximum_split_bytes = max_message_bytes;
    value.session.maximum_split_bytes_per_connection = 2 * max_message_bytes;
    value.session.maximum_ordered_bytes = 2 * max_message_bytes;
    // Senders stop at backlog_bytes, so even tiny messages must not run out of slots before that
    value.session.maximum_queued_outbound_packets = 256 * 1024;
    value.session.maximum_queued_outbound_bytes = backlog_bytes + 2 * max_message_bytes;
    break :blk value;
};

fn milliseconds(ms: i64) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

/// Received messages, copied by the network side and read in order by one worker.
const Inbox = struct {
    const pause_bytes = 1024 * 1024;
    const pause_messages = 4 * 1024;
    // What can still follow a pause: everything one connection may have waiting for an earlier message
    const max_bytes = pause_bytes + 4 * max_message_bytes;
    const max_messages = 16 * 1024;
    const idle_bytes = 16 * 1024;

    const Buffer = struct {
        bytes: std.ArrayList(u8) = .empty,
        ends: std.ArrayList(u32) = .empty,

        fn deinit(self: *Buffer, gpa: std.mem.Allocator) void {
            self.bytes.deinit(gpa);
            self.ends.deinit(gpa);
        }

        fn reset(self: *Buffer, gpa: std.mem.Allocator) void {
            if (self.bytes.capacity > idle_bytes) self.bytes.clearAndFree(gpa) else self.bytes.clearRetainingCapacity();
            if (self.ends.capacity > idle_bytes / @sizeOf(u32)) self.ends.clearAndFree(gpa) else self.ends.clearRetainingCapacity();
        }
    };

    mutex: Mutex = .init,
    filling: Buffer = .{},
    closed: bool = false,
    reading: Buffer = .{},
    read: usize = 0,
    emptied: bool = false,

    fn deinit(self: *Inbox, gpa: std.mem.Allocator) void {
        self.filling.deinit(gpa);
        self.reading.deinit(gpa);
    }

    fn push(self: *Inbox, gpa: std.mem.Allocator, message: []const u8) error{ InboxFull, OutOfMemory }!bool {
        self.mutex.lockUncancelable(thread_io);
        defer self.mutex.unlock(thread_io);
        const filling = &self.filling;
        if (filling.ends.items.len == max_messages or message.len > max_bytes - filling.bytes.items.len) return error.InboxFull;
        try filling.ends.ensureUnusedCapacity(gpa, 1);
        try filling.bytes.appendSlice(gpa, message);
        filling.ends.appendAssumeCapacity(@intCast(filling.bytes.items.len));
        return self.shouldPause();
    }

    fn shouldPause(self: *const Inbox) bool {
        const filling = &self.filling;
        return filling.bytes.items.len >= pause_bytes or filling.ends.items.len >= pause_messages;
    }

    fn close(self: *Inbox) void {
        self.mutex.lockUncancelable(thread_io);
        defer self.mutex.unlock(thread_io);
        self.closed = true;
    }

    /// Borrowed until the next call. Everything received before a close still comes first.
    fn next(self: *Inbox, gpa: std.mem.Allocator) error{ConnectionClosed}!?[]const u8 {
        self.emptied = self.read == self.reading.ends.items.len;
        if (self.emptied) {
            self.reading.reset(gpa);
            self.read = 0;
            self.mutex.lockUncancelable(thread_io);
            defer self.mutex.unlock(thread_io);
            if (self.filling.ends.items.len == 0) return if (self.closed) error.ConnectionClosed else null;
            std.mem.swap(Buffer, &self.filling, &self.reading);
        }
        const start = if (self.read == 0) 0 else self.reading.ends.items[self.read - 1];
        const end = self.reading.ends.items[self.read];
        self.read += 1;
        return self.reading.bytes.items[start..end];
    }
};

/// One player or backend. A worker owns it, except for what its network side does under the lock.
pub const Connection = struct {
    gpa: std.mem.Allocator,
    address: IpAddress,
    /// Whether Bedrock's own encryption runs on top. Only a backend on a trusted network goes without.
    encrypted: bool = true,
    /// The key the encryption handshake has to prove, if the backend is pinned.
    pinned_key: ?nethernet.sdp_identity.Key = null,
    inbox: Inbox = .{},
    closed: std.atomic.Value(bool) = .init(false),
    received_messages: u64 = 0,
    received_bytes: u64 = 0,
    sent_messages: u64 = 0,
    sent_bytes: u64 = 0,
    notify: ?Notify = null,
    awaiting_drain: bool = false,
    paused: std.atomic.Value(bool) = .init(false),
    end: End,

    const End = union(enum) {
        player: struct { listener: *Listener, session: ?*raknet.Session },
        backend: *Dialed,
    };

    fn lock(self: *Connection) void {
        switch (self.end) {
            .player => |*player| player.listener.mutex.lockUncancelable(thread_io),
            .backend => |dialed| dialed.mutex.lockUncancelable(dialed.io),
        }
    }

    fn unlock(self: *Connection) void {
        switch (self.end) {
            .player => |*player| player.listener.mutex.unlock(thread_io),
            .backend => |dialed| dialed.mutex.unlock(dialed.io),
        }
    }

    /// Calls back once right away. Once this returns with null, no call is running or will start.
    pub fn setCallback(self: *Connection, notify: ?Notify) void {
        self.lock();
        defer self.unlock();
        self.notify = notify;
        if (notify) |callback| callback.send();
    }

    pub fn connected(self: *const Connection) bool {
        return !self.closed.load(.acquire);
    }

    pub fn next(self: *Connection) error{ConnectionClosed}!?[]const u8 {
        const received = try self.inbox.next(self.gpa);
        if (self.inbox.emptied and self.paused.load(.acquire)) self.resumeIfReady();
        const message = received orelse return null;
        self.received_messages += 1;
        self.received_bytes += message.len;
        return message;
    }

    pub fn send(self: *Connection, bytes: []const u8) !void {
        self.lock();
        defer self.unlock();
        switch (self.end) {
            .player => |player| {
                const session = player.session orelse return error.ConnectionClosed;
                session.send(bytes, .reliable_ordered, 0) catch |err| {
                    // Part of an ordered stream is lost, so nothing after it can be read
                    session.closeNow();
                    return err;
                };
            },
            .backend => |dialed| dialed.client.send(bytes, .reliable_ordered, 0) catch |err| {
                dialed.client.closeNow();
                return err;
            },
        }
        self.sent_messages += 1;
        self.sent_bytes += bytes.len;
    }

    fn statistics(self: *Connection) ?raknet.SessionStatistics {
        return switch (self.end) {
            .player => |player| if (player.session) |session| session.statistics() else null,
            .backend => |dialed| if (dialed.client.isClosed()) null else dialed.client.statistics(),
        };
    }

    /// Sent by the worker but not yet by RakNet. Asks for a callback once a backlog has drained to half.
    pub fn bufferedAmount(self: *Connection) usize {
        self.lock();
        defer self.unlock();
        const stats = self.statistics() orelse return 0;
        if (stats.queued_payload_bytes > backlog_bytes / 2 and !self.awaiting_drain) switch (self.end) {
            // Without room for it the worker's sweep still notices, only later
            .player => |player| if (player.listener.draining.append(self.gpa, self)) {
                self.awaiting_drain = true;
            } else |_| {},
            .backend => self.awaiting_drain = true,
        };
        return stats.queued_payload_bytes;
    }

    pub fn unackedAmount(self: *Connection) usize {
        self.lock();
        defer self.unlock();
        return if (self.statistics()) |stats| stats.recovery_payload_bytes else 0;
    }

    pub fn networkStatistics(self: *Connection) ?raknet.SessionStatistics {
        self.lock();
        defer self.unlock();
        return self.statistics();
    }

    /// Sends what is queued, waits for its acknowledgements and tells the other side, all in the background.
    pub fn shutdown(self: *Connection) void {
        self.lock();
        defer self.unlock();
        switch (self.end) {
            .player => |player| if (player.session) |session| session.close(),
            .backend => |dialed| dialed.client.close(),
        }
    }

    /// Worker only. Ends the connection at once if it is still open.
    pub fn destroy(self: *Connection) void {
        switch (self.end) {
            .player => |*player| {
                self.lock();
                defer self.unlock();
                self.notify = null;
                if (self.awaiting_drain) player.listener.stopDraining(self);
                if (player.session) |session| {
                    session.setUserData(null);
                    session.closeNow();
                }
            },
            .backend => |dialed| dialed.stop(),
        }
        self.inbox.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    // Runs under the lock, from RakNet's callbacks
    fn receive(self: *Connection, message: []const u8) !void {
        if (try self.inbox.push(self.gpa, message)) self.holdSender(true);
        self.wake();
    }

    fn resumeIfReady(self: *Connection) void {
        self.lock();
        defer self.unlock();
        // The producer may have refilled the inbox before we acquired its lock.
        if (!self.inbox.shouldPause()) self.holdSender(false);
    }

    fn holdSender(self: *Connection, paused: bool) void {
        self.paused.store(paused, .release);
        switch (self.end) {
            .player => |player| if (player.session) |session| session.setReceivePaused(paused),
            .backend => |dialed| dialed.client.setReceivePaused(paused),
        }
    }

    fn wake(self: *Connection) void {
        if (self.notify) |notify| notify.send();
    }

    fn ended(self: *Connection) void {
        self.inbox.close();
        self.closed.store(true, .release);
        self.wake();
    }

    fn drained(self: *Connection) bool {
        const stats = self.statistics();
        if (stats != null and stats.?.queued_payload_bytes > backlog_bytes / 2) return false;
        self.awaiting_drain = false;
        self.wake();
        return true;
    }
};

pub const Status = nethernet.EndpointServerStatus;

pub const StatusSource = struct {
    context: *anyopaque,
    /// Runs on the listener thread.
    get: *const fn (*anyopaque) Status,
};

pub const Sink = struct {
    context: *anyopaque,
    /// Takes ownership of the peer.
    accept: *const fn (*anyopaque, Peer) void,
};

pub const Statistics = raknet.ListenerStatistics;

pub const Listener = struct {
    pub const Options = struct {
        max_players: u32,
        status: ?StatusSource = null,
        handshakes_per_second_per_ip: u32 = 20,
        /// RakNet versions to accept besides the current one, for clients a plugin adapts
        additional_versions: []const u8 = &.{},
    };

    gpa: std.mem.Allocator,
    io: std.Io,
    // The thread's own, since tasks of the runtime can't wait on a plain thread
    threaded: std.Io.Threaded,
    server: *raknet.Server,
    guid: u64,
    sink: Sink,
    status: ?StatusSource,
    mutex: Mutex = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Io.Future(void) = null,
    accept_task: ?std.Io.Future(void) = null,
    arrived: std.Io.Event = .unset,
    arrivals: std.Deque(*Connection) = .empty,
    draining: std.ArrayList(*Connection) = .empty,
    advertised_ms: i64 = 0,
    failures: u64 = 0,

    pub fn start(gpa: std.mem.Allocator, io: std.Io, address: IpAddress, sink: Sink, options: Options) !*Listener {
        const self = try gpa.create(Listener);
        errdefer gpa.destroy(self);
        var guid: u64 = 0;
        while (guid == 0) io.random(std.mem.asBytes(&guid));
        self.* = .{
            .gpa = gpa,
            .io = io,
            .threaded = .init(gpa, .{}),
            .server = undefined,
            .guid = guid,
            .sink = sink,
            .status = options.status,
        };
        errdefer self.threaded.deinit();
        try self.arrivals.ensureTotalCapacityPrecise(gpa, max_arrivals);
        errdefer self.arrivals.deinit(gpa);
        var listener_config = config;
        // Admission has the last word; the slack lets it turn a player away at once instead of leaving them to time out
        listener_config.listener.maximum_connections = @min(65_536, @as(usize, options.max_players) + 256);
        self.server = try .listen(gpa, self.threaded.io(), address, .{
            .config = listener_config,
            .server_guid = guid,
            .advertisement = "",
            .handshake_timeout_ms = handshake_timeout_ms,
            .additional_protocol_versions = options.additional_versions,
            .offline_rate_per_second = options.handshakes_per_second_per_ip,
            .offline_burst = options.handshakes_per_second_per_ip *| 2,
        });
        errdefer self.server.destroy();
        self.advertise();
        self.accept_task = try io.concurrent(acceptAll, .{self});
        errdefer self.accept_task.?.cancel(io);
        self.thread = try self.threaded.io().concurrent(run, .{self});
        return self;
    }

    /// Ends every connection and stops handing out new ones. Connections stay readable until destroyed.
    pub fn stop(self: *Listener) void {
        if (self.accept_task) |*task| task.cancel(self.io);
        self.accept_task = null;
        self.stopping.store(true, .release);
        if (self.thread) |*thread| {
            thread.cancel(self.threaded.io());
            self.thread = null;
            self.mutex.lockUncancelable(thread_io);
            self.server.closeWithCallbacks(self.callbacks());
            self.mutex.unlock(thread_io);
        }
        while (self.arrivals.popFront()) |connection| connection.destroy();
    }

    /// Every connection has to be destroyed first.
    pub fn destroy(self: *Listener) void {
        self.stop();
        self.server.destroy();
        self.threaded.deinit();
        self.arrivals.deinit(self.gpa);
        self.draining.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    pub fn localAddress(self: *const Listener) IpAddress {
        return self.server.localAddress();
    }

    pub fn statistics(self: *Listener) Statistics {
        self.mutex.lockUncancelable(thread_io);
        defer self.mutex.unlock(thread_io);
        return self.server.statistics();
    }

    fn callbacks(self: *Listener) raknet.Callbacks {
        return .{ .context = self, .connected = onConnected, .message = onMessage, .disconnected = onDisconnected };
    }

    fn run(self: *Listener) void {
        const io = self.threaded.io();
        while (!self.stopping.load(.acquire)) {
            const timeout = timeout: {
                self.mutex.lockUncancelable(thread_io);
                defer self.mutex.unlock(thread_io);
                break :timeout self.server.pollTimeout(milliseconds(if (self.server.sessions.count() == 0) idle_wait_ms else busy_wait_ms));
            };
            const readable = if (self.server.waitReadable(timeout)) true else |err| switch (err) {
                error.Timeout => false,
                error.Canceled => continue,
                else => failed: {
                    self.failed(err);
                    io.sleep(.fromMilliseconds(busy_wait_ms), .awake) catch continue;
                    break :failed false;
                },
            };
            self.mutex.lockUncancelable(thread_io);
            defer self.mutex.unlock(thread_io);
            // A zero deadline can mean unread datagrams from the last batch, even on a quiet socket.
            _ = (if (readable or self.server.nextDeadline() == 0)
                self.server.poll(milliseconds(1), self.callbacks())
            else
                self.server.processTimers(@intCast(std.Io.Clock.awake.now(io).toMilliseconds()), self.callbacks())) catch |err| switch (err) {
                error.Canceled => continue,
                else => self.failed(err),
            };
            var i = self.draining.items.len;
            while (i > 0) {
                i -= 1;
                if (self.draining.items[i].drained()) _ = self.draining.swapRemove(i);
            }
            if (std.Io.Clock.awake.now(io).toMilliseconds() - self.advertised_ms >= advertise_interval_ms) self.advertise();
        }
    }

    // One bad datagram or a full socket buffer is no reason to stop serving everyone else
    fn failed(self: *Listener, err: anyerror) void {
        self.failures += 1;
        if (std.math.isPowerOfTwo(self.failures)) log.warn("RakNet socket error, {d} so far: {t}", .{ self.failures, err });
    }

    fn stopDraining(self: *Listener, connection: *Connection) void {
        const index = std.mem.indexOfScalar(*Connection, self.draining.items, connection) orelse return;
        _ = self.draining.swapRemove(index);
    }

    fn advertise(self: *Listener) void {
        self.advertised_ms = std.Io.Clock.awake.now(thread_io).toMilliseconds();
        const source = self.status orelse return;
        var buffer: [1024]u8 = undefined;
        const text = advertisement(&buffer, source.get(source.context), self.guid, self.server.localAddress().getPort()) catch |err|
            return log.debug("Can't build the server list entry: {t}", .{err});
        self.server.setAdvertisement(text) catch unreachable;
    }

    fn acceptAll(self: *Listener) void {
        while (true) {
            self.arrived.wait(self.io) catch return;
            self.arrived.reset();
            while (self.takeArrival()) |connection| self.sink.accept(self.sink.context, .{ .connection = .{ .raknet = connection } });
        }
    }

    fn takeArrival(self: *Listener) ?*Connection {
        self.mutex.lockUncancelable(thread_io);
        defer self.mutex.unlock(thread_io);
        return self.arrivals.popFront();
    }

    fn onConnected(context: *anyopaque, session: *raknet.Session) error{ApplicationFailure}!void {
        const self: *Listener = @ptrCast(@alignCast(context));
        if (self.arrivals.len == max_arrivals) return error.ApplicationFailure;
        const connection = self.gpa.create(Connection) catch return error.ApplicationFailure;
        connection.* = .{
            .gpa = self.gpa,
            .address = session.address,
            .end = .{ .player = .{ .listener = self, .session = session } },
        };
        session.setUserData(connection);
        self.arrivals.pushBackAssumeCapacity(connection);
        self.arrived.set(self.io);
    }

    fn of(session: *raknet.Session) ?*Connection {
        return @ptrCast(@alignCast(session.userData()));
    }

    fn onMessage(_: *anyopaque, session: *raknet.Session, payload: raknet.BorrowedPayload) error{ApplicationFailure}!void {
        const connection = of(session) orelse return;
        connection.receive(payload.bytes) catch |err| {
            log.debug("Dropping {f}: {t}", .{ connection.address, err });
            return error.ApplicationFailure;
        };
    }

    fn onDisconnected(_: *anyopaque, session: *raknet.Session) void {
        const connection = of(session) orelse return;
        session.setUserData(null);
        connection.end.player.session = null;
        connection.ended();
    }
};

fn advertisement(buffer: []u8, status: Status, guid: u64, port: u16) error{WriteFailed}![]const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    try w.writeAll("MCPE;");
    try writeField(&w, status.name);
    try w.print(";{d};", .{status.protocol});
    try writeField(&w, status.version);
    try w.print(";{d};{d};{d};", .{ status.players, status.max_players, guid });
    try writeField(&w, status.level);
    try w.print(";Survival;1;{d};{d};", .{ port, port });
    return w.buffered();
}

// The client splits on every semicolon a backslash doesn't escape
fn writeField(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |byte| {
        if (byte == ';' or byte == '\\') try w.writeByte('\\');
        try w.writeByte(byte);
    }
}

/// A connection to a backend. Its task waits for the network, and shares the client with the worker under `mutex`.
const Dialed = struct {
    io: std.Io,
    client: *raknet.Client,
    connection: *Connection,
    mutex: Mutex = .init,
    task: std.Io.Future(void) = undefined,

    fn run(self: *Dialed) void {
        const io = self.io;
        defer {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.client.closeNow();
            self.connection.ended();
        }
        while (true) {
            const timeout = timeout: {
                self.mutex.lock(io) catch return;
                defer self.mutex.unlock(io);
                if (self.client.isClosed()) return;
                break :timeout self.client.pollTimeout(milliseconds(dialed_wait_ms));
            };
            const readable = if (self.client.waitReadable(timeout)) true else |err| switch (err) {
                error.Timeout => false,
                error.Canceled => return,
                else => return log.debug("RakNet backend {f} failed: {t}", .{ self.connection.address, err }),
            };
            self.mutex.lock(io) catch return;
            defer self.mutex.unlock(io);
            if (self.client.isClosed()) return;
            // A zero deadline can mean unread datagrams from the last batch, even on a quiet socket.
            _ = (if (readable or self.client.nextDeadline() == 0)
                self.client.poll(milliseconds(1), self.connection, onMessage)
            else
                self.client.processTimersWithMessages(@intCast(std.Io.Clock.awake.now(io).toMilliseconds()), self.connection, onMessage)) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return,
                else => return log.debug("RakNet backend {f} closed: {t}", .{ self.connection.address, err }),
            };
            if (self.connection.awaiting_drain) _ = self.connection.drained();
        }
    }

    fn onMessage(context: *anyopaque, payload: raknet.BorrowedPayload) error{ApplicationFailure}!void {
        const connection: *Connection = @ptrCast(@alignCast(context));
        connection.receive(payload.bytes) catch return error.ApplicationFailure;
    }

    fn stop(self: *Dialed) void {
        self.connection.setCallback(null);
        self.task.cancel(self.io);
        self.client.destroy();
        self.connection.gpa.destroy(self);
    }
};

/// Keep `backend` alive until this returns.
pub fn dial(gpa: std.mem.Allocator, io: std.Io, backend: *const Backend, timeout_ms: u32) !*Connection {
    const started = std.Io.Clock.awake.now(io);
    const address = try backend.address.resolve(io);
    const spent = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    if (spent >= timeout_ms) return error.Timeout;
    const client: *raknet.Client = try .connect(gpa, io, address, .{
        .config = config,
        .handshake_timeout_ms = timeout_ms - @as(u32, @intCast(spent)),
        .receive_batch_size = 16,
    });
    errdefer client.destroy();
    const connection = try gpa.create(Connection);
    errdefer gpa.destroy(connection);
    const dialed = try gpa.create(Dialed);
    errdefer gpa.destroy(dialed);
    connection.* = .{
        .gpa = gpa,
        .address = address,
        .encrypted = backend.encryption,
        .pinned_key = backend.identity_key,
        .end = .{ .backend = dialed },
    };
    dialed.* = .{ .io = io, .client = client, .connection = connection };
    dialed.task = try io.concurrent(Dialed.run, .{dialed});
    return connection;
}

/// The player count from a backend's server list entry.
pub fn probe(io: std.Io, address: *const Backend.Address, timeout_ms: u32) !u32 {
    var buffer: [2048]u8 = undefined;
    const pong = try raknet.ping(io, try address.resolve(io), &buffer, timeout_ms);
    return playerCount(pong.advertisement);
}

fn playerCount(text: []const u8) u32 {
    var field: usize = 0;
    var start: usize = 0;
    var escaped = false;
    for (text, 0..) |byte, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        escaped = byte == '\\';
        if (byte != ';') continue;
        if (field == 4) return std.fmt.parseInt(u32, text[start..i], 10) catch 0;
        field += 1;
        start = i + 1;
    }
    return 0;
}

pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.UnknownHostName, error.NoAddressReturned, error.NameServerFailure => "the backend hostname did not resolve",
        error.Timeout, error.HandshakeTimeout, error.ConnectionTimedOut => "nothing answered RakNet on that port",
        error.IncompatibleProtocol => "the backend speaks another RakNet version",
        error.NoFreeIncomingConnections => "the backend is full",
        error.NetworkUnreachable, error.HostUnreachable, error.NetworkDown => "network unreachable",
        error.AddressInUse, error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => "out of local sockets or ports",
        error.OutOfMemory => "out of memory",
        else => "RakNet connection failed",
    };
}

test "server list entries escape separators and round trip the player count" {
    var buffer: [256]u8 = undefined;
    const status: Status = .{ .name = "a;b\\", .protocol = 2259, .version = "1.26.70", .level = "Bifrost", .players = 7, .max_players = 20, .game_type = 0 };
    const text = try advertisement(&buffer, status, 42, 19132);
    try std.testing.expectEqualStrings("MCPE;a\\;b\\\\;2259;1.26.70;7;20;42;Bifrost;Survival;1;19132;19132;", text);
    try std.testing.expectEqual(@as(u32, 7), playerCount(text));
    try std.testing.expectEqual(@as(u32, 0), playerCount(""));
    try std.testing.expectEqual(@as(u32, 0), playerCount("MCPE;x;1;1;many;"));
    try std.testing.expectError(error.WriteFailed, advertisement(buffer[0..16], status, 42, 19132));
}

test "an inbox keeps order across swaps, bounds itself and drains before it closes" {
    const gpa = std.testing.allocator;
    var inbox: Inbox = .{};
    defer inbox.deinit(gpa);
    try std.testing.expect(try inbox.next(gpa) == null);
    try std.testing.expect(!try inbox.push(gpa, "one"));
    _ = try inbox.push(gpa, "two");
    try std.testing.expectEqualStrings("one", (try inbox.next(gpa)).?);
    _ = try inbox.push(gpa, "three");
    try std.testing.expectEqualStrings("two", (try inbox.next(gpa)).?);
    const large = try gpa.alloc(u8, Inbox.max_bytes);
    defer gpa.free(large);
    @memset(large, 1);
    try std.testing.expectError(error.InboxFull, inbox.push(gpa, large));
    inbox.close();
    try std.testing.expectEqualStrings("three", (try inbox.next(gpa)).?);
    try std.testing.expectError(error.ConnectionClosed, inbox.next(gpa));

    inbox.closed = false;
    try std.testing.expect(try inbox.push(gpa, large));
    try std.testing.expectEqual(large.len, (try inbox.next(gpa)).?.len);
    try std.testing.expect(try inbox.next(gpa) == null);
    try std.testing.expect(inbox.reading.bytes.capacity <= Inbox.idle_bytes);

    // A refill between the worker's swap and its resume check must keep the sender paused.
    for (0..Inbox.pause_messages) |_| _ = try inbox.push(gpa, "");
    try std.testing.expect(inbox.emptied and inbox.shouldPause());
    _ = try inbox.next(gpa);
    try std.testing.expect(!inbox.shouldPause());
}
