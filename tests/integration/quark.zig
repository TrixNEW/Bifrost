const std = @import("std");
const bedwire = @import("bedwire");
const bifrost = @import("bifrost");
const protocol = @import("bedrock_protocol");
const fixtures = @import("../support/fixtures.zig");
const managed = @import("../support/managed.zig");
const sample = @import("../support/sample.zig");

const io = std.testing.io;
const gpa = std.testing.allocator;
const Player = managed.Player;

const client_data =
    \\{"AnimatedImageData":[],"ArmSize":"wide","CapeData":"","CapeId":"","CapeImageHeight":0,
    \\"CapeImageWidth":0,"CapeOnClassicSkin":false,"ClientEditorConnectionIntent":0,
    \\"ClientIsEditorCapable":false,"ClientRandomId":1,"CompatibleWithClientSideChunkGen":false,
    \\"CurrentInputMode":1,"DefaultInputMode":1,"DeviceId":"integration","DeviceModel":"integration",
    \\"DeviceOS":7,"FilterProfanity":false,"GameVersion":"1.26.70","GraphicsMode":0,"GuiScale":0,
    \\"LanguageCode":"en_US","MaxViewDistance":8,"MemoryTier":0,"PersonaPieces":[],"PersonaSkin":false,
    \\"PieceTintColors":[],"PlatformOfflineId":"","PlatformOnlineId":"","PlatformType":0,
    \\"PremiumSkin":false,"ProfileHash":"","SelfSignedId":"00000000-0000-4000-8000-000000000001",
    \\"ServerAddress":"proxy","SkinAnimationData":"","SkinColor":"#000000","SkinGeometryData":"",
    \\"SkinGeometryDataEngineVersion":"","SkinId":"interop","SkinImageHeight":64,"SkinImageWidth":64,
    \\"SkinResourcePatch":"eyJnZW9tZXRyeSI6eyJkZWZhdWx0IjoiZ2VvbWV0cnkuaHVtYW5vaWQuY3VzdG9tIn19",
    \\"ThirdPartyName":"Steve","TrustedSkin":true,"UIProfile":0,"SkinData":
++ "\"" ++ @as([21844]u8, @splat('A')) ++ "AA==\"}";

test "Quark proxy-only backends support managed join, inventory, virtual containers, repeated transfers and reconnect" {
    const addresses = @import("test_options").quark_backends orelse return error.SkipZigTest;
    const proxy_key = try bifrost.loadProxyKey(io, @import("test_options").quark_proxy_key orelse return error.MissingQuarkProxyKey);
    var parts = std.mem.splitScalar(u8, addresses, ',');
    const address_a = try std.Io.net.IpAddress.parseLiteral(parts.next() orelse return error.MissingQuarkAddress);
    const address_b = try std.Io.net.IpAddress.parseLiteral(parts.next() orelse return error.MissingQuarkAddress);
    if (parts.next() != null) return error.TooManyQuarkAddresses;

    try std.testing.expectError(error.Forbidden, fixtures.Player.connect(io, address_a));

    try managedQuark(try managed.config(&.{ address_a, address_b }), proxy_key);
}

test "Quark Iris managed join, inventory, virtual containers, repeated transfers and reconnect" {
    const path = @import("test_options").quark_iris_config orelse return error.SkipZigTest;
    var diag: bifrost.Diagnostic = .{};
    var config = bifrost.loadConfig(gpa, io, path, &diag) catch |err| {
        std.debug.print("Iris configuration: {f}\n", .{diag});
        return err;
    };
    if (config.backends().len != 2) return error.ExpectedTwoIrisBackends;
    for (config.backends()) |*backend| if (backend.transport == .nethernet) return error.ExpectedIris;
    config.bind = .{ .ip4 = .loopback(0) };
    config.joinAll();
    try managedQuark(config, try bifrost.loadProxyKey(io, config.proxyKeyFile().?));
}

fn managedQuark(input: bifrost.Config, proxy_key: bedwire.crypto.spki.Ecdsa.KeyPair) !void {
    var config = input;
    var keys = try managed.keySet();
    defer keys.deinit();
    config.private_backend_ice = true;
    try config.setIceBind("127.0.0.1");
    config.transfer_phase_timeout_ms = 15_000;
    config.transfer_timeout_ms = 30_000;
    var running: fixtures.Running = undefined;
    try running.start(io, config, .{ .auth = .{ .verify = &keys }, .proxy_key = proxy_key });
    defer running.deinit();

    if (running.proxy.scheduler.iris) |iris| {
        for (0..config.backends().len) |index| _ = try iris.probe(index, 5000);
    }
    const hops = @as(usize, 6) * @max(1, @import("test_options").soak);
    {
        const player = try Player.connectWithLimits(io, running.address(), 2, bifrost.Managed.limits);
        defer player.destroy();
        try join(player, .fixture_signed);
        try gameplay(player, 5);
        try takeFromVirtual(player, try awaitVirtualOpen(player, 1), -1);
        for (1..hops + 1) |hop| {
            try running.proxy.requestTransfer(1, .of(@intCast(hop % 2)));
            try pumpUntil(player, Committed{ .running = &running, .transfers = hop, .changes = player.changes.items.len });
            const request = try player.last(.virtual_container_close);
            try std.testing.expectEqual(.request, request.kind);
            try std.testing.expectEqual(.server_requested, request.cause);
            // Each backend numbers its containers from 1, so the next backend's open reuses the id the proxy closed
            const open = try awaitVirtualOpen(player, hop + 1);
            try std.testing.expectEqual(request.session_id, open.session_id);
            try closeVirtual(player, open.session_id, .server_requested);
            try gameplay(player, @intCast(5 - hop % 2));
        }
        const open = try player.last(.virtual_container_open);
        try takeFromVirtual(player, open, -3);
        try closeVirtual(player, open.session_id, .user_closed);
        const stats = running.proxy.stats.snapshot();
        try std.testing.expectEqual(@as(u64, hops), stats.transfers_committed);
        try std.testing.expectEqual(@as(u64, 0), stats.transfers_failed_before_commit + stats.transfers_failed_after_commit + stats.transfers_timed_out);
    }
    try running.waitForStat(.links_closed, 1);

    const player = try Player.connectWithLimits(io, running.address(), 2, bifrost.Managed.limits);
    defer player.destroy();
    try join(player, .fixture_signed);
    try gameplay(player, 5);
}

test "Quark movement and attack latency with chunk traffic" {
    const path = @import("test_options").quark_benchmark orelse return error.SkipZigTest;
    var diag: bifrost.Diagnostic = .{};
    var config = bifrost.loadConfig(gpa, io, path, &diag) catch |err| {
        std.debug.print("Benchmark configuration: {f}\n", .{diag});
        return err;
    };
    config.bind = .{ .ip4 = .loopback(0) };
    config.joinAll();
    config.private_backend_ice = true;
    try config.setIceBind("127.0.0.1");
    const key = try bifrost.loadProxyKey(io, config.proxyKeyFile() orelse return error.MissingQuarkProxyKey);
    var keys = try managed.keySet();
    defer keys.deinit();
    var running: fixtures.Running = undefined;
    var counting: @import("../support/FailOnce.zig") = .{ .child = gpa, .fail_at = std.math.maxInt(usize) };
    try running.startWith(io, counting.allocator(), config, .{ .auth = .{ .verify = &keys }, .proxy_key = key });
    defer running.deinit();
    const baseline = counting.allocations();
    const count = @import("test_options").quark_players;
    if (count == 0 or count > 16) return error.InvalidPlayerCount;
    var moves: [200 * 16]u64 = undefined;
    var attacks: [moves.len]u64 = undefined;
    var tasks: [16]std.Io.Future(anyerror!void) = undefined;
    const begin = std.Io.Clock.awake.now(io);
    var started: usize = 0;
    defer for (tasks[0..started]) |*task| {
        task.cancel(io) catch {};
    };
    for (tasks[0..count], 0..) |*task, i| {
        task.* = try io.concurrent(measure, .{ running.address(), @as(u8, @intCast(i + 2)), moves[i * 200 ..][0..200], attacks[i * 200 ..][0..200] });
        started += 1;
    }
    while (started != 0) {
        started -= 1;
        try tasks[started].await(io);
    }
    const size = @as(usize, count) * 200;
    const stats = running.proxy.stats.snapshot();
    std.debug.print("Proxy allocations {d}, bytes sent to players {d}, to backends {d}\n", .{ counting.allocations() - baseline, stats.bytes_to_player, stats.bytes_to_backend });
    const elapsed = begin.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    std.debug.print("Quark {t}: {d} players, {d} pairs in {d} ms including joins\n", .{ config.backends()[0].transport, count, size, elapsed });
    for ([_][]u64{ moves[0..size], attacks[0..size] }, [_][]const u8{ "move", "attack" }) |times, label| {
        std.mem.sort(u64, times, {}, std.sort.asc(u64));
        std.debug.print("{s} RTT us p50={d} p95={d} p99={d}\n", .{ label, times[size / 2 - 1] / 1000, times[size * 95 / 100 - 1] / 1000, times[size * 99 / 100 - 1] / 1000 });
    }
}

fn measure(address: std.Io.net.IpAddress, seed: u8, moves: *[200]u64, attacks: *[200]u64) anyerror!void {
    const player = try Player.connectWithLimits(io, address, seed, bifrost.Managed.limits);
    defer player.destroy();
    var name: [16]u8 = undefined;
    var xuid: [16]u8 = undefined;
    const spawn = try joinPosition(player, .fixture_signed, try std.fmt.bufPrint(&name, "Iris{d}", .{seed}), try std.fmt.bufPrint(&xuid, "25354000000000{d:0>2}", .{seed}));
    const target = (try waitFor(player, .network_stack_latency)).creation_time;
    if (target == 0 or target > std.math.maxInt(u32)) return error.ExpectedBenchmarkTarget;
    var chunks: usize = 0;
    var chunk_bytes: usize = 0;
    const begin = std.Io.Clock.awake.now(io);
    for (moves, attacks, 1..) |*move, *attack, tick| {
        if (tick % 15 == 1) try requestRadius(player, if (tick % 30 == 1) 3 else 8);
        const yaw: u64 = if (tick % 2 == 1) 6 else 354;
        const angle: f32 = @floatFromInt(yaw);
        var pos = spawn;
        pos.x += if (tick % 2 == 1) @as(f32, 0.05) else -0.05;
        var buffers: [2][256]u8 = undefined;
        const input = try sample.typedPacket(&buffers[0], .{ .player_auth_input = .{
            .player_rotation = .{ .x = 0, .y = angle },
            .position = pos,
            .move_vector = .{ .x = 0, .y = 0 },
            .player_head_rotation = angle,
            .input_data = .init(&.{.verticalcollision}),
            .input_mode = .mouse,
            .play_mode = .normal,
            .new_interaction_model = .crosshair,
            .interact_rotation = .{ .x = 0, .y = angle },
            .client_tick = tick,
            .pos_delta = .{ .x = if (tick % 2 == 1) 0.1 else -0.1, .y = 0, .z = 0 },
            .item_use_transaction = null,
            .item_stack_request = null,
            .player_block_actions = null,
            .vehicle_rotation = null,
            .client_predicted_vehicle = null,
            .analog_move_vector = .{ .x = 0, .y = 0 },
            .camera_orientation = .{ .x = 0, .y = 0, .z = 1 },
            .raw_move_vector = .{ .x = 0, .y = 0 },
        } });
        const hit = try sample.typedPacket(&buffers[1], .{ .inventory_transaction = .{
            .legacy_request_id = 0,
            .legacy_set_item_slots = null,
            .transaction = .{ .item_use_on_actor_inventory_transaction = .{
                .actions = .empty,
                .runtime_id = target,
                .action_type = .attack,
                .slot = 0,
                .hand = .mainhand,
                .item = .{ .id = 0, .stack_size = 0, .aux_value = 0, .net_id_variant = null, .block_runtime_id = 0, .user_data_buffer = "" },
                .from_position = pos,
                .hit_position = .{ .x = 0, .y = 1, .z = 0 },
            } },
        } });
        const start = std.Io.Clock.awake.now(io);
        try player.send(&.{ input, hit });
        move.* = 0;
        attack.* = 0;
        while (move.* == 0 or attack.* == 0) {
            var packets = try player.receive();
            defer packets.deinit();
            const elapsed: u64 = @intCast(start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
            if (elapsed > 5 * std.time.ns_per_s) return error.BenchmarkTimedOut;
            while (packets.next()) |packet| switch (protocol.registry.packetKind(packet.id) orelse continue) {
                .disconnect => return error.QuarkDisconnected,
                .level_chunk => {
                    chunks += 1;
                    chunk_bytes += packet.bytes.len;
                },
                .network_stack_latency => {
                    const marker = (try protocol.typed.decode(packet.bytes, .{})).packet.network_stack_latency;
                    if (marker.is_from_server) continue;
                    switch (marker.creation_time -| yaw) {
                        0x100000000 => move.* = elapsed,
                        0x200000000 => attack.* = elapsed,
                        else => return error.UnexpectedBenchmarkMarker,
                    }
                },
                else => {},
            };
        }
    }
    if (chunks == 0) return error.NoChunkTraffic;
    std.debug.print("Player {d}: {d} samples in {d} ms, {d} chunks ({d} decoded bytes)\n", .{ seed, moves.len, begin.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds(), chunks, chunk_bytes });
}

test "Quark passthrough backend supports join, inventory, virtual containers and reconnect" {
    const address = try std.Io.net.IpAddress.parseLiteral(@import("test_options").quark_passthrough orelse return error.SkipZigTest);
    var config = try fixtures.config(&.{address});
    config.private_backend_ice = true;
    try config.setIceBind("127.0.0.1");
    var running: fixtures.Running = undefined;
    try running.start(io, config, .{});
    defer running.deinit();

    {
        const player = try Player.connectWithLimits(io, running.address(), 2, bifrost.Managed.limits);
        defer player.destroy();
        try join(player, .self_signed);
        try gameplay(player, 5);
        const open = try awaitVirtualOpen(player, 1);
        try takeFromVirtual(player, open, -1);
        try closeVirtual(player, open.session_id, .user_closed);
    }
    try running.waitForStat(.links_closed, 1);

    const player = try Player.connectWithLimits(io, running.address(), 2, bifrost.Managed.limits);
    defer player.destroy();
    try join(player, .self_signed);
    try gameplay(player, 4);
}

const Committed = struct {
    running: *fixtures.Running,
    transfers: usize,
    changes: usize,

    fn done(self: Committed, player: *Player) bool {
        return self.running.proxy.stats.snapshot().transfers_committed >= self.transfers and player.changes.items.len > self.changes;
    }
};

const Received = struct {
    kind: protocol.PacketKind,
    count: usize,

    fn done(self: Received, player: *Player) bool {
        return player.received(self.kind) >= self.count;
    }
};

fn pumpUntil(player: *Player, condition: anytype) !void {
    const deadline = std.Io.Clock.awake.now(io).addDuration(.fromSeconds(30));
    player.timeout_ms = 100;
    defer player.timeout_ms = 5_000;
    while (!condition.done(player)) {
        if (std.Io.Clock.awake.now(io).durationTo(deadline).nanoseconds <= 0) return error.QuarkTimedOut;
        player.pump() catch |err| if (err != error.NoMessage) return err;
    }
}

fn awaitVirtualOpen(player: *Player, count: usize) !protocol.packets.virtual_container_open.Packet {
    try pumpUntil(player, Received{ .kind = .virtual_container_open, .count = count });
    return player.last(.virtual_container_open);
}

fn closeVirtual(player: *Player, session_id: u64, cause: protocol.packets.virtual_container_close.VirtualContainerCloseCause) !void {
    const closes = player.received(.virtual_container_close);
    var buffer: [32]u8 = undefined;
    try player.send(&.{try sample.typedPacket(&buffer, .{ .virtual_container_close = .{ .session_id = session_id, .kind = .closed, .cause = cause } })});
    try pumpUntil(player, Received{ .kind = .virtual_container_close, .count = closes + 1 });
    const confirmed = try player.last(.virtual_container_close);
    try std.testing.expectEqual(.confirmed, confirmed.kind);
    try std.testing.expectEqual(session_id, confirmed.session_id);
}

fn takeFromVirtual(player: *Player, open: protocol.packets.virtual_container_open.Packet, request_id: i32) !void {
    var slots = open.slots.iterator();
    const diamond = (try slots.next()) orelse return error.QuarkVirtualContainerEmpty;
    const slot = protocol.types.StackRequestSlotInfo;
    const actions = [_]protocol.types.StackRequestAction{.{ .take = .{
        .action_type = .take,
        .amount = 1,
        .source = slot{ .full_container_name = .{ .container_name = .virtual_container, .dynamic_id = null }, .slot = 0, .net_id_variant = diamond.net_id_variant orelse return error.QuarkStackHasNoNetId },
        .destination = slot{ .full_container_name = .{ .container_name = .hotbarcontainer, .dynamic_id = null }, .slot = 0, .net_id_variant = 0 },
    } }};
    const requests = [_]protocol.packets.item_stack_request.ItemStackRequestPacketData{.{
        .client_request_id = request_id,
        .actions = .init(&actions),
        .strings_to_filter = .empty,
        .strings_to_filter_origin = .unknown,
    }};
    var buffer: [128]u8 = undefined;
    try player.send(&.{try sample.typedPacket(&buffer, .{ .item_stack_request = .{ .requests = .init(&requests) } })});
    const response = try waitFor(player, .item_stack_response);
    var responses = response.responses.iterator();
    const info = (try responses.next()) orelse return error.QuarkEmptyStackResponse;
    try std.testing.expectEqual(request_id, info.client_request_id);
    try std.testing.expectEqual(.success, info.result);
}

const Login = enum { fixture_signed, self_signed };

fn join(player: *Player, login: Login) !void {
    _ = try joinPosition(player, login, "Steve", "2535400000000001");
}

fn joinPosition(player: *Player, login: Login, name: []const u8, xuid: []const u8) !protocol.Vec3f {
    try player.settings(@intCast(protocol.protocol_version));
    const request = switch (login) {
        .fixture_signed => try sample.requestWithClientData(gpa, player.key, player.key, name, xuid, std.Io.Clock.real.now(io).toSeconds(), client_data),
        .self_signed => try selfSignedRequest(player.key),
    };
    defer gpa.free(request);
    const storage = try gpa.alloc(u8, request.len + 32);
    defer gpa.free(storage);
    try player.send(&.{try bedwire.auth.login.encodeLoginPacket(protocol.protocol_version, storage, request, .{})});
    _ = try waitFor(player, .resource_packs_info);

    var buffer: [32]u8 = undefined;
    try player.send(&.{try sample.typedPacket(&buffer, .{ .resource_pack_client_response = .{ .response = .{ .downloading_finished = "downloadingfinished" } } })});
    _ = try waitFor(player, .resource_pack_stack);
    try player.send(&.{try sample.typedPacket(&buffer, .{ .resource_pack_client_response = .{ .response = .{ .resource_pack_stack_finished = "resourcepackstackfinished" } } })});
    try player.session.advance(.waiting_for_start_game);
    const start = try waitFor(player, .start_game);
    player.runtime_id = start.runtime_id;
    try player.session.advance(.spawn_ready);
    try requestRadius(player, 6);
    while ((try waitFor(player, .play_status)).status != .playerspawn) {}
    try player.send(&.{try sample.typedPacket(&buffer, .{ .set_local_player_as_initialised = .{ .player_id = player.runtime_id } })});
    try player.session.advance(.in_game);
    return start.position;
}

fn gameplay(player: *Player, radius: i32) !void {
    try requestRadius(player, radius);
    while ((try waitFor(player, .chunk_radius_updated)).chunk_radius != radius) {}
}

// What an offline client sends: a token signed by its own key, which Quark accepts with xbox-auth off
fn selfSignedRequest(key: managed.Ecdsa.KeyPair) ![]u8 {
    const public = bedwire.auth.login.encodedPublicKey(key.public_key);
    const header = try std.fmt.allocPrint(gpa, "{{\"alg\":\"ES384\",\"x5u\":\"{s}\"}}", .{public});
    defer gpa.free(header);
    const now = std.Io.Clock.real.now(io).toSeconds();
    const claims = try std.fmt.allocPrint(gpa, "{{\"aud\":\"api://auth-minecraft-services/multiplayer\",\"nbf\":{d},\"exp\":{d},\"cpk\":\"{s}\",\"leguuid\":\"00000000-0000-4000-8000-000000000002\",\"xname\":\"Alex\",\"mid\":\"\"}}", .{ now - 60, now + 3600, public });
    defer gpa.free(claims);
    const token = try bedwire.auth.login.sign(gpa, key, header, claims, .{});
    defer gpa.free(token);
    const signed_client_data = try bedwire.auth.login.sign(gpa, key, header, client_data, .{});
    defer gpa.free(signed_client_data);
    const envelope = try std.fmt.allocPrint(gpa, "{{\"AuthenticationType\":2,\"Token\":\"{s}\"}}", .{token});
    defer gpa.free(envelope);
    return bedwire.auth.encodeConnectionRequest(gpa, .{ .chain_data = envelope, .client_data = signed_client_data }, .{});
}

fn requestRadius(player: *Player, radius: i32) !void {
    var buffer: [16]u8 = undefined;
    try player.send(&.{try sample.typedPacket(&buffer, .{ .request_chunk_radius = .{ .chunk_radius = radius, .max_chunk_radius = 12 } })});
}

fn waitFor(player: *Player, comptime kind: protocol.PacketKind) !@FieldType(protocol.typed.Packet, @tagName(kind)) {
    for (0..512) |_| {
        var packets = try player.receive();
        defer packets.deinit();
        while (packets.next()) |packet| {
            if (packet.kind == .disconnect) return error.QuarkDisconnected;
            const received = protocol.registry.packetKind(packet.id) orelse continue;
            try player.kinds.append(gpa, received);
            if (received == .virtual_container_open or received == .virtual_container_close) {
                try player.actor_packets.ensureUnusedCapacity(gpa, 1);
                player.actor_packets.appendAssumeCapacity(try gpa.dupe(u8, packet.bytes));
            }
            if (received == kind) {
                const decoded = try protocol.typed.decode(packet.bytes, .{});
                return @field(decoded.packet, @tagName(kind));
            }
        }
    }
    return error.QuarkPacketNotReceived;
}
