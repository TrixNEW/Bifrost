const std = @import("std");
const nn = @import("nethernet");
const iris = @import("iris");
const bf = @import("bifrost");
const Counter = @import("counter");
const Io = std.Io;
const Mode = enum { nethernet, unix, tls };
const loopback: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
const warmup = 32;
const small = 128;
const large = 16 << 10;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4 or args.len > 5) return error.ExpectedModePlayersRoundsAndOptionalPath;
    const mode = std.meta.stringToEnum(Mode, args[1]) orelse return error.BadMode;
    const count = try std.fmt.parseInt(u16, args[2], 10);
    const rounds = try std.fmt.parseInt(u32, args[3], 10);
    if (count == 0 or count > 1000 or rounds == 0 or rounds > 1_000_000 / @as(u32, count)) return error.BadSize;
    var counter: Counter = .{ .child = init.gpa, .fail_at = std.math.maxInt(usize) };
    var bench: Bench = .{
        .io = init.io,
        .counter = &counter,
        .clients = try arena.alloc(Client, count),
        .samples = try arena.alloc(u64, @as(usize, rounds) * count),
    };
    @memset(bench.clients, .{});
    switch (mode) {
        .nethernet => try bench.nethernet(),
        .unix, .tls => try bench.irisRun(mode, if (args.len == 5) args[4] else return error.ExpectedSocketOrPkiDir),
    }
}

const Client = struct {
    sent: u64 = 0,
    seq: u32 = 0,
    endpoints: union(enum) { net: [2]*nn.Connection, iris: iris.Conn } = undefined,
};

const Bench = struct {
    io: Io,
    counter: *Counter,
    clients: []Client,
    samples: []u64,
    received: usize = 0,
    loop: ?*iris.Loop = null,
    wake: nn.Wakeup = .{},
    waits: usize = 0,
    payload: [large]u8 = @splat(0xa5),

    fn now(self: *Bench) u64 {
        return @intCast(Io.Clock.awake.now(self.io).nanoseconds);
    }

    fn nethernet(self: *Bench) !void {
        const gpa = self.counter.allocator();
        var transport: bf.NetherNet = undefined;
        try transport.init(gpa, self.io, .{ .identity = .generate(self.io), .dial_identity = .generate(self.io) });
        defer transport.deinit();
        var options = transport.serverOptions();
        options.allow_anonymous = false;
        options.verify_client = .{ .context = &transport, .verify = verify };
        const listener = try nn.EndpointListener.listen(gpa, self.io, loopback, .{ .connection = options });
        defer listener.destroy();
        var backend = try bf.Backend.init(null, listener.server.socket.address);
        backend.identity_key = transport.identity.public_key;
        var connected: usize = 0;
        defer for (self.clients[0..connected]) |c| {
            for (c.endpoints.net) |peer| peer.destroy();
        };
        for (self.clients) |*c| {
            const dial = try transport.dial(&backend);
            errdefer dial.destroy();
            const server = try listener.accept();
            c.endpoints = .{ .net = .{ dial, server } };
            connected += 1;
            for (c.endpoints.net) |peer| peer.peer.subscribe(&self.wake);
        }
        try self.run(.nethernet);
    }

    fn verify(context: ?*anyopaque, _: []const u8) anyerror!?nn.sdp_identity.Key {
        const transport: *const bf.NetherNet = @ptrCast(@alignCast(context.?));
        return transport.dial_identity.public_key;
    }

    fn tls(self: *Bench, path: []const u8, comptime role: iris.tls.Role) !*iris.tls.Context {
        const gpa = self.counter.allocator();
        var dir = try Io.Dir.cwd().openDir(self.io, path, .{});
        defer dir.close(self.io);
        const ca = try dir.readFileAlloc(self.io, "ca.pem", gpa, .limited(1 << 20));
        defer gpa.free(ca);
        const cert = try dir.readFileAlloc(self.io, @tagName(role) ++ ".pem", gpa, .limited(1 << 20));
        defer gpa.free(cert);
        const key = try dir.readFileAlloc(self.io, @tagName(role) ++ ".key", gpa, .limited(1 << 20));
        defer {
            std.crypto.secureZero(u8, key);
            gpa.free(key);
        }
        const pin = try dir.readFileAlloc(self.io, if (role == .server) "client.pin" else "server.pin", gpa, .limited(66));
        defer gpa.free(pin);
        var digest: [32]u8 = undefined;
        if ((try std.fmt.hexToBytes(&digest, std.mem.trim(u8, pin, "\r\n"))).len != 32) return error.BadPin;
        return .create(gpa, .{ .role = role, .cert_pem = cert, .key_pem = key, .ca_pem = ca, .authorization = .{ .spki_sha256 = &.{digest} } });
    }

    fn irisRun(self: *Bench, mode: Mode, path: []const u8) !void {
        const server = if (mode == .tls) try self.tls(path, .server) else null;
        defer if (server) |ctx| ctx.release();
        const client = if (mode == .tls) try self.tls(path, .client) else null;
        defer if (client) |ctx| ctx.release();
        const loop = try iris.Loop.init(self.counter.allocator(), .{ .max_connections = @intCast(self.clients.len * 2) });
        defer loop.deinit();
        self.loop = loop;
        const listener = try loop.listen(.{
            .endpoint = if (mode == .tls) .{ .tcp = loopback } else .{ .unix = path },
            .security = if (server) |ctx| .{ .tls = ctx } else .{ .unix = .{} },
        });
        for (self.clients, 0..) |*c, i| {
            c.endpoints = .{ .iris = try loop.connect(.{
                .endpoint = if (mode == .tls) .{ .tcp = loop.listenerAddress(listener).? } else .{ .unix = path },
                .security = if (client) |ctx| .{ .tls = ctx } else .{ .unix = .{} },
                .user = i + 1,
            }) };
            var opened: usize = 0;
            while (opened < 2) {
                loop.poll(1000);
                while (loop.next()) |event| switch (event) {
                    .opened => opened += 1,
                    .closed => return error.HandshakeFailed,
                    else => return error.UnexpectedEvent,
                };
            }
        }
        try self.run(mode);
    }

    fn send(self: *Bench, i: usize) !void {
        const c = &self.clients[i];
        std.mem.writeInt(u32, self.payload[0..4], c.seq, .little);
        std.mem.writeInt(u32, self.payload[4..8], @intCast(i), .little);
        const bytes = self.payload[0..size(c.seq, i)];
        c.sent = self.now();
        switch (c.endpoints) {
            .net => |peers| try peers[0].send(bytes, .reliable),
            .iris => |peer| _ = try self.loop.?.send(peer, bytes),
        }
    }

    fn size(seq: u32, i: usize) usize {
        return if ((seq + i) % 32 == 0) large else small;
    }

    fn reply(self: *Bench, i: usize, bytes: []const u8, rounds: usize) !void {
        const end = self.now();
        const c = &self.clients[i];
        if (c.seq >= rounds or bytes.len != size(c.seq, i) or std.mem.readInt(u32, bytes[0..4], .little) != c.seq or std.mem.readInt(u32, bytes[4..8], .little) != i)
            return error.InvalidEcho;
        self.samples[self.received] = end - c.sent;
        self.received += 1;
        c.seq += 1;
        if (c.seq < rounds) try self.send(i);
    }

    fn drive(self: *Bench, rounds: usize) !void {
        self.received = 0;
        self.waits = 0;
        for (self.clients, 0..) |*c, i| {
            c.seq = 0;
            try self.send(i);
        }
        var deadline = self.now() + 10 * std.time.ns_per_s;
        while (self.received < rounds * self.clients.len) {
            const before = self.received;
            if (self.loop) |loop| {
                self.waits += 1;
                loop.poll(1000);
                while (loop.next()) |event| switch (event) {
                    .message => |m| if (m.user == 0) {
                        _ = try loop.send(m.conn, m.data);
                    } else try self.reply(m.user - 1, m.data, rounds),
                    else => return error.UnexpectedEvent,
                };
            } else {
                const token = self.wake.prepare();
                var busy = false;
                for (self.clients, 0..) |c, i| {
                    for (c.endpoints.net, 0..) |peer, side| {
                        while (try peer.poll()) |event| switch (event) {
                            .message => |m| {
                                busy = true;
                                if (side == 1) try peer.send(m.data, .reliable) else try self.reply(i, m.data, rounds);
                            },
                            .signal => {},
                        };
                    }
                }
                if (!busy) {
                    self.waits += 1;
                    try self.wake.wait(self.io, token, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
                }
            }
            if (self.received != before) deadline = self.now() + 10 * std.time.ns_per_s;
            if (self.now() > deadline) return error.Stalled;
        }
    }

    fn run(self: *Bench, mode: Mode) !void {
        const rounds = self.samples.len / self.clients.len;
        try self.drive(@min(rounds, warmup));
        const baseline = self.counter.allocations();
        const before = if (self.loop) |loop| loop.getStats() else iris.Stats{};
        const start = self.now();
        try self.drive(rounds);
        const elapsed = self.now() - start;
        std.mem.sort(u64, self.samples, {}, std.sort.asc(u64));
        std.debug.print("{t} players={d} rtts={d} rtts_s={d} allocs={d} live_bytes={d} waits={d}", .{ mode, self.clients.len, self.received, self.received * std.time.ns_per_s / elapsed, self.counter.allocations() - baseline, self.counter.liveBytes(), self.waits });
        if (self.loop) |loop| {
            const stats = loop.getStats();
            std.debug.print(" wakeups={d} would_block={d}", .{ stats.wakeups - before.wakeups, stats.send_would_block - before.send_would_block });
        }
        for ([_]usize{ 500, 950, 990, 999 }, [_][]const u8{ "50", "95", "99", "99.9" }) |pct, name| {
            std.debug.print(" p{s}_ns={d}", .{ name, self.samples[(self.received * pct - 1) / 1000] });
        }
        std.debug.print("\n", .{});
    }
};
