const std = @import("std");
const bifrost = @import("bifrost");
const protocol = @import("bedrock_protocol");
const fixtures = @import("../support/fixtures.zig");
const managed = @import("../support/managed.zig");
const net = @import("../support/net.zig");
const Rig = @import("../support/rig.zig").Rig;

const io = std.testing.io;
const gpa = std.testing.allocator;
const Over = managed.Backend.Over;

fn play(player_over: net.Transport, backend_over: Over) !void {
    // With the same compression on both legs, frames are passed on without encoding them again
    for ([_]bool{ false, true }) |deflate| try playWith(player_over, backend_over, deflate);
}

fn playWith(player_over: net.Transport, backend_over: Over, deflate: bool) !void {
    var rig: Rig = undefined;
    try rig.start(.{ .player_over = player_over, .a_over = backend_over, .deflate = deflate });
    defer rig.deinit();
    try std.testing.expectEqualStrings("Steve", rig.a.name());
    try std.testing.expectEqual(@as(u32, @intFromBool(backend_over == .raknet)), rig.a.handshakes.load(.acquire));
    // Past one datagram and past one ordered window, both ways
    for ([_]usize{ 1, 1_400, 60_000, 200_000 }) |len| {
        const payload = try gpa.alloc(u8, len);
        defer gpa.free(payload);
        io.random(payload);
        try rig.player.echo(payload);
    }
    for (0..200) |i| {
        var text: [16]u8 = undefined;
        try rig.player.echo(try std.fmt.bufPrint(&text, "tick {d}", .{i}));
    }
}

test "a RakNet player plays on a NetherNet backend" {
    try play(.raknet, .nethernet);
}

test "a RakNet player plays on a RakNet backend" {
    try play(.raknet, .raknet);
}

test "a NetherNet player plays on a RakNet backend" {
    try play(.nethernet, .raknet);
}

test "a RakNet backend without encryption takes players from both transports" {
    try play(.raknet, .raknet_plain);
    try play(.nethernet, .raknet_plain);
}

test "players move between NetherNet and RakNet backends and back" {
    var rig: Rig = undefined;
    try rig.start(.{ .player_over = .raknet, .b_over = .raknet });
    defer rig.deinit();
    for (1..4) |round| {
        try rig.transfer(1);
        try rig.waitFor(.transfers_committed, round * 2 - 1);
        try rig.expectOn(&rig.b);
        try rig.transfer(0);
        try rig.waitFor(.transfers_committed, round * 2);
        try rig.expectOn(&rig.a);
    }
    try std.testing.expectEqual(@as(u32, 3), rig.b.handshakes.load(.acquire));
}

test "a RakNet login the sender can't decrypt for never reaches a backend" {
    var rig: Rig = undefined;
    try rig.start(.{ .player_over = .raknet });
    defer rig.deinit();
    const logins = rig.a.logins.load(.acquire);

    // A captured Login, replayed by someone without its private key
    const thief = try managed.Player.connectOver(.raknet, io, rig.running.raknetAddress(), 3, managed.limits);
    defer thief.destroy();
    try thief.settings(@intCast(protocol.Current.protocol_number));
    try thief.sendLogin("Alex", "2535400000000009", thief.key);
    try thief.encrypt(try managed.proxyKey(200));
    try thief.awaitClosed();
    try std.testing.expectEqual(logins, rig.a.logins.load(.acquire));
    try rig.expectOn(&rig.a);
}

test "a RakNet login without the encryption handshake goes no further" {
    var rig: Rig = undefined;
    try rig.start(.{ .player_over = .raknet });
    defer rig.deinit();
    const logins = rig.a.logins.load(.acquire);
    const player = try managed.Player.connectOver(.raknet, io, rig.running.raknetAddress(), 3, managed.limits);
    defer player.destroy();
    try player.settings(@intCast(protocol.Current.protocol_number));
    try player.sendLogin("Alex", "2535400000000009", player.key);
    {
        var packets = try player.receive();
        defer packets.deinit();
        try std.testing.expect(packets.next().?.kind == .server_to_client_handshake);
    }
    // Plain packets where only encrypted ones may follow
    var garbage: [40]u8 = @splat(0xa5);
    garbage[0] = 0xfe;
    try player.connection.send(&garbage, .reliable);
    try player.awaitClosed();
    try std.testing.expectEqual(logins, rig.a.logins.load(.acquire));
}

test "a pinned RakNet backend has to prove its key" {
    const proxy_key = try managed.proxyKey(1);
    var keys = try managed.keySet();
    defer keys.deinit();
    var backend: managed.Backend = undefined;
    try backend.startOver(.raknet, io, proxy_key.public_key, .normal, .{});
    defer backend.deinit();
    for ([_]bool{ true, false }) |matches| {
        var config = try managed.config(&.{backend.address()});
        config.backend_storage[0].transport = .raknet;
        config.backend_storage[0].identity_key = if (matches) backend.key.public_key else (try managed.proxyKey(78)).public_key;
        var running: fixtures.Running = undefined;
        try running.start(io, config, .{ .auth = .{ .verify = &keys }, .proxy_key = proxy_key });
        defer running.deinit();
        const player = try managed.Player.connect(io, running.address(), 2);
        defer player.destroy();
        const admitted = backend.handshakes.load(.acquire);
        if (matches) {
            try player.login("Steve", "2535400000000001");
            try player.spawn();
            try player.echo("proven");
        } else {
            try std.testing.expect(std.meta.isError(player.login("Steve", "2535400000000001")));
            try player.awaitClosed();
            try std.testing.expectEqual(admitted, backend.handshakes.load(.acquire));
        }
    }
}

test "a backend closing over RakNet closes the player's connection" {
    var rig: Rig = undefined;
    try rig.start(.{ .player_over = .raknet, .a_over = .raknet });
    defer rig.deinit();
    var buffer: [16]u8 = undefined;
    try rig.player.send(&.{try managed.rawPacket(&buffer, managed.game_packet_id, "kick")});
    try rig.player.awaitClosed();
    try rig.running.waitForStat(.links_active, 0);
}

test "a RakNet player reads why they were disconnected before the connection closes" {
    var rig: Rig = undefined;
    try rig.start(.{ .player_over = .raknet });
    defer rig.deinit();
    // The same account again ends the first session
    const again = try managed.Player.connectOver(.raknet, io, rig.running.raknetAddress(), 2, managed.limits);
    defer again.destroy();
    try again.login("Steve", "2535400000000001");
    while (rig.player.received(.disconnect) == 0) try rig.player.pump();
    try rig.player.awaitClosed();
    try again.spawn();
    try again.echo("took over");
}

test "a RakNet player leaving frees the link and tells the backend" {
    var rig: Rig = undefined;
    try rig.start(.{ .player_over = .raknet, .a_over = .raknet });
    defer rig.deinit();
    try rig.player.connection.closeGracefully();
    try rig.running.waitForStat(.links_active, 0);
    try fixtures.waitFor(io, &rig.a.disconnects, 1);
}

test "a RakNet player that stops reading is dropped without holding up others" {
    var rig: Rig = undefined;
    try rig.start(.{ .player_over = .raknet, .slow_player_timeout_ms = 500 });
    defer rig.deinit();
    const other = try managed.Player.connectOver(.raknet, io, rig.running.raknetAddress(), 3, managed.limits);
    defer other.destroy();
    try other.login("Alex", "2535400000000009");
    try other.spawn();

    // The player's network task acknowledges on its own, so hold it up as a dead link would
    var buffer: [16]u8 = undefined;
    try rig.player.send(&.{try managed.rawPacket(&buffer, managed.game_packet_id, "torrent")});
    const link = &rig.player.connection.end.raknet.end.backend.mutex;
    link.lockUncancelable(io);
    defer link.unlock(io);
    for (0..500) |_| {
        if (rig.stats().slow_players == 1) break;
        try other.echo("still quick");
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try rig.running.waitForStat(.slow_players, 1);
    try rig.running.waitForStat(.links_active, 1);
    try other.echo("unharmed");
}

test "a RakNet player that falls behind for a moment loses nothing" {
    var rig: Rig = undefined;
    try rig.start(.{ .player_over = .raknet, .a_over = .raknet });
    defer rig.deinit();
    var buffer: [16]u8 = undefined;
    try rig.player.send(&.{try managed.rawPacket(&buffer, managed.game_packet_id, "torrent")});
    {
        const link = &rig.player.connection.end.raknet.end.backend.mutex;
        link.lockUncancelable(io);
        defer link.unlock(io);
        // Longer than it takes to fill every queue between the backend and the player
        try io.sleep(.fromMilliseconds(1_500), .awake);
    }
    const received = try gpa.alloc(u8, 70_000);
    defer gpa.free(received);
    for (0..managed.Backend.torrent_messages) |_| try std.testing.expectEqual(64 * 1024, (try rig.player.nextGamePacket(received)).len);
    try std.testing.expect(rig.stats().backlog_pauses >= 1);
    try rig.player.echo("caught up");
}

test "workers serve RakNet beside NetherNet, answer pings and close with players online" {
    var keys = try managed.keySet();
    defer keys.deinit();
    const proxy_key = try managed.proxyKey(1);
    var backend: managed.Backend = undefined;
    try backend.startOver(.raknet, io, proxy_key.public_key, .normal, .{});
    defer backend.deinit();
    var config = try managed.config(&.{backend.address()});
    config.workers = 2;
    config.max_players = 100;
    config.health_interval_ms = 300;
    config.health_timeout_ms = 200;
    config.raknet_bind = net.loopback;
    config.raknet_handshakes_per_second_per_ip = 1_000;
    config.backend_storage[0].transport = .raknet;
    var workers: fixtures.RunningWorkers = undefined;
    try workers.startWith(io, gpa, config, .{ .identity = fixtures.identity(io), .auth = .{ .verify = &keys }, .proxy_key = proxy_key });
    defer workers.deinit();
    const address = workers.workers.raknetAddress().?;

    var players: [4]*managed.Player = undefined;
    var joined: usize = 0;
    defer for (players[0..joined]) |player| player.destroy();
    for (&players, 0..) |*player, i| {
        const over: net.Transport = if (i % 2 == 0) .raknet else .nethernet;
        player.* = try managed.Player.connectOver(over, io, if (over == .raknet) address else workers.address(), @intCast(10 + i), managed.limits);
        joined += 1;
        var xuid: [20]u8 = undefined;
        try player.*.login("Player", try std.fmt.bufPrint(&xuid, "{d}", .{2535400000000100 + i}));
        try player.*.spawn();
        try player.*.echo("hello");
    }
    // The backend's own count, from its server list entry to the health check to ours
    const target: bifrost.Backend.Address = .{ .ip = address };
    var players_shown: u32 = 0;
    for (0..40) |_| {
        players_shown = try bifrost.RakNet.probe(io, &target, 2_000);
        if (players_shown == managed.Backend.shown_players) break;
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    try std.testing.expectEqual(managed.Backend.shown_players, players_shown);
    try workers.stop();
    for (players) |player| try player.awaitClosed();
}

test "allocation failures in a RakNet login fail cleanly" {
    const FailOnce = @import("../support/FailOnce.zig");
    const proxy_key = try managed.proxyKey(1);
    var keys = try managed.keySet();
    defer keys.deinit();
    var backend: managed.Backend = undefined;
    try backend.startOver(.raknet, io, proxy_key.public_key, .normal, .{});
    defer backend.deinit();
    var config = try managed.config(&.{backend.address()});
    config.raknet_bind = net.loopback;
    config.backend_storage[0].transport = .raknet;
    var counting: FailOnce = .{ .child = gpa, .fail_at = std.math.maxInt(usize) };
    try std.testing.expect(try attempt(&counting, &keys, proxy_key, config, 10_000));
    for (0..counting.allocations()) |fail_at| {
        var failing: FailOnce = .{ .child = gpa, .fail_at = fail_at };
        _ = try attempt(&failing, &keys, proxy_key, config, 1_000);
    }
}

// True when the player got all the way in
fn attempt(allocator: anytype, keys: *bifrost.Keys, proxy_key: managed.Ecdsa.KeyPair, config: bifrost.Config, timeout_ms: i64) !bool {
    var running: fixtures.Running = undefined;
    running.startWith(io, allocator.allocator(), config, .{ .auth = .{ .verify = keys }, .proxy_key = proxy_key }) catch return false;
    defer running.deinit();
    const player = managed.Player.connectOver(.raknet, io, running.raknetAddress(), 2, managed.limits) catch return false;
    defer player.destroy();
    player.timeout_ms = timeout_ms;
    player.login("Steve", "2535400000000001") catch return false;
    player.spawn() catch return false;
    player.echo("made it") catch return false;
    return true;
}
