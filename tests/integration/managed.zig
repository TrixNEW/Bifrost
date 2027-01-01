const std = @import("std");
const bifrost = @import("bifrost");
const fixtures = @import("../support/fixtures.zig");
const managed = @import("../support/managed.zig");
const bedrock = @import("../support/bedrock.zig");
const FailOnce = @import("../support/FailOnce.zig");

const Running = fixtures.Running;
const gpa = std.testing.allocator;
const io = std.testing.io;
const current_version = bedrock.current_version;

const Setup = struct {
    proxy_key: managed.Ecdsa.KeyPair,
    keys: bifrost.Keys,
    backend: managed.Backend,
    running: Running,

    fn start(self: *Setup, backend_trusts: managed.Ecdsa.PublicKey) !void {
        return self.startWith(backend_trusts, false, null);
    }

    fn startWith(self: *Setup, backend_trusts: managed.Ecdsa.PublicKey, external_transfers: bool, packet_limit: ?u32) !void {
        self.proxy_key = try managed.proxyKey(1);
        self.keys = try managed.keySet();
        errdefer self.keys.deinit();
        try self.backend.start(io, backend_trusts);
        errdefer self.backend.deinit();
        var config = try managed.config(&.{self.backend.address()});
        config.external_transfers = external_transfers;
        if (packet_limit) |limit| config.player_packets_per_second = limit;
        try self.running.start(io, config, self.options());
    }

    fn options(self: *Setup) Running.Options {
        return .{ .auth = .{ .verify = &self.keys }, .proxy_key = self.proxy_key };
    }

    fn deinit(self: *Setup) void {
        self.running.deinit();
        self.backend.deinit();
        self.keys.deinit();
    }
};

fn trusted() !managed.Ecdsa.PublicKey {
    return (try managed.proxyKey(1)).public_key;
}

test "a managed player logs in to a backend as the proxy and relays game packets" {
    var setup: Setup = undefined;
    try setup.startWith(try trusted(), false, 0);
    defer setup.deinit();

    const player = try managed.Player.connect(io, setup.running.address(), 2);
    defer player.destroy();
    try player.login("Steve", "2535400000000001");
    // DTLS carries the encryption, Minecraft's own is never turned on
    try std.testing.expect(!player.session.encrypted());
    try player.spawn();
    try player.echo("hello");
    try player.echo(&@as([3000]u8, @splat('x')));
    try player.echo(&@as([64 * 1024]u8, @splat('y')));

    try std.testing.expectEqualStrings("Steve", setup.backend.name());
    try std.testing.expectEqual(@as(usize, 0), setup.backend.identity_xuid_len);
    try std.testing.expect(!setup.backend.identity_online);
    // Backends like Quark match the dialing key against the Login signer
    try std.testing.expectEqualSlices(u8, &setup.proxy_key.public_key.toUncompressedSec1(), &setup.backend.server.lastDialer().?.toUncompressedSec1());
    setup.running.stop();
    const stats = setup.running.stats();
    try std.testing.expectEqual(@as(u64, 1), stats.logins_verified);
    try std.testing.expectEqual(@as(u64, 1), stats.proxy_logins);
    try std.testing.expectEqual(@as(u64, 0), stats.logins_observed);
    // Snappy on the backend, deflate to the player
    try std.testing.expectEqual(@as(u64, 0), stats.managed_relayed_batches);
    try std.testing.expect(stats.managed_relay_incompatible != 0);
}

test "matching compression relays in-game batches without decoding them" {
    // Unless any Transfer address is allowed, backend batches are still read for Transfer packets
    for ([_]bool{ true, false }, [_]u64{ 6, 3 }) |external, relayed| {
        var setup: Setup = undefined;
        try setup.startWith(try trusted(), external, 0);
        defer setup.deinit();
        setup.backend.deflate = true;

        const player = try managed.Player.connect(io, setup.running.address(), 2);
        defer player.destroy();
        try player.login("Steve", "2535400000000001");
        try player.spawn();
        try player.echo("hello");
        try player.echo(&@as([3000]u8, @splat('x')));
        try player.echo(&@as([64 * 1024]u8, @splat('y')));

        setup.running.stop();
        try std.testing.expectEqual(relayed, setup.running.stats().managed_relayed_batches);
    }
}

test "a metered player can close a virtual screen opened by an opaque backend batch" {
    var setup: Setup = undefined;
    try setup.startWith(try trusted(), true, null);
    defer setup.deinit();
    setup.backend.deflate = true;
    const player = try managed.Player.connect(io, setup.running.address(), 2);
    defer player.destroy();
    try player.login("Steve", "2535400000000001");
    try player.spawn();
    var buffer: [128]u8 = undefined;
    try player.send(&.{try managed.rawPacket(&buffer, managed.game_packet_id, "virtual")});
    while (player.received(.virtual_container_open) == 0) try player.pump();
    try player.send(&.{try managed.typedPacket(&buffer, .{ .virtual_container_close = .{ .session_id = 1, .kind = .closed, .cause = .user_closed } })});
    try player.echo("done");
    try std.testing.expectEqual(@as(u32, 1), setup.backend.virtual_closes.load(.acquire));
    setup.running.stop();
    try std.testing.expectEqual(@as(u64, 2), setup.running.stats().managed_relayed_batches);
}

test "with somewhere to transfer to, managed traffic is decoded but not encoded again" {
    const proxy_key = try managed.proxyKey(1);
    var keys = try managed.keySet();
    defer keys.deinit();
    var backends: [2]managed.Backend = undefined;
    try backends[0].start(io, proxy_key.public_key);
    defer backends[0].deinit();
    try backends[1].start(io, proxy_key.public_key);
    defer backends[1].deinit();
    backends[0].deflate = true;
    backends[1].deflate = true;
    var running: Running = undefined;
    try running.start(io, try managed.config(&.{ backends[0].address(), backends[1].address() }), .{ .auth = .{ .verify = &keys }, .proxy_key = proxy_key });
    defer running.deinit();

    const player = try managed.Player.connect(io, running.address(), 2);
    defer player.destroy();
    try player.login("Steve", "2535400000000001");
    try player.spawn();
    try player.echo(&@as([3000]u8, @splat('x')));
    try player.echo(&@as([64 * 1024]u8, @splat('y')));

    running.stop();
    const stats = running.stats();
    try std.testing.expectEqual(@as(u64, 0), stats.managed_relayed_batches);
    try std.testing.expect(stats.managed_decoded_batches >= 4);
    // Nothing touched the echoes, so all four went out as the frames they came in
    try std.testing.expect(stats.managed_reused_batches >= 4);
}

test "a batch a plugin or the proxy changed is encoded again" {
    var setup: Setup = undefined;
    try setup.start(try trusted());
    defer setup.deinit();

    const player = try managed.Player.connect(io, setup.running.address(), 2);
    defer player.destroy();
    try player.login("Steve", "2535400000000001");
    try player.spawn();
    try player.echo(&@as([3000]u8, @splat('x')));

    setup.running.stop();
    // Snappy on the backend and deflate to the player can't share a frame
    try std.testing.expectEqual(@as(u64, 0), setup.running.stats().managed_reused_batches);
}

test "a forged login never reaches the backend" {
    var setup: Setup = undefined;
    try setup.start(try trusted());
    defer setup.deinit();

    const player = try managed.Player.connect(io, setup.running.address(), 2);
    defer player.destroy();
    try player.settings(current_version);
    try player.sendLogin("Steve", "2535400000000001", try managed.proxyKey(3));
    try player.awaitClosed();

    setup.running.stop();
    try std.testing.expectEqual(@as(u64, 1), setup.running.stats().logins_rejected);
    try std.testing.expectEqual(@as(u64, 0), setup.running.stats().proxy_logins);
    try std.testing.expectEqual(@as(u64, 0), setup.running.stats().backends_connected);
    try std.testing.expectEqual(@as(u32, 0), setup.backend.logins.load(.acquire));
}

test "a client on another protocol version is told which side is outdated" {
    var setup: Setup = undefined;
    try setup.start(try trusted());
    defer setup.deinit();

    const newer = try managed.Player.connect(io, setup.running.address(), 2);
    defer newer.destroy();
    try std.testing.expectEqual(.loginfailed_serverold, try newer.refusedSettings(current_version + 1));
    try newer.awaitClosed();

    const older = try managed.Player.connect(io, setup.running.address(), 3);
    defer older.destroy();
    try std.testing.expectEqual(.loginfailed_clientold, try older.refusedSettings(current_version - 1));
    try older.awaitClosed();
}

test "a backend that doesn't trust the proxy key refuses the player" {
    var setup: Setup = undefined;
    try setup.start((try managed.proxyKey(7)).public_key);
    defer setup.deinit();

    const player = try managed.Player.connect(io, setup.running.address(), 2);
    defer player.destroy();
    try player.settings(current_version);
    try player.sendLogin("Steve", "2535400000000001", player.key);
    try player.awaitClosed();

    setup.running.stop();
    try std.testing.expectEqual(@as(u64, 1), setup.running.stats().proxy_logins);
    try std.testing.expectEqual(@as(u32, 0), setup.backend.logins.load(.acquire));
}

test "a backend's refusal reaches the player before the link closes" {
    var setup: Setup = undefined;
    try setup.start(try trusted());
    defer setup.deinit();
    setup.backend.refuse = true;

    const player = try managed.Player.connect(io, setup.running.address(), 2);
    defer player.destroy();
    try std.testing.expectError(error.LoginRefused, player.login("Steve", "2535400000000001"));
    try player.awaitClosed();
}

test "the player leaving closes the backend session" {
    var setup: Setup = undefined;
    try setup.start(try trusted());
    defer setup.deinit();

    const player = try managed.Player.connect(io, setup.running.address(), 2);
    try player.login("Steve", "2535400000000001");
    try player.spawn();
    player.destroy();
    try fixtures.waitFor(io, &setup.backend.disconnects, 1);
    try setup.running.waitForStat(.links_closed, 1);
}

test "a backend disconnect closes the managed player" {
    var setup: Setup = undefined;
    try setup.start(try trusted());
    defer setup.deinit();

    const player = try managed.Player.connect(io, setup.running.address(), 2);
    defer player.destroy();
    try player.login("Steve", "2535400000000001");
    try player.spawn();
    var buffer: [16]u8 = undefined;
    try player.send(&.{try managed.rawPacket(&buffer, managed.game_packet_id, "kick")});
    try player.awaitClosed();
    try setup.running.waitForStat(.links_closed, 1);
}

test "disconnects during admission leave room for the next managed player" {
    var setup: Setup = undefined;
    try setup.start(try trusted());
    defer setup.deinit();

    for (0..4) |_| {
        const player = try managed.Player.connect(io, setup.running.address(), 2);
        player.destroy();
    }
    {
        const player = try managed.Player.connect(io, setup.running.address(), 2);
        defer player.destroy();
        try player.settings(current_version);
    }
    try fixtures.waitFor(io, &setup.running.proxy.admission.active, 0);
    setup.running.stop();
    const stats = setup.running.stats();
    try std.testing.expectEqual(stats.sessions_accepted, stats.links_closed);
}

test "leaving at every login stage frees the managed link" {
    var setup: Setup = undefined;
    try setup.start(try trusted());
    defer setup.deinit();

    for (0..4) |stage| {
        {
            const player = try managed.Player.connect(io, setup.running.address(), 2);
            defer player.destroy();
            // A local dial can finish before the proxy has accepted the link.
            if (stage == 0) try setup.running.waitForStat(.sessions_accepted, 1);
            if (stage >= 1) try player.settings(current_version);
            if (stage >= 2) try player.sendLogin("Steve", "2535400000000001", player.key);
            if (stage >= 3) try player.awaitLoginStatus();
        }
        try setup.running.waitForStat(.links_closed, stage + 1);
    }
    setup.running.stop();
    try std.testing.expectEqual(@as(u64, 4), setup.running.stats().sessions_accepted);
}

test "leaving while the backend dial is pending cancels it" {
    const silent = try fixtures.silent(io);
    defer silent.close(io);
    var keys = try managed.keySet();
    defer keys.deinit();
    var proxy_config = try managed.config(&.{silent.address});
    proxy_config.connect_timeout_ms = 60_000;
    var running: Running = undefined;
    try running.start(io, proxy_config, .{ .auth = .{ .verify = &keys }, .proxy_key = try managed.proxyKey(1) });
    defer running.deinit();

    // The player's login doesn't wait for the backend
    const player = try managed.Player.connect(io, running.address(), 2);
    try player.settings(current_version);
    try player.sendLogin("Steve", "2535400000000001", player.key);
    player.destroy();
    try running.waitForStat(.links_closed, 1);

    running.stop();
    try std.testing.expectEqual(@as(u64, 0), running.stats().backends_connected);
    try std.testing.expectEqual(@as(u64, 0), running.stats().proxy_logins);
}

test "stopping the proxy frees managed links in every state" {
    var setup: Setup = undefined;
    try setup.start(try trusted());
    defer setup.deinit();

    const playing = try managed.Player.connect(io, setup.running.address(), 2);
    defer playing.destroy();
    try playing.login("Steve", "2535400000000001");
    try playing.spawn();
    const joining = try managed.Player.connect(io, setup.running.address(), 3);
    defer joining.destroy();
    try joining.settings(current_version);

    setup.running.stop();
    try std.testing.expectEqual(@as(u64, 2), setup.running.stats().links_closed);
    try playing.awaitClosed();
    try joining.awaitClosed();
}

test "stopping tells managed players why before closing them" {
    var setup: Setup = undefined;
    try setup.start(try trusted());
    defer setup.deinit();
    const player = try managed.Player.connect(io, setup.running.address(), 2);
    defer player.destroy();
    try player.login("Steve", "2535400000000001");
    try player.spawn();

    setup.running.stop();
    while (player.received(.disconnect) == 0) try player.pump();
    try player.awaitClosed();
    try std.testing.expectEqual(@as(u64, 1), setup.running.stats().links_closed);
}

test "passthrough ignores the proxy key and relays bytes untouched" {
    var backend: fixtures.Backend = undefined;
    try backend.start(io, .{});
    defer backend.deinit();
    var running: Running = undefined;
    try running.start(io, try fixtures.config(&.{backend.address()}), .{ .proxy_key = try managed.proxyKey(1) });
    defer running.deinit();

    var player: fixtures.Player = try .connect(io, running.address());
    defer player.deinit();
    try player.roundTrip("\xfenot a bedrock batch");

    running.stop();
    try std.testing.expectEqual(@as(u64, 0), running.stats().proxy_logins);
    try std.testing.expectEqual(@as(u64, "\xfenot a bedrock batch".len), running.stats().bytes_to_backend);
}

test "managed mode needs a proxy key and verified logins" {
    var keys = try managed.keySet();
    defer keys.deinit();
    const proxy_config = try managed.config(&.{fixtures.nowhere});
    var transport: bifrost.NetherNet = undefined;
    try std.testing.expectError(error.MissingProxyKey, bifrost.Proxy.create(gpa, io, proxy_config, .{ .transport = &transport, .auth = .{ .verify = &keys } }));
    try std.testing.expectError(error.ManagedNeedsVerifiedLogins, bifrost.Proxy.create(gpa, io, proxy_config, .{ .transport = &transport, .proxy_key = try managed.proxyKey(1) }));
}

test "session modes allocate only their own protocol state and clean up failures" {
    var keys = try managed.keySet();
    defer keys.deinit();
    for ([_]bool{ false, true }) |is_managed| try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator, key_set: *bifrost.Keys, use_managed: bool) !void {
            var proxy_config = try fixtures.config(&.{fixtures.nowhere});
            if (use_managed) proxy_config.session_mode = .managed;
            var transport: bifrost.NetherNet = undefined;
            const proxy = try bifrost.Proxy.create(allocator, io, proxy_config, .{
                .transport = &transport,
                .auth = .{ .verify = key_set },
                .proxy_key = try managed.proxyKey(1),
            });
            defer proxy.destroy();
            try std.testing.expectEqual(use_managed, proxy.observer_pool == null);
            try std.testing.expectEqual(use_managed, proxy.env.observer_pool == null);
            const peer: bifrost.Peer = .{ .connection = .{ .nethernet = undefined } };
            const link = try bifrost.Proxy.Link.create(&proxy.env, peer, fixtures.loopback);
            defer link.release();
            try std.testing.expectEqual(use_managed, link.observer == null);
            try std.testing.expectEqual(use_managed, link.managed != null);
            if (link.observer) |*observer| try std.testing.expect(observer.tap.pool == &proxy.observer_pool.?);
        }
    }.run, .{ &keys, is_managed });
}

test "an allocation failure anywhere in a managed login fails cleanly" {
    var keys = try managed.keySet();
    defer keys.deinit();
    const proxy_key = try managed.proxyKey(1);
    var backend: managed.Backend = undefined;
    try backend.start(io, proxy_key.public_key);
    defer backend.deinit();
    const options: Running.Options = .{ .auth = .{ .verify = &keys }, .proxy_key = proxy_key };
    const proxy_config = try managed.config(&.{backend.address()});

    var counting: FailOnce = .{ .child = gpa, .fail_at = std.math.maxInt(usize) };
    // The backend dial starts once the login is verified, which slow Debug builds can stretch past a second
    try std.testing.expect(try playThrough(&counting, proxy_config, options, 10_000));
    for (0..counting.allocations()) |fail_at| {
        var failing: FailOnce = .{ .child = gpa, .fail_at = fail_at };
        _ = try playThrough(&failing, proxy_config, options, 1_000);
    }
}

fn playThrough(allocator: *FailOnce, proxy_config: bifrost.Config, options: Running.Options, timeout_ms: i64) !bool {
    var running: Running = undefined;
    running.startWith(io, allocator.allocator(), proxy_config, options) catch return false;
    defer running.deinit();
    const player = managed.Player.connect(io, running.address(), 2) catch return false;
    defer player.destroy();
    player.timeout_ms = timeout_ms;
    player.login("Steve", "2535400000000001") catch return false;
    player.spawn() catch return false;
    player.echo("hello") catch return false;
    return true;
}

test "logins past the pending cap are refused while players in game carry on" {
    var setup: Setup = undefined;
    setup.proxy_key = try managed.proxyKey(1);
    setup.keys = try managed.keySet();
    defer setup.keys.deinit();
    try setup.backend.start(io, try trusted());
    defer setup.backend.deinit();
    var config = try managed.config(&.{setup.backend.address()});
    config.max_pending_logins = 2;
    try setup.running.start(io, config, setup.options());
    defer setup.running.deinit();

    const playing = try managed.Player.connect(io, setup.running.address(), 2);
    defer playing.destroy();
    try playing.login("Steve", "2535400000000001");
    try playing.spawn();

    var idle: [2]*managed.Player = undefined;
    for (&idle, 3..) |*player, seed| {
        player.* = try managed.Player.connect(io, setup.running.address(), @intCast(seed));
        try player.*.settings(current_version);
    }
    // A turned-away player can lose the race and see its dial fail instead of the close
    if (managed.Player.connect(io, setup.running.address(), 5)) |extra| {
        defer extra.destroy();
        try extra.awaitClosed();
    } else |_| {}
    try playing.echo("still here");
    try std.testing.expectEqual(@as(u32, 1), setup.backend.logins.load(.acquire));

    for (idle) |player| player.destroy();
    try setup.running.waitForStat(.links_closed, 2);
    const late = try managed.Player.connect(io, setup.running.address(), 6);
    defer late.destroy();
    try late.login("Alex", "2535400000000002");

    setup.running.stop();
    try std.testing.expectEqual(@as(u64, 1), setup.running.stats().sessions_rejected);
    try std.testing.expectEqual(@as(u64, 2), setup.running.stats().backends_connected);
}

test "an account logging in again ends its older session" {
    var setup: Setup = undefined;
    try setup.start(try trusted());
    defer setup.deinit();

    const old = try managed.Player.connect(io, setup.running.address(), 2);
    defer old.destroy();
    try old.login("Steve", "2535400000000001");
    try old.spawn();
    const new = try managed.Player.connect(io, setup.running.address(), 3);
    defer new.destroy();
    try new.login("Steve", "2535400000000001");
    try new.spawn();

    while (old.received(.disconnect) == 0) try old.pump();
    try old.awaitClosed();
    try new.echo("hello");
    try std.testing.expectEqual(@as(u64, 1), setup.running.proxy.admission.counters.displaced.load(.monotonic));
}

test "a player sending more packets than the rate allows is closed" {
    for ([_]bool{ false, true }) |deflate| {
        var setup: Setup = undefined;
        try setup.startWith(try trusted(), false, 16);
        defer setup.deinit();
        setup.backend.deflate = deflate;

        const player = try managed.Player.connect(io, setup.running.address(), 2);
        defer player.destroy();
        try player.login("Steve", "2535400000000001");
        try player.spawn();
        var storage: [128][16]u8 = undefined;
        var packets: [128][]const u8 = undefined;
        for (&packets, &storage) |*packet, *buffer| packet.* = try managed.rawPacket(buffer, managed.game_packet_id, "spam");
        if (deflate) {
            // Over-budget packets must never reach the virtual screen handler.
            const close = @import("bedrock_protocol").Current.packetId(.virtual_container_close).?;
            packets[127] = try managed.rawPacket(&storage[127], close, "");
        }
        try player.send(&packets);
        try player.awaitClosed();

        setup.running.stop();
        try std.testing.expectEqual(@as(u64, 1), setup.running.stats().packet_floods);
    }
}
