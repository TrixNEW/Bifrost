const std = @import("std");
const nethernet = @import("nethernet");
const bifrost = @import("bifrost");

const IpAddress = std.Io.net.IpAddress;
pub const Message = nethernet.Message;
pub const KeyPair = nethernet.IdentityKeyPair;

pub const loopback: IpAddress = .{ .ip4 = .loopback(0) };
const max_message_bytes = 4 * 1024 * 1024;

pub const Transport = enum { nethernet, raknet };

/// The far end of a player or backend connection, over either transport.
pub const Connection = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    wakeup: nethernet.Wakeup = .{},
    target: Target = undefined,
    end: union(Transport) { nethernet: *nethernet.Connection, raknet: *bifrost.RakNet.Connection },

    fn create(gpa: std.mem.Allocator, io: std.Io, end: @FieldType(Connection, "end")) !*Connection {
        const self = try gpa.create(Connection);
        self.* = .{ .gpa = gpa, .io = io, .end = end };
        self.subscribe(&self.wakeup);
        return self;
    }

    // Signals whenever there may be something to read
    fn subscribe(self: *Connection, wakeup: *nethernet.Wakeup) void {
        switch (self.end) {
            .nethernet => |connection| connection.peer.subscribe(wakeup),
            .raknet => |connection| {
                connection.setCallback(null);
                self.target = .{ .io = self.io, .wakeup = wakeup };
                connection.setCallback(.{ .context = &self.target, .call = Target.signal });
            },
        }
    }

    const Target = struct {
        io: std.Io,
        wakeup: *nethernet.Wakeup,

        fn signal(context: *anyopaque) void {
            const self: *Target = @ptrCast(@alignCast(context));
            self.wakeup.signal(self.io);
        }
    };

    pub fn destroy(self: *Connection) void {
        switch (self.end) {
            inline else => |connection| connection.destroy(),
        }
        self.gpa.destroy(self);
    }

    pub fn send(self: *Connection, bytes: []const u8, reliability: nethernet.Reliability) !void {
        switch (self.end) {
            .nethernet => |connection| try connection.send(bytes, reliability),
            .raknet => |connection| try connection.send(bytes),
        }
    }

    // Null when nothing is waiting
    fn next(self: *Connection) !?Message {
        switch (self.end) {
            .nethernet => |connection| while (try connection.poll()) |event| switch (event) {
                .message => |message| return message,
                .signal => {},
            },
            .raknet => |connection| return .{ .reliability = .reliable, .data = try connection.next() orelse return null },
        }
        return null;
    }

    pub fn close(self: *Connection) void {
        switch (self.end) {
            .nethernet => |connection| connection.close(),
            .raknet => |connection| connection.shutdown(),
        }
    }

    pub fn shutdown(self: *Connection) void {
        switch (self.end) {
            inline else => |connection| connection.shutdown(),
        }
    }

    pub fn closeGracefully(self: *Connection) !void {
        switch (self.end) {
            .nethernet => |connection| try connection.closeGracefully(),
            .raknet => |connection| connection.shutdown(),
        }
    }
};

/// A key the player proves and the token vouching for it.
pub const Identity = struct {
    key: KeyPair,
    token: []const u8,
};

/// Dials like a vanilla client on a RakNet server.
pub fn dialRakNet(gpa: std.mem.Allocator, io: std.Io, address: IpAddress, timeout_ms: u32) !*Connection {
    const target = try bifrost.Backend.init(null, address);
    const connection = try bifrost.RakNet.dial(gpa, io, &target, timeout_ms);
    errdefer connection.destroy();
    return .create(gpa, io, .{ .raknet = connection });
}

/// Dials like a vanilla client, anonymously unless given an identity.
pub fn dial(gpa: std.mem.Allocator, io: std.Io, address: IpAddress, identity: ?Identity) !*Connection {
    var origin_buffer: [64]u8 = undefined;
    const origin = try std.fmt.bufPrint(&origin_buffer, "http://{f}", .{address});
    var id: [8]u8 = undefined;
    io.random(&id);
    const connection = try nethernet.dialEndpoint(gpa, io, origin, std.mem.readInt(u64, &id, .little), .{
        .maximum_message_size = max_message_bytes,
        .negotiation_timeout_ms = 10_000,
        .connection_timeout_ms = 10_000,
        .allow_anonymous = true,
        .native = .{ .maximum_message_size = max_message_bytes },
        .identity = if (identity) |proof| .{ .key = proof.key, .token = proof.token, .domain = "player" } else null,
    });
    errdefer connection.destroy();
    return .create(gpa, io, .{ .nethernet = connection });
}

/// Null when nothing arrived in time.
pub fn receive(connection: *Connection, timeout_ms: i64) !?Message {
    const io = connection.io;
    const deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(timeout_ms));
    while (true) {
        const token = connection.wakeup.prepare();
        if (try connection.next()) |message| return message;
        const left = std.Io.Clock.awake.now(io).durationTo(deadline);
        if (left.nanoseconds <= 0) return null;
        try connection.wakeup.wait(io, token, .{ .duration = .{ .raw = left, .clock = .awake } });
    }
}

/// The same for a connection the tests didn't dial or accept themselves.
pub fn receiveNative(connection: *nethernet.Connection, timeout_ms: i64) !?Message {
    const io = connection.io;
    const deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(timeout_ms));
    while (true) {
        const token = connection.prepareWait();
        while (try connection.poll()) |event| switch (event) {
            .message => |message| return message,
            .signal => {},
        };
        const left = std.Io.Clock.awake.now(io).durationTo(deadline);
        if (left.nanoseconds <= 0) return null;
        try connection.peer.wakeup.wait(io, token, .{ .duration = .{ .raw = left, .clock = .awake } });
    }
}

pub fn closed(connection: *Connection) bool {
    return switch (connection.end) {
        .nethernet => |end| switch (end.state()) {
            .closed, .failed, .disconnected => true,
            else => false,
        },
        .raknet => |end| !end.connected(),
    };
}

/// Waits until the far end goes away, reading and dropping anything still in flight.
pub fn awaitClosed(connection: *Connection) !void {
    const started = std.Io.Clock.awake.now(connection.io);
    while (started.durationTo(std.Io.Clock.awake.now(connection.io)).toMilliseconds() < 10_000) {
        _ = receive(connection, 20) catch return;
        if (closed(connection)) return;
    }
    return error.NotClosed;
}

/// Accepts connections in the background; `poll` hands them and their messages to callbacks on the caller's task.
pub const Server = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    listener: union(Transport) { nethernet: *nethernet.EndpointListener, raknet: *bifrost.RakNet.Listener },
    accept_task: ?std.Io.Future(void) = null,
    mutex: std.Io.Mutex = .init,
    arrived: std.ArrayList(*Connection) = .empty,
    wakeup: nethernet.Wakeup = .{},
    clients: std.ArrayList(*Client) = .empty,
    dialer: ?PublicKey = null,

    pub const PublicKey = nethernet.identity.Scheme.PublicKey;

    pub const Client = struct {
        connection: *Connection,
        user: ?*anyopaque = null,

        pub fn send(self: *Client, bytes: []const u8) !void {
            try self.connection.send(bytes, .reliable);
        }

        pub fn close(self: *Client) void {
            self.connection.close();
        }
    };

    pub fn start(self: *Server, gpa: std.mem.Allocator, io: std.Io, address_: IpAddress, status: ?nethernet.EndpointStatusProvider) !void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .listener = .{ .nethernet = try nethernet.EndpointListener.listen(gpa, io, address_, .{
                .connection = .{
                    .allow_anonymous = true,
                    .verify_client = .{ .context = self, .verify = recordDialer },
                    .maximum_message_size = max_message_bytes,
                    .native = .{ .maximum_message_size = max_message_bytes },
                },
                .maximum_negotiations = 256,
                .maximum_http_workers = 256,
                .maximum_pending_accepts = 1024,
                .status_provider = status,
            }) },
        };
        errdefer self.listener.nethernet.destroy();
        self.accept_task = try io.concurrent(acceptAll, .{self});
    }

    pub fn startRakNet(self: *Server, gpa: std.mem.Allocator, io: std.Io, address_: IpAddress, status: ?bifrost.RakNet.StatusSource) !void {
        self.* = .{ .gpa = gpa, .io = io, .listener = undefined };
        self.listener = .{ .raknet = try .start(gpa, io, address_, .{ .context = self, .accept = acceptRakNet }, .{
            .max_players = 1024,
            .status = status,
            .handshakes_per_second_per_ip = 10_000,
        }) };
    }

    fn acceptRakNet(context: *anyopaque, arrival: bifrost.Peer) void {
        const self: *Server = @ptrCast(@alignCast(context));
        self.arrive(.{ .raknet = arrival.connection.raknet });
    }

    fn arrive(self: *Server, end: @FieldType(Connection, "end")) void {
        const connection = Connection.create(self.gpa, self.io, end) catch return switch (end) {
            inline else => |connection| connection.destroy(),
        };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.arrived.append(self.gpa, connection) catch return connection.destroy();
        self.wakeup.signal(self.io);
    }

    pub fn deinit(self: *Server) void {
        if (self.accept_task) |*task| task.cancel(self.io);
        switch (self.listener) {
            .nethernet => |listener| listener.destroy(),
            .raknet => |listener| listener.stop(),
        }
        for (self.arrived.items) |connection| connection.destroy();
        self.arrived.deinit(self.gpa);
        for (self.clients.items) |client| {
            client.connection.destroy();
            self.gpa.destroy(client);
        }
        self.clients.deinit(self.gpa);
        // Its connections point into it
        if (self.listener == .raknet) self.listener.raknet.destroy();
    }

    pub fn address(self: *const Server) IpAddress {
        return switch (self.listener) {
            .nethernet => |listener| listener.server.socket.address,
            .raknet => |listener| listener.localAddress(),
        };
    }

    /// The key the most recent identified dialer proved.
    pub fn lastDialer(self: *Server) ?PublicKey {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.dialer;
    }

    fn recordDialer(context: ?*anyopaque, token: []const u8) anyerror!?PublicKey {
        const self: *Server = @ptrCast(@alignCast(context.?));
        const key = try nethernet.identity.claimPublicKey(self.gpa, token, std.Io.Clock.real.now(self.io).toSeconds(), .server);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.dialer = key;
        return key;
    }

    fn acceptAll(self: *Server) void {
        while (true) {
            self.arrive(.{ .nethernet = self.listener.nethernet.accept() catch return });
        }
    }

    /// `handler` has connected(*Client) !void, message(*Client, []const u8) !void and disconnected(*Client) void.
    pub fn poll(self: *Server, timeout_ms: i64, handler: anytype) void {
        const token = self.wakeup.prepare();
        var busy = false;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (self.arrived.items) |connection| {
                const client = self.gpa.create(Client) catch {
                    connection.destroy();
                    continue;
                };
                client.* = .{ .connection = connection };
                self.clients.append(self.gpa, client) catch {
                    connection.destroy();
                    self.gpa.destroy(client);
                    continue;
                };
                connection.subscribe(&self.wakeup);
                handler.connected(client) catch client.close();
                busy = true;
            }
            self.arrived.clearRetainingCapacity();
        }
        var i: usize = 0;
        while (i < self.clients.items.len) {
            const client = self.clients.items[i];
            const gone = while (true) {
                const message = (client.connection.next() catch break true) orelse break false;
                busy = true;
                handler.message(client, message.data) catch client.close();
            };
            if (gone) {
                handler.disconnected(client);
                _ = self.clients.swapRemove(i);
                client.connection.destroy();
                self.gpa.destroy(client);
                busy = true;
                continue;
            }
            i += 1;
        }
        if (!busy) self.wakeup.wait(self.io, token, .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } }) catch {};
    }
};
