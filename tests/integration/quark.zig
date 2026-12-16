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
        try takeFromVirtual(player, try awaitVirtualOpen(player, 1), -1, 0);
        for (1..hops + 1) |hop| {
            const transfer_start = std.Io.Clock.awake.now(io);
            try running.proxy.requestTransfer(1, .of(@intCast(hop % 2)));
            try pumpUntil(player, Committed{ .running = &running, .transfers = hop, .changes = player.changes.items.len });
            std.debug.print("Transfer commit and dimension change us={d}\n", .{transfer_start.durationTo(std.Io.Clock.awake.now(io)).toMicroseconds()});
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
        try takeFromVirtual(player, open, -3, 0);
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
    config.metrics_bind = null;
    config.private_backend_ice = true;
    try config.setIceBind("127.0.0.1");
    const key = try bifrost.loadProxyKey(io, config.proxyKeyFile() orelse return error.MissingQuarkProxyKey);
    var keys = try managed.keySet();
    defer keys.deinit();
    var running: fixtures.RunningWorkers = undefined;
    var counting: @import("../support/FailOnce.zig") = .{ .child = gpa, .fail_at = std.math.maxInt(usize) };
    try running.startWith(io, counting.allocator(), config, .{ .identity = fixtures.identity(io), .auth = .{ .verify = &keys }, .proxy_key = key, .verify_signaling = true });
    defer running.deinit();
    const baseline = counting.allocations();
    errdefer {
        const signaling = running.workers.listener.?.metrics();
        std.debug.print("Signaling joins={d} accepted={d} active={d}\n", .{ signaling.joins, signaling.accepted, signaling.active_negotiations });
        for (std.enums.values(bifrost.Listener.Rejection), signaling.rejections.values) |reason, amount| {
            if (amount != 0) std.debug.print("Signaling rejected {t}={d}\n", .{ reason, amount });
        }
        const stats = running.workers.totals();
        std.debug.print("Timeouts login={d} packs={d} join={d}, throttled={d} slow={d} rejected={d}\n", .{ stats.login_timeouts, stats.resource_pack_timeouts, stats.join_timeouts, stats.logins_throttled, stats.slow_players, stats.sessions_rejected });
        std.debug.print("Backlog pauses={d}, backend failures={d}, dropped unreliable={d}\n", .{ stats.backlog_pauses, stats.backend_failures, stats.unreliable_dropped });
    }
    const count = if (std.c.getenv("BIFROST_PLAYERS")) |value| try std.fmt.parseInt(usize, std.mem.span(value), 10) else @as(usize, @import("test_options").quark_players);
    if (count == 0 or count > 500 or count > config.max_players) return error.InvalidPlayerCount;
    const join_ms = if (std.c.getenv("BIFROST_JOIN_MS")) |v| try std.fmt.parseInt(u16, std.mem.span(v), 10) else 40;
    const size = count * 200;
    const moves = try gpa.alloc(u64, size);
    defer gpa.free(moves);
    const attacks = try gpa.alloc(u64, size);
    defer gpa.free(attacks);
    const tasks = try gpa.alloc(std.Io.Future(anyerror!void), count);
    defer gpa.free(tasks);
    var start: Start = .{ .remaining = .init(count) };
    const begin = std.Io.Clock.awake.now(io);
    var started: usize = 0;
    defer {
        start.failed.store(true, .release);
        start.ready.set(io);
        for (tasks[0..started]) |*task| task.cancel(io) catch {};
    }
    for (tasks, 0..) |*task, i| {
        const due = begin.addDuration(.fromMilliseconds(@intCast(i * join_ms)));
        const delay = std.Io.Clock.awake.now(io).durationTo(due);
        if (delay.nanoseconds > 0) try io.sleep(delay, .awake);
        if (start.failed.load(.acquire)) break;
        task.* = try io.concurrent(measure, .{ due, running.address(), @as(u16, @intCast(i + 2)), moves[i * 200 ..][0..200], attacks[i * 200 ..][0..200], &start });
        started += 1;
    }
    while (started != 0) {
        started -= 1;
        try tasks[started].await(io);
    }
    if (start.failed.load(.acquire)) return error.BenchmarkIncomplete;
    std.debug.print("All players ready ms={d}\n", .{begin.durationTo(start.begin).toMilliseconds()});
    const active = start.begin.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    try running.stop();
    for (running.workers.proxies, 0..) |proxy, worker| {
        const wait = proxy.scheduler.queue_wait;
        std.debug.print("Worker {d} queue wait us total={d} log2 buckets={any}\n", .{ worker, wait.sum_us, wait.counts });
        if (@import("builtin").os.tag == .linux) {
            if (proxy.scheduler.iris) |iris| {
                const metrics = iris.loop.getStats();
                std.debug.print("Iris polls={d} wakeups={d} blocked={d} buffers={d}\n", .{ metrics.polls, metrics.wakeups, metrics.send_would_block, metrics.buffer_bytes });
            }
        }
    }
    const stats = running.totals();
    std.debug.print("Proxy allocations {d}, bytes sent to players {d}, to backends {d}\n", .{ counting.allocations() - baseline, stats.bytes_to_player, stats.bytes_to_backend });
    std.debug.print("Active ms={d}, backlog pauses={d}, backend failures={d}, dropped unreliable={d}\n", .{ active, stats.backlog_pauses, stats.backend_failures, stats.unreliable_dropped });
    const elapsed = begin.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    std.debug.print("Quark {t}: {d} players, {d} pairs in {d} ms including joins\n", .{ config.backends()[0].transport, count, size, elapsed });
    for ([_][]u64{ moves[0..size], attacks[0..size] }, [_][]const u8{ "move", "attack" }) |times, label| {
        std.mem.sort(u64, times, {}, std.sort.asc(u64));
        std.debug.print("{s} RTT us p50={d} p95={d} p99={d} p99.9={d}\n", .{ label, times[size / 2 - 1] / 1000, times[size * 95 / 100 - 1] / 1000, times[size * 99 / 100 - 1] / 1000, times[(size * 999 + 999) / 1000 - 1] / 1000 });
    }
}

const Start = struct {
    remaining: std.atomic.Value(usize),
    failed: std.atomic.Value(bool) = .init(false),
    ready: std.Io.Event = .unset,
    begin: std.Io.Timestamp = undefined,
};

fn measure(due: std.Io.Timestamp, address: std.Io.net.IpAddress, seed: u16, moves: *[200]u64, attacks: *[200]u64, start_gate: *Start) anyerror!void {
    measurePlayer(due, address, seed, moves, attacks, start_gate) catch |err| {
        if (!start_gate.failed.swap(true, .acq_rel)) std.debug.print("Player {d} failed {t}, waiting {d}\n", .{ seed, err, start_gate.remaining.load(.acquire) });
        start_gate.ready.set(io);
        return err;
    };
}

fn measurePlayer(due: std.Io.Timestamp, address: std.Io.net.IpAddress, seed: u16, moves: *[200]u64, attacks: *[200]u64, start_gate: *Start) !void {
    const dial = std.Io.Clock.awake.now(io);
    const player = try Player.connectWithLimits(io, address, seed, bifrost.Managed.limits);
    const connected = std.Io.Clock.awake.now(io);
    defer player.destroy();
    var name: [16]u8 = undefined;
    var xuid: [16]u8 = undefined;
    var game_start: std.Io.Timestamp = undefined;
    const spawn = try joinPosition(player, .fixture_signed, try std.fmt.bufPrint(&name, "Iris{d}", .{seed}), try std.fmt.bufPrint(&xuid, "2535400000000{d:0>3}", .{seed}), &game_start);
    const spawned = std.Io.Clock.awake.now(io);
    const target = (try waitFor(player, .network_stack_latency)).creation_time;
    const ready = std.Io.Clock.awake.now(io);
    if (target == 0 or target > std.math.maxInt(u32)) return error.ExpectedBenchmarkTarget;
    if (start_gate.remaining.fetchSub(1, .acq_rel) == 1) {
        start_gate.begin = std.Io.Clock.awake.now(io);
        start_gate.ready.set(io);
    } else {
        // Keep consuming spawn traffic and answering stack pings while later clients join.
        const deadline = std.Io.Clock.awake.now(io).addDuration(.fromSeconds(90));
        const saved = player.timeout_ms;
        defer player.timeout_ms = saved;
        player.timeout_ms = 10;
        while (!start_gate.ready.isSet()) {
            if (std.Io.Clock.awake.now(io).durationTo(deadline).nanoseconds <= 0) return error.Timeout;
            var packets = player.receive() catch |err| switch (err) {
                error.NoMessage => continue,
                else => return err,
            };
            defer packets.deinit();
            while (packets.next()) |packet| switch (protocol.registry.packetKind(packet.id) orelse continue) {
                .disconnect => return error.QuarkDisconnected,
                .network_stack_latency => if (try latencyMarker(player, packet.bytes) != null) return error.UnexpectedBenchmarkMarker,
                .virtual_container_open => return error.UnexpectedInventory,
                else => {},
            };
        }
    }
    if (start_gate.failed.load(.acquire)) return error.BenchmarkIncomplete;
    var inventory = false;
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
        var open: ?protocol.packets.virtual_container_open.Packet = null;
        while (move.* == 0 or attack.* == 0) {
            var packets = try player.receive();
            defer packets.deinit();
            const elapsed: u64 = @intCast(start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
            if (elapsed > 5 * std.time.ns_per_s) {
                std.debug.print("Player {d} tick {d} elapsed ms={d} move_ns={d} attack_ns={d} before decode\n", .{ seed, tick, elapsed / std.time.ns_per_ms, move.*, attack.* });
                return error.BenchmarkTimedOut;
            }
            while (packets.next()) |packet| switch (protocol.registry.packetKind(packet.id) orelse continue) {
                .disconnect => return error.QuarkDisconnected,
                .level_chunk => {
                    chunks += 1;
                    chunk_bytes += packet.bytes.len;
                },
                .virtual_container_open => {
                    try player.actor_packets.ensureUnusedCapacity(gpa, 1);
                    player.actor_packets.appendAssumeCapacity(try gpa.dupe(u8, packet.bytes));
                    open = try player.last(.virtual_container_open);
                },
                .network_stack_latency => {
                    const marker = try latencyMarker(player, packet.bytes) orelse continue;
                    switch (marker.creation_time -| yaw) {
                        0x100000000 => if (move.* == 0) {
                            move.* = elapsed;
                        } else return error.DuplicateMovement,
                        0x200000000 => if (attack.* == 0) {
                            attack.* = elapsed;
                        } else return error.DuplicateAttack,
                        else => return error.UnexpectedBenchmarkMarker,
                    }
                },
                else => {},
            };
        }
        if (open) |container| {
            if (inventory) return error.DuplicateInventory;
            try takeFromVirtual(player, container, -1, 1);
            try closeVirtual(player, container.session_id, .user_closed);
            inventory = true;
        }
    }
    if (!inventory) return error.MissingInventory;
    if (chunks == 0) return error.NoChunkTraffic;
    std.debug.print("Player {d} us launch={d} dial={d} login={d} spawn={d} target={d} first_move={d} first_attack={d}\n", .{
        seed,
        due.durationTo(dial).toMicroseconds(),
        dial.durationTo(connected).toMicroseconds(),
        connected.durationTo(game_start).toMicroseconds(),
        game_start.durationTo(spawned).toMicroseconds(),
        spawned.durationTo(ready).toMicroseconds(),
        moves[0] / 1000,
        attacks[0] / 1000,
    });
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
        try takeFromVirtual(player, open, -1, 0);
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

fn takeFromVirtual(player: *Player, open: protocol.packets.virtual_container_open.Packet, request_id: i32, hotbar_slot: u8) !void {
    var slots = open.slots.iterator();
    const diamond = (try slots.next()) orelse return error.QuarkVirtualContainerEmpty;
    const slot = protocol.types.StackRequestSlotInfo;
    const actions = [_]protocol.types.StackRequestAction{.{ .take = .{
        .action_type = .take,
        .amount = 1,
        .source = slot{ .full_container_name = .{ .container_name = .virtual_container, .dynamic_id = null }, .slot = 0, .net_id_variant = diamond.net_id_variant orelse return error.QuarkStackHasNoNetId },
        .destination = slot{ .full_container_name = .{ .container_name = .hotbarcontainer, .dynamic_id = null }, .slot = hotbar_slot, .net_id_variant = 0 },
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
    _ = try joinPosition(player, login, "Steve", "2535400000000001", null);
}

fn joinPosition(player: *Player, login: Login, name: []const u8, xuid: []const u8, game_start: ?*std.Io.Timestamp) !protocol.Vec3f {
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
    if (game_start) |ts| ts.* = std.Io.Clock.awake.now(io);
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

fn latencyMarker(player: *Player, bytes: []const u8) !?protocol.packets.network_stack_latency.Packet {
    const marker = (try protocol.typed.decode(bytes, .{})).packet.network_stack_latency;
    if (!marker.is_from_server) return marker;
    var buffer: [16]u8 = undefined;
    try player.send(&.{try sample.typedPacket(&buffer, .{ .network_stack_latency = .{
        .creation_time = marker.creation_time,
        .is_from_server = false,
    } })});
    return null;
}

fn waitFor(player: *Player, comptime kind: protocol.PacketKind) !@FieldType(protocol.typed.Packet, @tagName(kind)) {
    for (0..512) |_| {
        var packets = player.receive() catch |err| {
            if (err == error.NoMessage) std.debug.print("Timed out awaiting {t}\n", .{kind});
            return err;
        };
        defer packets.deinit();
        while (packets.next()) |packet| {
            if (packet.kind == .disconnect) return error.QuarkDisconnected;
            const received = protocol.registry.packetKind(packet.id) orelse continue;
            if (received == .network_stack_latency) {
                const marker = try latencyMarker(player, packet.bytes) orelse continue;
                if (kind == .network_stack_latency) return marker;
            }
            try player.kinds.append(gpa, received);
            // Stack response iterators borrow the encoded packet beyond packets.deinit().
            if (received == .virtual_container_open or received == .virtual_container_close or received == .item_stack_response) {
                try player.actor_packets.ensureUnusedCapacity(gpa, 1);
                player.actor_packets.appendAssumeCapacity(try gpa.dupe(u8, packet.bytes));
            }
            if (received == kind) {
                if (kind == .item_stack_response) return player.last(kind);
                const decoded = try protocol.typed.decode(packet.bytes, .{});
                return @field(decoded.packet, @tagName(kind));
            }
        }
    }
    return error.QuarkPacketNotReceived;
}
