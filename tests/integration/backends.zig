const std = @import("std");
const bifrost = @import("bifrost");
const nethernet = @import("nethernet");
const zio = @import("zio");
const fixtures = @import("../support/fixtures.zig");
const net = @import("../support/net.zig");
const Rig = @import("../support/rig.zig").Rig;

const Backend = fixtures.Backend;
const Running = fixtures.Running;
const RunningWorkers = fixtures.RunningWorkers;
const Player = fixtures.Player;
const gpa = std.testing.allocator;
const io = std.testing.io;

fn startWorkers(running: *RunningWorkers, backends: []const *Backend) !void {
    var addresses: [8]std.Io.net.IpAddress = undefined;
    for (backends, 0..) |backend, i| addresses[i] = backend.address();
    var workers_config = try fixtures.config(addresses[0..backends.len]);
    workers_config.max_players = 64;
    workers_config.health_interval_ms = 1_000;
    workers_config.health_timeout_ms = 200;
    try running.start(io, workers_config);
}

// Reads the proxy's own server list status, the way the game does
fn expectAdvertised(running: *RunningWorkers, players: u32) !void {
    for (0..100) |_| {
        if (try bifrost.Health.probe(io, running.address(), 500) == players) return;
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    return error.AdvertisementNeverUpdated;
}

fn statusIs(running: *RunningWorkers, index: usize, status: bifrost.Health.Status) !void {
    const Check = struct { running: *RunningWorkers, index: usize, status: bifrost.Health.Status };
    try fixtures.eventually(io, Check{ .running = running, .index = index, .status = status }, struct {
        fn check(c: Check) bool {
            return c.running.workers.health.status(.of(c.index)) == c.status;
        }
    }.check);
}

test "players are spread round-robin across backends" {
    var backends: [2]Backend = undefined;
    try backends[0].start(io, .{});
    defer backends[0].deinit();
    try backends[1].start(io, .{});
    defer backends[1].deinit();
    var running: Running = undefined;
    try running.start(io, try fixtures.config(&.{ backends[0].address(), backends[1].address() }), .{});
    defer running.deinit();

    var players: [4]Player = undefined;
    for (&players) |*player| player.* = try .connect(io, running.address());
    defer for (&players) |*player| player.deinit();
    for (&players) |*player| try player.roundTrip("\xfehello");
    for (&backends) |*backend| try std.testing.expectEqual(@as(u32, 2), backend.connects.load(.acquire));
}

test "backend hostname resolves on zio and private ICE bypasses a silent public STUN server" {
    const runtime = try zio.Runtime.init(gpa, .{ .dns = .{ .custom_resolver = false } });
    defer runtime.deinit();
    const runtime_io = runtime.io();
    var server: Backend = undefined;
    try server.start(runtime_io, .{});
    defer server.deinit();
    const backend = try hostnameBackend("localhost", server.address().getPort());

    const stun_sink = try fixtures.loopback.bind(runtime_io, .{ .mode = .dgram, .protocol = .udp });
    defer stun_sink.close(runtime_io);
    var buffer: [64]u8 = undefined;
    const stun = try std.fmt.bufPrint(&buffer, "stun:127.0.0.1:{d}", .{stun_sink.address.getPort()});
    var settings: bifrost.NetherNet.Settings = .{
        .identity = fixtures.identity(runtime_io),
        .ice_servers = &.{stun},
        .connect_timeout_ms = fixtures.dead_timeout_ms,
    };

    var shared: bifrost.NetherNet = undefined;
    try shared.init(gpa, runtime_io, settings);
    defer shared.deinit();
    if (shared.dial(&backend)) |connection| {
        connection.destroy();
        return error.ExpectedStunTimeout;
    } else |err| try std.testing.expectEqual(error.NoAnswer, err);

    settings.private_backend_ice = true;
    settings.connect_timeout_ms = fixtures.connect_timeout_ms;
    var private: bifrost.NetherNet = undefined;
    try private.init(gpa, runtime_io, settings);
    defer private.deinit();
    try std.testing.expectEqualStrings(stun, std.mem.span(private.serverOptions().native.ice_servers[0]));

    const connection = try private.dial(&backend);
    defer connection.destroy();
    try connection.send("private echo", .reliable);
    const message = (try net.receiveNative(connection, 4_000)) orelse return error.NoMessage;
    try std.testing.expectEqualStrings("private echo", message.data);
}

test "backend hostname preserves the identity pin" {
    const identity = fixtures.identity(io);
    const listener = try nethernet.EndpointListener.listen(gpa, io, fixtures.loopback, .{
        .connection = .{ .allow_anonymous = true, .server_identity_key = identity },
        .maximum_negotiations = 2,
        .maximum_http_workers = 2,
    });
    defer listener.destroy();
    var transport: bifrost.NetherNet = undefined;
    try transport.init(gpa, io, .{ .identity = fixtures.identity(io) });
    defer transport.deinit();

    var wrong = try hostnameBackend("localhost", listener.server.socket.address.getPort());
    wrong.identity_key = fixtures.identity(io).public_key;
    if (transport.dial(&wrong)) |connection| {
        connection.destroy();
        return error.UnexpectedBackendIdentity;
    } else |err| try std.testing.expectEqual(error.SignatureVerificationFailed, err);

    var matching = wrong;
    matching.identity_key = identity.public_key;
    const connection = try transport.dial(&matching);
    defer connection.destroy();
    try std.testing.expect(connection.identity_issuer_verified);
    try std.testing.expectEqual(identity.public_key.toCompressedSec1(), connection.public_key.?.toCompressedSec1());
}

fn hostnameBackend(host: []const u8, port: u16) !bifrost.Backend {
    var buffer: [bifrost.Backend.Address.max_text_len]u8 = undefined;
    const address = try bifrost.Backend.Address.parse(try std.fmt.bufPrint(&buffer, "{s}:{d}", .{ host, port }));
    return .initAddress(null, address);
}

test "backend IPv6 signaling works with private ICE" {
    var backend: Backend = undefined;
    backend.start(io, .{ .players = 3, .bind = .{ .ip6 = .loopback(0) } }) catch |err| switch (err) {
        error.AddressFamilyUnsupported, error.AddressUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer backend.deinit();
    var config = try fixtures.config(&.{backend.address()});
    config.private_backend_ice = true;
    var running: RunningWorkers = undefined;
    try running.start(io, config);
    defer running.deinit();

    try expectAdvertised(&running, 3);
    var player: Player = try .connect(io, running.address());
    defer player.deinit();
    try player.roundTrip("\xfehello");
}

test "backend hostname health and new connections follow address changes" {
    const Resolver = struct {
        var last_octet: std.atomic.Value(u8) = .init(0);

        fn lookup(userdata: ?*anyopaque, host: std.Io.net.HostName, queue: *std.Io.Queue(std.Io.net.HostName.LookupResult), options: std.Io.net.HostName.LookupOptions) std.Io.net.HostName.LookupError!void {
            if (!std.mem.eql(u8, host.bytes, "factions.tunnel")) return io.vtable.netLookup(userdata, host, queue, options);
            defer queue.close(io);
            const octet = last_octet.load(.acquire);
            if (octet == 0) return error.UnknownHostName;
            queue.putOne(io, .{ .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, octet }, .port = options.port } } }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Closed => unreachable,
            };
        }
    };
    var vtable = io.vtable.*;
    vtable.netLookup = Resolver.lookup;
    const changing_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };

    var first: Backend = undefined;
    try first.start(io, .{ .players = 1 });
    defer first.deinit();
    const port = first.address().getPort();
    var second: Backend = undefined;
    try second.start(io, .{ .players = 2, .bind = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 2 }, .port = port } } });
    defer second.deinit();

    var config: bifrost.Config = .{
        .bind = fixtures.loopback,
        .health_interval_ms = 100,
        .health_timeout_ms = 50,
        .private_backend_ice = true,
    };
    try config.addBackendAddress(null, (try hostnameBackend("factions.tunnel", port)).address);
    var running: RunningWorkers = undefined;
    try running.start(changing_io, config);
    defer running.deinit();
    try statusIs(&running, 0, .unhealthy);

    Resolver.last_octet.store(1, .release);
    try expectAdvertised(&running, 1);
    var existing: Player = try .connect(io, running.address());
    defer existing.deinit();
    try existing.roundTrip("\xfehello");
    try std.testing.expectEqual(@as(u32, 1), first.connects.load(.acquire));

    Resolver.last_octet.store(2, .release);
    try expectAdvertised(&running, 2);
    var reconnected: Player = try .connect(io, running.address());
    defer reconnected.deinit();
    try reconnected.roundTrip("\xfehello");
    try std.testing.expectEqual(@as(u32, 1), second.connects.load(.acquire));

    Resolver.last_octet.store(0, .release);
    try statusIs(&running, 0, .unhealthy);
    try existing.roundTrip("\xfeoriginal");
    try reconnected.roundTrip("\xfereconnected");
}

const HeldLookup = struct {
    var entered: std.Io.Event = .unset;
    var release: std.Io.Event = .unset;
    var base: std.Io = undefined;

    fn wrap(base_io: std.Io, vtable: *std.Io.VTable) std.Io {
        entered.reset();
        release.reset();
        base = base_io;
        vtable.* = base_io.vtable.*;
        vtable.netLookup = lookup;
        return .{ .userdata = base_io.userdata, .vtable = vtable };
    }

    fn lookup(userdata: ?*anyopaque, host: std.Io.net.HostName, queue: *std.Io.Queue(std.Io.net.HostName.LookupResult), options: std.Io.net.HostName.LookupOptions) std.Io.net.HostName.LookupError!void {
        if (!std.mem.eql(u8, host.bytes, "held.test")) return base.vtable.netLookup(userdata, host, queue, options);
        defer queue.close(base);
        entered.set(base);
        release.waitUncancelable(base);
        return error.UnknownHostName;
    }
};

test "canceling a hostname dial leaves the worker responsive during resolver cleanup" {
    const runtime = try zio.Runtime.init(gpa, .{ .dns = .{ .custom_resolver = false } });
    defer runtime.deinit();
    const runtime_io = runtime.io();
    var vtable: std.Io.VTable = undefined;
    const held_io = HeldLookup.wrap(runtime_io, &vtable);
    var live: Backend = undefined;
    try live.start(runtime_io, .{});
    defer live.deinit();
    var config = try fixtures.config(&.{live.address()});
    try config.addBackendAddress(null, (try hostnameBackend("held.test", 19133)).address);
    config.joinAll();
    var running: Running = undefined;
    try running.start(held_io, config, .{});
    defer running.deinit();
    defer HeldLookup.release.set(runtime_io);

    var existing: Player = try .connect(runtime_io, running.address());
    defer existing.deinit();
    try existing.roundTrip("\xfehello");

    var leaving: Player = try .connect(runtime_io, running.address());
    var left = false;
    defer if (!left) leaving.deinit();
    try HeldLookup.entered.waitTimeout(runtime_io, fixtures.millis(5_000));
    leaving.deinit();
    left = true;
    try running.waitForStat(.links_closed, 1);
    try std.testing.expectEqual(@as(u32, 1), running.proxy.admission.hostname_dials.load(.monotonic));
    try existing.roundTrip("\xfestill here");
    HeldLookup.release.set(runtime_io);
    try fixtures.waitFor(runtime_io, &running.proxy.admission.hostname_dials, 0);
}

test "a hostname transfer rolls back while resolver cleanup is pending" {
    var vtable: std.Io.VTable = undefined;
    const held_io = HeldLookup.wrap(io, &vtable);
    var rig: Rig = undefined;
    try rig.start(.{
        .target_address = try .parse("held.test:19133"),
        .proxy_io = held_io,
        .timeout_ms = 2_000,
        .phase_timeout_ms = 2_000,
    });
    defer rig.deinit();
    defer HeldLookup.release.set(io);

    try rig.transfer(1);
    try HeldLookup.entered.waitTimeout(io, fixtures.millis(2_000));
    try rig.waitFor(.transfers_timed_out, 1);
    try rig.expectOn(&rig.a);
    try std.testing.expectEqual(@as(u32, 0), rig.b.logins.load(.acquire));
}

test "hostname dial capacity leaves IP backends available" {
    var live: Backend = undefined;
    try live.start(io, .{});
    defer live.deinit();
    var config: bifrost.Config = .{ .bind = fixtures.loopback, .max_players = 1 };
    try config.addBackendAddress(null, try .parse("held.test:19133"));
    try config.addBackend(null, live.address());
    var admission = try bifrost.Admission.init(gpa, io, .{ .players = config.max_players });
    defer admission.deinit();
    admission.hostname_dials.store(1, .monotonic);
    defer admission.hostname_dials.store(0, .monotonic);
    var running: Running = undefined;
    try running.start(io, config, .{ .admission = &admission });
    defer running.deinit();

    var player: Player = try .connect(io, running.address());
    defer player.deinit();
    try player.roundTrip("\xfehello");
    try std.testing.expectEqual(@as(u32, 1), live.connects.load(.acquire));
}

test "a slow hostname health probe times out without delaying other backends" {
    var vtable: std.Io.VTable = undefined;
    const held_io = HeldLookup.wrap(io, &vtable);
    var live: Backend = undefined;
    try live.start(io, .{ .players = 1 });
    defer live.deinit();
    var config = try fixtures.config(&.{live.address()});
    try config.addBackendAddress(null, (try hostnameBackend("held.test", 19133)).address);
    config.health_interval_ms = 200;
    config.health_timeout_ms = 100;
    var running: RunningWorkers = undefined;
    try running.start(held_io, config);
    defer running.deinit();
    defer HeldLookup.release.set(io);
    try HeldLookup.entered.waitTimeout(io, fixtures.millis(5_000));
    try statusIs(&running, 1, .unhealthy);
    try expectAdvertised(&running, 1);
    live.players.store(5, .monotonic);
    try expectAdvertised(&running, 5);
}

test "the server list shows the summed players of healthy backends" {
    var first: Backend = undefined;
    try first.start(io, .{ .players = 7 });
    defer first.deinit();
    var second: Backend = undefined;
    try second.start(io, .{ .players = 5 });
    defer second.deinit();

    var running: RunningWorkers = undefined;
    try startWorkers(&running, &.{ &first, &second });
    defer running.deinit();
    try expectAdvertised(&running, 12);

    second.players.store(9, .monotonic);
    try expectAdvertised(&running, 16);
}

test "a dead backend is skipped, then used again once it recovers" {
    var live: Backend = undefined;
    try live.start(io, .{ .players = 1 });
    defer live.deinit();
    var dead: Backend = undefined;
    try dead.start(io, .{ .players = 2, .serving = false });
    defer dead.deinit();

    var running: RunningWorkers = undefined;
    try startWorkers(&running, &.{ &live, &dead });
    defer running.deinit();
    try statusIs(&running, 0, .healthy);
    try statusIs(&running, 1, .unhealthy);
    try expectAdvertised(&running, 1);

    var players: [4]Player = undefined;
    var connected: usize = 0;
    defer for (players[0..connected]) |*player| player.deinit();
    for (&players) |*player| {
        player.* = try .connect(io, running.address());
        connected += 1;
        try player.roundTrip("\xfehello");
    }
    try std.testing.expectEqual(@as(u32, 4), live.connects.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), dead.connects.load(.acquire));

    try dead.serve();
    try statusIs(&running, 1, .healthy);
    try expectAdvertised(&running, 3);
}

test "players are turned away quickly when every backend is down" {
    var dead: Backend = undefined;
    try dead.start(io, .{ .serving = false });
    defer dead.deinit();
    var running: RunningWorkers = undefined;
    try startWorkers(&running, &.{&dead});
    defer running.deinit();
    try statusIs(&running, 0, .unhealthy);
    try expectAdvertised(&running, 0);

    var player: Player = try .connect(io, running.address());
    defer player.deinit();
    const started = std.Io.Clock.awake.now(io);
    try player.awaitClosed();
    try std.testing.expect(started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 2_000);
}

test "a failed dial marks the backend down before the next ping" {
    const silent = try fixtures.silent(io);
    defer silent.close(io);
    const proxy_config = try fixtures.config(&.{silent.address});
    var health: bifrost.Health = .init(proxy_config.backends(), 60_000, 100);
    var running: Running = undefined;
    try running.start(io, proxy_config, .{ .health = &health });
    defer running.deinit();

    var player: Player = try .connect(io, running.address());
    defer player.deinit();
    try player.awaitClosed();
    try std.testing.expectEqual(bifrost.Health.Status.unhealthy, health.status(.of(0)));
}

const Silent = struct {
    sockets: [4]fixtures.Silent = undefined,
    len: usize = 0,

    fn open(self: *Silent, count: usize) !void {
        while (self.len < count) : (self.len += 1) self.sockets[self.len] = try fixtures.silent(io);
    }

    fn close(self: *Silent) void {
        for (self.sockets[0..self.len]) |socket| socket.close(io);
    }

    fn config(self: *const Silent, live: []const std.Io.net.IpAddress) !bifrost.Config {
        var addresses: [8]std.Io.net.IpAddress = undefined;
        for (self.sockets[0..self.len], 0..) |socket, i| addresses[i] = socket.address;
        @memcpy(addresses[self.len..][0..live.len], live);
        var result = try fixtures.config(addresses[0 .. self.len + live.len]);
        // The same deadline also covers the final live backend's handshake.
        if (live.len == 0) result.connect_timeout_ms = fixtures.dead_timeout_ms;
        return result;
    }
};

test "a backend that dies after its health check fails over to the next one" {
    var first: Backend = undefined;
    try first.start(io, .{});
    defer first.deinit();
    var second: Backend = undefined;
    try second.start(io, .{});
    defer second.deinit();
    const proxy_config = try fixtures.config(&.{ first.address(), second.address() });
    var health: bifrost.Health = .init(proxy_config.backends(), 60_000, 100);
    try health.checkAll(io);
    try std.testing.expectEqual(@as(usize, 2), health.healthyCount());
    first.pause();

    var running: Running = undefined;
    try running.start(io, proxy_config, .{ .health = &health });
    defer running.deinit();
    var player: Player = try .connect(io, running.address());
    defer player.deinit();
    // Sent mid-dial, so it has to survive the retry
    try player.send("\xfequeued");
    try player.expect("\xfequeued");
    try player.roundTrip("\xfehello");

    try std.testing.expectEqual(bifrost.Health.Status.unhealthy, health.status(.of(0)));
    try std.testing.expectEqual(bifrost.Health.Status.healthy, health.status(.of(1)));
    try std.testing.expectEqual(@as(u32, 1), second.connects.load(.acquire));
    running.stop();
    try std.testing.expectEqual(@as(u64, 1), running.stats().backend_failures);
    try std.testing.expectEqual(@as(u64, 1), running.stats().backends_connected);
}

test "a healthy backend is still tried after several others fail their dials" {
    var backends: [4]Backend = undefined;
    for (&backends) |*backend| try backend.start(io, .{});
    defer for (&backends) |*backend| backend.deinit();
    var addresses: [4]std.Io.net.IpAddress = undefined;
    for (&backends, &addresses) |*backend, *address| address.* = backend.address();
    const proxy_config = try fixtures.config(&addresses);
    var health: bifrost.Health = .init(proxy_config.backends(), 60_000, 100);
    try health.checkAll(io);
    try std.testing.expectEqual(@as(usize, 4), health.healthyCount());
    for (backends[0..3]) |*backend| backend.pause();

    var running: Running = undefined;
    try running.start(io, proxy_config, .{ .health = &health });
    defer running.deinit();
    var player: Player = try .connect(io, running.address());
    defer player.deinit();
    try player.send("þhello");
    // Three dials time out first, each after the full connect timeout
    try std.testing.expectEqualSlices(u8, "þhello", try player.next(20_000));

    running.stop();
    try std.testing.expectEqual(@as(u32, 1), backends[3].connects.load(.acquire));
    try std.testing.expectEqual(@as(u64, 3), running.stats().backend_failures);
}

test "a player skips several dead backends before reaching a live one" {
    var silent: Silent = .{};
    defer silent.close();
    try silent.open(2);
    var live: Backend = undefined;
    try live.start(io, .{});
    defer live.deinit();
    var running: Running = undefined;
    const config = try silent.config(&.{live.address()});
    try running.start(io, config, .{});
    defer running.deinit();

    var player: Player = try .connect(io, running.address());
    defer player.deinit();
    try player.send("\xfequeued");
    // Budget for both silent dials before waiting for the live echo.
    try std.testing.expectEqualSlices(u8, "\xfequeued", try player.next(4_000 + 3 * config.connect_timeout_ms));
    try player.roundTrip("\xfehello");

    running.stop();
    try std.testing.expectEqual(@as(u32, 1), live.connects.load(.acquire));
    try std.testing.expectEqual(@as(u64, 2), running.stats().backend_failures);
    try std.testing.expectEqual(@as(u64, 1), running.stats().backends_connected);
}

test "each backend is dialed once and attempts are capped when all fail" {
    // No health checks, so only the tried set stops repeat dials
    for ([_][2]usize{ .{ 2, 2 }, .{ 4, 3 } }) |case| {
        var silent: Silent = .{};
        defer silent.close();
        try silent.open(case[0]);
        var running: Running = undefined;
        try running.start(io, try silent.config(&.{}), .{});
        defer running.deinit();

        var player: Player = try .connect(io, running.address());
        defer player.deinit();
        try player.send("\xfequeued");
        try player.awaitClosed();
        try running.waitForStat(.links_closed, 1);

        running.stop();
        try std.testing.expectEqual(@as(u64, case[1]), running.stats().backend_failures);
        try std.testing.expectEqual(@as(u64, 0), running.stats().backends_connected);
    }
}

test "a player leaving mid-retry cancels the retry dial" {
    var silent: Silent = .{};
    defer silent.close();
    try silent.open(2);
    var running: Running = undefined;
    try running.start(io, try silent.config(&.{}), .{});
    defer running.deinit();

    var player: Player = try .connect(io, running.address());
    try running.waitForStat(.backend_failures, 1);
    player.deinit();
    try running.waitForStat(.links_closed, 1);

    running.stop();
    try std.testing.expectEqual(@as(u64, 1), running.stats().backend_failures);
}

test "stopping mid-retry cancels the retry dial" {
    var silent: Silent = .{};
    defer silent.close();
    try silent.open(2);
    var proxy_config = try silent.config(&.{});
    proxy_config.connect_timeout_ms = 1_000;
    var running: Running = undefined;
    try running.start(io, proxy_config, .{});
    defer running.deinit();

    var player: Player = try .connect(io, running.address());
    defer player.deinit();
    try running.waitForStat(.backend_failures, 1);

    const started = std.Io.Clock.awake.now(io);
    running.stop();
    try std.testing.expect(started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 500);
    try std.testing.expectEqual(@as(u64, 1), running.stats().backend_failures);
    try std.testing.expectEqual(@as(u64, 1), running.stats().links_closed);
    try player.awaitClosed();
}

test "a shutdown tells each player's backend before it disconnects them, and only when configured" {
    for ([_]?[]const u8{ "suko:shutdown", null }) |notice| {
        var rig: Rig = undefined;
        try rig.start(.{ .shutdown_notice = notice });
        defer rig.deinit();
        rig.running.stop();
        if (notice == null) {
            try std.testing.expectEqual(@as(u32, 0), rig.a.shutdown_notices.load(.acquire));
        } else try fixtures.waitFor(io, &rig.a.shutdown_notices, 1);
    }
}
