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

    var keys = try managed.keySet();
    defer keys.deinit();
    var config = try managed.config(&.{ address_a, address_b });
    config.private_backend_ice = true;
    try config.setIceBind("127.0.0.1");
    config.transfer_phase_timeout_ms = 15_000;
    config.transfer_timeout_ms = 30_000;
    var running: fixtures.Running = undefined;
    try running.start(io, config, .{ .auth = .{ .verify = &keys }, .proxy_key = proxy_key });
    defer running.deinit();

    const hops = 6;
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
    try player.settings(@intCast(protocol.protocol_version));
    const request = switch (login) {
        .fixture_signed => try sample.requestWithClientData(gpa, player.key, player.key, "Steve", "2535400000000001", std.Io.Clock.real.now(io).toSeconds(), client_data),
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
