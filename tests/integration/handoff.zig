const std = @import("std");
const protocol = @import("bedrock_protocol");
const test_options = @import("test_options");
const fixtures = @import("../support/fixtures.zig");
const managed = @import("../support/managed.zig");
const FailOnce = @import("../support/FailOnce.zig");
const Rig = @import("../support/rig.zig").Rig;

const Player = managed.Player;
const Vec3f = protocol.Vec3f;
const io = std.testing.io;

const overworld = 0;
const nether = 1;
const spawn: Vec3f = .{ .x = 10, .y = 70, .z = 10 };
const far: Vec3f = .{ .x = 29_999_000, .y = 300, .z = -29_999_000 };

const Changes = struct {
    player: *Player,
    at_least: usize,

    fn reached(self: Changes) bool {
        return self.player.changes.items.len >= self.at_least;
    }
};

fn waitForChanges(rig: *Rig, at_least: usize) !void {
    try rig.pumpUntil(Changes{ .player = rig.player, .at_least = at_least }, Changes.reached);
}

fn moveTo(rig: *Rig, target: usize, round: u64) !void {
    try rig.transfer(target);
    try rig.waitFor(.transfers_committed, round);
    try rig.expectOn(if (target == 1) &rig.b else &rig.a);
}

fn expectLanded(player: *const Player, dimension: i32, position: Vec3f) !void {
    const last = player.changes.getLast();
    try std.testing.expectEqual(dimension, last.dimension_id);
    try std.testing.expectEqual(position, last.position);
}

fn pumpFor(player: *Player, ms: i64) !void {
    _ = try player.countGamePackets("", ms);
}

fn screenAck(buffer: []u8, id: u32, end: bool) ![]const u8 {
    return managed.typedPacket(buffer, .{ .server_bound_loading_screen = .{
        .loading_screen_packet_type = if (end) .endloadingscreen else .startloadingscreen,
        .loading_screen_id = id,
    } });
}

fn legacyAck(buffer: []u8, runtime_id: u64) ![]const u8 {
    return managed.typedPacket(buffer, .{ .player_action = .{
        .player_runtime_id = runtime_id,
        .action = .changedimensionack,
        .block_position = .{ .x = 0, .y = 0, .z = 0 },
        .result_pos = .{ .x = 0, .y = 0, .z = 0 },
        .face = 0,
    } });
}

test "a same-dimension move detours once and lands on the target spawn" {
    for ([_]Vec3f{ spawn, far }) |position| {
        var rig: Rig = undefined;
        try rig.start(.{ .a_content = .{ .position = spawn }, .b_content = .{ .position = position } });
        defer rig.deinit();
        try moveTo(&rig, 1, 1);

        const player = rig.player;
        try std.testing.expectEqual(@as(usize, 2), player.changes.items.len);
        try std.testing.expectEqual(@as(i32, nether), player.changes.items[0].dimension_id);
        try expectLanded(player, overworld, position);
        try std.testing.expectEqual(@as(usize, 2), player.received(.level_chunk));
        try std.testing.expectEqual(@as(usize, 1), player.received(.chunk_radius_updated));
        try std.testing.expect(player.lastIndex(.level_chunk).? > player.lastIndex(.change_dimension).?);
    }
}

test "the old backend's last dimension change isn't taken for the handoff's" {
    var rig: Rig = undefined;
    try rig.start(.{ .b_content = .{ .dimension = nether, .position = far } });
    defer rig.deinit();
    rig.player.hold_acks = true;
    var buffer: [128]u8 = undefined;
    try rig.player.relay(&.{try managed.typedPacket(&buffer, .{ .change_dimension = .{ .dimension_id = nether, .position = spawn, .respawn = false, .loading_screen_id = null } })});

    try rig.transfer(1);
    // The old backend's change, then the detour to the overworld
    try waitForChanges(&rig, 2);
    rig.player.held_acks = 1;
    try rig.player.releaseAcks();
    rig.player.hold_acks = true;
    try pumpFor(rig.player, 300);
    try std.testing.expectEqual(@as(usize, 2), rig.player.changes.items.len);
    try std.testing.expectEqual(@as(u64, 0), rig.stats().transfers_committed);

    rig.player.held_acks = 1;
    try rig.player.releaseAcks();
    try rig.waitFor(.transfers_committed, 1);
    try std.testing.expectEqual(@as(usize, 3), rig.player.changes.items.len);
    try expectLanded(rig.player, nether, far);
}

test "a modern client crosses on screen acks alone, none of them reaching the target" {
    var rig: Rig = undefined;
    try rig.start(.{ .b_content = .{ .position = far } });
    defer rig.deinit();
    rig.player.modern_acks = true;
    // Like a real client: screens close only once the spawn says the new world loaded, so the
    // target step settles on the client's answer, never on the fallback
    rig.player.close_on_spawn = true;
    const started = std.Io.Clock.awake.now(io);
    try moveTo(&rig, 1, 1);
    try std.testing.expect(started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 4_500);

    // The detour and the target both settled by their screens, in the ids the proxy allocated
    try std.testing.expectEqual(@as(usize, 2), rig.player.changes.items.len);
    const via = rig.player.changes.items[0].loading_screen_id.?;
    const target = rig.player.changes.items[1].loading_screen_id.?;
    try std.testing.expect(via >= 0xffff_0000 and target >= 0xffff_0000);
    try std.testing.expectEqual(@as(u32, 0), rig.b.loading_acks.load(.acquire));
    try expectLanded(rig.player, overworld, far);

    // And a second trip over the same pair acks just as well
    try moveTo(&rig, 0, 2);
    try std.testing.expectEqual(@as(usize, 4), rig.player.changes.items.len);
    for (rig.player.changes.items[2..]) |change| try std.testing.expect(change.loading_screen_id.? >= 0xffff_0000);
    try std.testing.expectEqual(@as(u32, 0), rig.b.loading_acks.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), rig.a.loading_acks.load(.acquire));
}

test "mixed ack types settle each handoff step exactly once" {
    var rig: Rig = undefined;
    try rig.start(.{});
    defer rig.deinit();
    rig.player.modern_acks = true;
    rig.player.hold_acks = true;

    try rig.transfer(1);
    try waitForChanges(&rig, 1);
    // A real close for the via step, and a bare legacy ack that must not skip ahead
    var screen: [64]u8 = undefined;
    var action: [64]u8 = undefined;
    const via = rig.player.changes.items[0].loading_screen_id.?;
    try rig.player.send(&.{ try screenAck(&screen, via, true), try legacyAck(&action, rig.player.runtime_id) });
    try pumpFor(rig.player, 300);
    // The legacy twin answered nothing that the close hadn't: still exactly two steps owed one
    try waitForChanges(&rig, 2);
    try std.testing.expectEqual(@as(usize, 2), rig.player.changes.items.len);
    try std.testing.expectEqual(@as(u64, 0), rig.stats().transfers_committed);

    const target = rig.player.changes.items[1].loading_screen_id.?;
    try rig.player.send(&.{ try screenAck(&screen, target, true), try legacyAck(&action, rig.player.runtime_id) });
    try rig.waitFor(.transfers_committed, 1);
    try pumpFor(rig.player, 300);
    // Duplicates left over from either step can't add a third change
    var late: [64]u8 = undefined;
    try rig.player.send(&.{ try screenAck(&screen, via, true), try screenAck(&late, target, true), try legacyAck(&action, rig.player.runtime_id) });
    try pumpFor(rig.player, 300);
    try std.testing.expectEqual(@as(usize, 2), rig.player.changes.items.len);
    try std.testing.expectEqual(@as(u64, 1), rig.stats().transfers_committed);
    try std.testing.expectEqual(@as(u32, 0), rig.b.loading_acks.load(.acquire));
}

test "acks delayed past the switch stay off the target" {
    var rig: Rig = undefined;
    try rig.start(.{});
    defer rig.deinit();
    try moveTo(&rig, 1, 1); // the harness client's own (legacy) acks settled the steps

    var screen: [64]u8 = undefined;
    var action: [64]u8 = undefined;
    var late: [64]u8 = undefined;
    const via = rig.player.changes.items[0].loading_screen_id.?;
    const target = rig.player.changes.items[1].loading_screen_id.?;
    // The client's screens closed late, after the switch committed
    try rig.player.send(&.{ try screenAck(&screen, via, false), try screenAck(&action, target, true), try legacyAck(&late, rig.player.runtime_id) });
    try pumpFor(rig.player, 300);
    try std.testing.expectEqual(@as(u32, 0), rig.b.loading_acks.load(.acquire));
    try std.testing.expectEqual(@as(u64, 1), rig.stats().transfers_committed);
    try std.testing.expectEqual(@as(u64, 0), rig.stats().transfers_timed_out + rig.stats().transfers_failed_after_commit);

    // The backend's own screens still pass through: only the proxy's band is consumed here
    const echoes = rig.b.echoes.load(.acquire);
    var out: [32]u8 = undefined;
    try rig.player.send(&.{try managed.rawPacket(&out, managed.game_packet_id, "still here")});
    try fixtures.waitFor(io, &rig.b.echoes, echoes + 1);
}

test "clients that keep screens open, or say nothing, cross on the capped fallback" {
    // One run leaves the target screen open, the other answers nothing; both must still cross
    for ([_]bool{ true, false }) |opens_only| {
        var rig: Rig = undefined;
        // The fallback caps at the phase timeout, so a generous one keeps this a fallback test
        try rig.start(.{ .phase_timeout_ms = 8_000, .b_content = .{ .dimension = nether, .position = far } });
        defer rig.deinit();
        rig.player.modern_acks = opens_only;
        rig.player.close_screens = false;
        rig.player.hold_acks = true;

        const started = std.Io.Clock.awake.now(io);
        try rig.transfer(1);
        try waitForChanges(&rig, 1);
        if (opens_only) try rig.player.releaseAcks(); // opens the screen, closes none
        try rig.waitFor(.transfers_committed, 1);
        const took = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
        try std.testing.expect(took >= 4_500 and took <= 7_500);
        try expectLanded(rig.player, nether, far);
        try rig.transfer(0);
        try rig.waitFor(.transfers_committed, 2);
    }
}

fn backendTransfer(buffer: []u8, host: []const u8, port: u16) ![]const u8 {
    return managed.typedPacket(buffer, .{ .transfer = .{ .server_address = host, .server_port = port, .reload_world = false, .gatherings_configuration = null, .server_transfer_settings = null } });
}

test "a backend's Transfer to another listed backend becomes a proxy transfer" {
    var rig: Rig = undefined;
    try rig.start(.{});
    defer rig.deinit();
    var buffer: [128]u8 = undefined;
    try rig.player.relay(&.{try backendTransfer(&buffer, "127.0.0.1", rig.b.address().getPort())});
    try rig.waitFor(.transfers_committed, 1);
    try rig.expectOn(&rig.b);
    try std.testing.expectEqual(@as(u64, 1), rig.stats().backend_redirects);
    try std.testing.expectEqual(@as(usize, 0), rig.player.received(.transfer));
}

fn kickPacket(buffer: []u8) ![]const u8 {
    return managed.typedPacket(buffer, .{ .disconnect = .{ .reason = .disconnected, .messages = .{ .messages = .{ .message = "moving you", .filtered_message = "" } } } });
}

fn kicked(player: *Player) bool {
    return player.received(.disconnect) != 0;
}

test "a backend that sends the player on, kicks them and closes doesn't take them with it" {
    var rig: Rig = undefined;
    try rig.start(.{});
    defer rig.deinit();
    var transfer: [128]u8 = undefined;
    var kick: [128]u8 = undefined;
    const packets = [_][]const u8{ try backendTransfer(&transfer, "127.0.0.1", rig.b.address().getPort()), try kickPacket(&kick) };
    // One batch asks the backend to send both and then close, so the proxy can see all of it in one turn
    var buffer: [512]u8 = undefined;
    var writer = protocol.Writer.init(&buffer);
    try writer.writeVarU32(managed.game_packet_id);
    try writer.writeRaw("relay");
    for (packets) |packet| {
        try writer.writeRaw(&std.mem.toBytes(std.mem.nativeToLittle(u16, @intCast(packet.len))));
        try writer.writeRaw(packet);
    }
    var close: [16]u8 = undefined;
    try rig.player.send(&.{ writer.written(), try managed.rawPacket(&close, managed.game_packet_id, "kick") });
    var marker: [256]u8 = undefined;
    while (!std.mem.eql(u8, try rig.player.nextGamePacket(&marker), "relayed")) {}
    try rig.waitFor(.transfers_committed, 1);
    try rig.expectOn(&rig.b);
    try std.testing.expectEqual(@as(usize, 0), rig.player.received(.disconnect));
    try std.testing.expectEqual(@as(u64, 1), rig.stats().backend_redirects);
}

test "a player who keeps playing after the old backend's kick still moves" {
    var rig: Rig = undefined;
    try rig.start(.{});
    defer rig.deinit();
    rig.b.hold_login.store(true, .release);
    var transfer: [128]u8 = undefined;
    var kick: [128]u8 = undefined;
    try rig.player.relay(&.{ try backendTransfer(&transfer, "127.0.0.1", rig.b.address().getPort()), try kickPacket(&kick) });
    try fixtures.waitFor(io, &rig.b.logins, 1);
    const echoes = rig.a.echoes.load(.acquire);
    var buffer: [32]u8 = undefined;
    for (0..3) |_| try rig.player.send(&.{try managed.rawPacket(&buffer, managed.game_packet_id, "still here")});
    try pumpFor(rig.player, 100);
    try std.testing.expectEqual(echoes, rig.a.echoes.load(.acquire));
    rig.b.hold_login.store(false, .release);
    try rig.waitFor(.transfers_committed, 1);
    try rig.expectOn(&rig.b);
    try std.testing.expectEqual(@as(usize, 0), rig.player.received(.disconnect));
}

test "a kick held back during a move that fails still reaches the player" {
    var rig: Rig = undefined;
    try rig.start(.{ .phase_timeout_ms = 1_000 });
    defer rig.deinit();
    // The target never answers the login, so the move times out
    rig.b.hold_login.store(true, .release);
    try rig.transfer(1);
    var kick: [128]u8 = undefined;
    try rig.player.relay(&.{try kickPacket(&kick)});
    try pumpFor(rig.player, 100);
    try std.testing.expectEqual(@as(usize, 0), rig.player.received(.disconnect));
    try rig.waitFor(.transfers_timed_out, 1);
    try rig.pumpUntil(rig.player, kicked);
    try rig.player.awaitClosed();
    try rig.running.waitForStat(.links_closed, 1);
    try fixtures.waitFor(io, &rig.a.disconnects, 1);
}

test "a backend's Transfer anywhere else is dropped" {
    var rig: Rig = undefined;
    try rig.start(.{});
    defer rig.deinit();
    var buffer: [128]u8 = undefined;
    try rig.player.relay(&.{try backendTransfer(&buffer, "203.0.113.9", 19132)});
    try rig.waitFor(.redirects_blocked, 1);
    try pumpFor(rig.player, 100);
    try std.testing.expectEqual(@as(usize, 0), rig.player.received(.transfer));
    try std.testing.expectEqual(@as(u64, 0), rig.stats().transfers_started);
    try rig.expectOn(&rig.a);
}

test "the target's world settings reach the client, since its StartGame never does" {
    var rig: Rig = undefined;
    try rig.start(.{});
    defer rig.deinit();
    try std.testing.expectEqual(@as(usize, 0), rig.player.received(.set_time));
    try moveTo(&rig, 1, 1);
    for ([_]protocol.PacketKind{ .set_time, .set_commands_enabled }) |kind| {
        try std.testing.expectEqual(@as(usize, 1), rig.player.received(kind));
    }
    try std.testing.expect(rig.player.lastIndex(.set_time).? > rig.player.lastIndex(.change_dimension).?);
}

test "moving between dimensions needs no detour either way" {
    var rig: Rig = undefined;
    try rig.start(.{ .b_content = .{ .dimension = nether, .position = far } });
    defer rig.deinit();

    try moveTo(&rig, 1, 1);
    try std.testing.expectEqual(@as(usize, 1), rig.player.changes.items.len);
    try expectLanded(rig.player, nether, far);
    try moveTo(&rig, 0, 2);
    try std.testing.expectEqual(@as(usize, 2), rig.player.changes.items.len);
    try std.testing.expectEqual(overworld, rig.player.changes.items[1].dimension_id);
    try std.testing.expectEqual(@as(usize, 2), rig.player.received(.level_chunk));
}

test "the client's cache support reaches every backend" {
    for ([_]?bool{ true, false, null }) |cache| {
        var rig: Rig = undefined;
        try rig.start(.{ .cache = cache });
        defer rig.deinit();
        try moveTo(&rig, 1, 1);

        const reports: u32 = if (cache == null) 0 else 1;
        try std.testing.expectEqual(reports, rig.a.cache_reports.load(.acquire));
        try std.testing.expectEqual(reports, rig.b.cache_reports.load(.acquire));
        if (cache) |supported| try std.testing.expectEqual(supported, rig.b.cache_supported.load(.acquire));
    }
}

test "sub-chunk requests during and after the switch go to the target" {
    var rig: Rig = undefined;
    try rig.start(.{});
    defer rig.deinit();
    var buffer: [64]u8 = undefined;
    const request = try managed.typedPacket(&buffer, .{ .sub_chunk_request = .{
        .dimension_type = overworld,
        .sub_chunk_position_offset_list = .empty,
        .center_pos = .{ .x = 0, .y = 4, .z = 0 },
    } });

    rig.player.hold_acks = true;
    try rig.transfer(1);
    try waitForChanges(&rig, 1);
    try rig.player.send(&.{request});
    try fixtures.waitFor(io, &rig.b.sub_chunk_requests, 1);
    try rig.player.releaseAcks();
    try rig.waitFor(.transfers_committed, 1);
    try rig.player.send(&.{request});
    try fixtures.waitFor(io, &rig.b.sub_chunk_requests, 2);
    try std.testing.expectEqual(@as(u32, 0), rig.a.sub_chunk_requests.load(.acquire));
}

test "what the old backend showed is cleared once, before the new world" {
    var rig: Rig = undefined;
    try rig.start(.{});
    defer rig.deinit();
    var buffer: [16]u8 = undefined;
    try rig.player.send(&.{try managed.rawPacket(&buffer, managed.game_packet_id, "scene")});
    const Scene = struct {
        fn shown(player: *Player) bool {
            return player.received(.mob_effect) == 1;
        }
    };
    try rig.pumpUntil(rig.player, Scene.shown);
    try std.testing.expectEqual(@as(usize, managed.Backend.scene_entities), rig.player.received(.add_painting));

    try moveTo(&rig, 1, 1);
    const player = rig.player;
    try std.testing.expectEqual(@as(usize, managed.Backend.scene_entities), player.received(.remove_actor));
    try std.testing.expectEqual(@as(usize, 1), player.received(.container_close));
    try std.testing.expectEqual(@as(usize, 1), player.received(.remove_objective));
    try std.testing.expectEqual(@as(usize, 2), player.received(.boss_event));
    try std.testing.expectEqual(@as(usize, 2), player.received(.mob_effect));
    const first_change = std.mem.indexOfScalar(protocol.PacketKind, player.kinds.items, .change_dimension).?;
    try std.testing.expect(player.lastIndex(.remove_actor).? < first_change);

    try moveTo(&rig, 0, 2);
    try std.testing.expectEqual(@as(usize, managed.Backend.scene_entities), player.received(.remove_actor));
    try std.testing.expectEqual(@as(usize, 1), player.received(.container_close));
}

const Received = struct {
    player: *Player,
    kind: protocol.PacketKind,
    at_least: usize,

    fn reached(self: Received) bool {
        return self.player.received(self.kind) >= self.at_least;
    }
};

fn virtualClosed(buffer: []u8, cause: protocol.packets.virtual_container_close.VirtualContainerCloseCause) ![]const u8 {
    return managed.typedPacket(buffer, .{ .virtual_container_close = .{ .session_id = 1, .kind = .closed, .cause = cause } });
}

test "a virtual container the old backend left open is closed and confirmed by the proxy alone" {
    var rig: Rig = undefined;
    try rig.start(.{});
    defer rig.deinit();
    const player = rig.player;
    var buffers: [4][128]u8 = undefined;
    try player.send(&.{try managed.rawPacket(&buffers[0], managed.game_packet_id, "virtual")});
    try rig.pumpUntil(Received{ .player = player, .kind = .virtual_container_open, .at_least = 1 }, Received.reached);

    try moveTo(&rig, 1, 1);
    try std.testing.expectEqual(@as(usize, 1), player.received(.virtual_container_close));
    try std.testing.expect(player.lastIndex(.virtual_container_close).? < std.mem.indexOfScalar(protocol.PacketKind, player.kinds.items, .change_dimension).?);

    // The answer and a late duplicate of it are the proxy's, and the target reuses the session id
    try player.send(&.{ try virtualClosed(&buffers[0], .server_requested), try virtualClosed(&buffers[1], .server_requested) });
    try rig.pumpUntil(Received{ .player = player, .kind = .virtual_container_close, .at_least = 2 }, Received.reached);
    try player.send(&.{try managed.rawPacket(&buffers[0], managed.game_packet_id, "virtual")});
    try rig.pumpUntil(Received{ .player = player, .kind = .virtual_container_open, .at_least = 2 }, Received.reached);
    try player.send(&.{try virtualClosed(&buffers[0], .user_closed)});
    try fixtures.waitFor(io, &rig.b.virtual_closes, 1);
    try player.send(&.{try managed.typedPacket(&buffers[1], .{ .command_request = .{
        .command = "/say hi",
        .origin = .{ .type = "player", .uuid = @splat(0), .request_id = "", .player_id = 0 },
        .is_internal = false,
        .version = "latest",
    } })});
    try fixtures.waitFor(io, &rig.b.commands, 1);
    try std.testing.expectEqual(@as(u32, 1), rig.b.virtual_closes.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), rig.a.virtual_closes.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), player.received(.virtual_container_close));
}

test "gameplay actions from before the handoff stay off the target" {
    var rig: Rig = undefined;
    try rig.start(.{});
    defer rig.deinit();

    rig.player.hold_acks = true;
    try rig.transfer(1);
    try waitForChanges(&rig, 1);

    var buffers: [5][128]u8 = undefined;
    const command = try managed.typedPacket(&buffers[0], .{ .command_request = .{
        .command = "/say hi",
        .origin = .{ .type = "player", .uuid = @splat(0), .request_id = "", .player_id = 0 },
        .is_internal = false,
        .version = "latest",
    } });
    const action = try managed.typedPacket(&buffers[1], .{ .player_action = .{
        .player_runtime_id = rig.player.runtime_id,
        .action = .startdestroyblock,
        .block_position = .{ .x = 0, .y = 0, .z = 0 },
        .result_pos = .{ .x = 0, .y = 0, .z = 0 },
        .face = 0,
    } });
    const request = try managed.typedPacket(&buffers[2], .{ .sub_chunk_request = .{
        .dimension_type = overworld,
        .sub_chunk_position_offset_list = .empty,
        .center_pos = .{ .x = 0, .y = 4, .z = 0 },
    } });
    const initialized = try managed.typedPacket(&buffers[3], .{
        .set_local_player_as_initialised = .{ .player_id = rig.player.runtime_id },
    });
    const animate = try managed.typedPacket(&buffers[4], .{ .animate = .{
        .action = .swing,
        .target_actor_runtime_id = rig.player.runtime_id,
        .data = 0,
        .swing_source = null,
        .hand = .mainhand,
    } });
    try rig.player.send(&.{ command, action, animate, initialized, request });
    try fixtures.waitFor(io, &rig.b.sub_chunk_requests, 1);
    try std.testing.expectEqual(@as(u32, 0), rig.b.commands.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), rig.b.seen_runtime.len.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), rig.b.spawns.load(.acquire));

    try rig.player.releaseAcks();
    try rig.waitFor(.transfers_committed, 1);
    try rig.player.send(&.{ command, action, animate, request });
    try fixtures.waitFor(io, &rig.b.sub_chunk_requests, 2);
    try std.testing.expectEqual(@as(u32, 1), rig.b.commands.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), rig.b.seen_runtime.len.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), rig.b.spawns.load(.acquire));
}

test "a target kick reaches a client still waiting for the new dimension" {
    var rig: Rig = undefined;
    try rig.start(.{ .b = .kick_on_sub_chunk });
    defer rig.deinit();
    rig.player.hold_acks = true;

    try rig.transfer(1);
    try waitForChanges(&rig, 1);
    var buffer: [64]u8 = undefined;
    const request = try managed.typedPacket(&buffer, .{ .sub_chunk_request = .{
        .dimension_type = overworld,
        .sub_chunk_position_offset_list = .empty,
        .center_pos = .{ .x = 0, .y = 4, .z = 0 },
    } });
    try rig.player.send(&.{request});

    try rig.pumpUntil(rig.player, kicked);
    try rig.player.awaitClosed();
    try rig.running.waitForStat(.links_closed, 1);
    try fixtures.waitFor(io, &rig.b.disconnects, 1);
    try std.testing.expectEqual(@as(u32, 0), rig.b.spawns.load(.acquire));
    try std.testing.expectEqual(@as(u64, 1), rig.stats().transfers_failed_after_commit);
}

test "a client ack before the target spawns waits for the spawn" {
    var rig: Rig = undefined;
    try rig.start(.{});
    defer rig.deinit();
    rig.b.hold_spawn.store(true, .release);

    try rig.transfer(1);
    try waitForChanges(&rig, 2);
    try fixtures.waitFor(io, &rig.b.chunk_requests, 1);
    try pumpFor(rig.player, 200);
    try std.testing.expectEqual(@as(u64, 0), rig.stats().transfers_committed);
    try std.testing.expectEqual(@as(u32, 0), rig.b.spawns.load(.acquire));

    rig.b.hold_spawn.store(false, .release);
    try rig.waitFor(.transfers_committed, 1);
    try rig.expectOn(&rig.b);
    try std.testing.expectEqual(@as(u32, 1), rig.b.spawns.load(.acquire));
}

test "a target spawn before the client acks waits for the ack" {
    var rig: Rig = undefined;
    try rig.start(.{});
    defer rig.deinit();
    rig.player.hold_acks = true;

    try rig.transfer(1);
    try waitForChanges(&rig, 1);
    try fixtures.waitFor(io, &rig.b.chunk_requests, 1);
    try pumpFor(rig.player, 200);
    try std.testing.expectEqual(@as(usize, 1), rig.player.changes.items.len);
    try std.testing.expectEqual(@as(usize, 0), rig.player.received(.chunk_radius_updated));
    try std.testing.expectEqual(@as(u64, 0), rig.stats().transfers_committed);
    try std.testing.expectEqual(@as(u32, 0), rig.b.spawns.load(.acquire));

    try rig.player.releaseAcks();
    try rig.waitFor(.transfers_committed, 1);
    try rig.expectOn(&rig.b);
    try std.testing.expectEqual(@as(u32, 1), rig.b.spawns.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), rig.player.received(.level_chunk));
}

test "a target that floods during the switch is paused, not failed" {
    var rig: Rig = undefined;
    // A client still loading the new dimension isn't a slow connection, however short that limit is
    try rig.start(.{ .b = .chatter, .slow_player_timeout_ms = 300 });
    defer rig.deinit();
    rig.player.hold_acks = true;

    try rig.transfer(1);
    try waitForChanges(&rig, 1);
    try pumpFor(rig.player, 2_500);
    try std.testing.expect(rig.stats().hold_pauses >= 1);
    try std.testing.expectEqual(@as(u64, 0), rig.stats().slow_players);
    try std.testing.expectEqual(@as(u64, 0), rig.stats().transfers_failed_after_commit);

    try rig.player.releaseAcks();
    try rig.waitFor(.transfers_committed, 1);
    try std.testing.expect(try rig.player.countGamePackets("chatter", 300) >= 128);
    const echoes = rig.b.echoes.load(.acquire);
    var buffer: [32]u8 = undefined;
    try rig.player.send(&.{try managed.rawPacket(&buffer, managed.game_packet_id, "still here")});
    try fixtures.waitFor(io, &rig.b.echoes, echoes + 1);
}

test "a target that spawns before sending its world still lands once" {
    var rig: Rig = undefined;
    try rig.start(.{ .b = .spawn_first });
    defer rig.deinit();
    try moveTo(&rig, 1, 1);
    try std.testing.expectEqual(@as(usize, 2), rig.player.received(.level_chunk));
    try std.testing.expectEqual(@as(u32, 1), rig.b.spawns.load(.acquire));
}

test "a target that drops right after the switch disconnects the player" {
    var rig: Rig = undefined;
    try rig.start(.{});
    defer rig.deinit();
    rig.b.hold_spawn.store(true, .release);

    try rig.transfer(1);
    try waitForChanges(&rig, 2);
    try fixtures.waitFor(io, &rig.b.chunk_requests, 1);
    rig.b.drop_all.store(true, .release);
    try rig.running.waitForStat(.transfers_failed_after_commit, 1);
    try rig.player.awaitClosed();
    try std.testing.expectEqual(@as(u64, 0), rig.stats().transfers_committed);
}

test "hundreds of round trips keep transfer time and memory flat" {
    // Hundreds of WebRTC dials at Debug-speed P-384 time out; the other handoff tests cover Debug
    if (@import("builtin").mode == .debug) return error.SkipZigTest;
    const rounds = 200 * test_options.soak;
    const warm_up = 20;
    var counting: FailOnce = .{ .child = std.testing.allocator, .fail_at = std.math.maxInt(usize), .armed = .init(false) };
    var rig: Rig = undefined;
    try rig.start(.{ .allocator = counting.allocator() });
    defer rig.deinit();

    var durations: [rounds]u64 = undefined;
    var settled: usize = 0;
    for (1..rounds + 1) |round| {
        const started = std.Io.Clock.awake.now(io);
        try moveTo(&rig, round % 2, round);
        durations[round - 1] = @intCast(started.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
        if (round == warm_up) settled = counting.liveBytes();
    }
    const stats = rig.stats();
    try std.testing.expectEqual(@as(u64, 0), stats.transfers_failed_before_commit + stats.transfers_failed_after_commit + stats.transfers_timed_out);
    try std.testing.expectEqual(@as(usize, 2 * rounds), rig.player.changes.items.len);
    const live = counting.liveBytes();

    std.mem.sort(u64, &durations, {}, std.sort.asc(u64));
    if (test_options.report) std.debug.print("\n{d} transfers: p50 {d:.2} ms, p99 {d:.2} ms, live bytes {d} after {d} rounds, {d} after {d}\n", .{
        rounds,
        millis(durations[rounds / 2]),
        millis(durations[rounds * 99 / 100]),
        settled,
        warm_up,
        live,
        rounds,
    });
    try std.testing.expect(live <= settled + 64 * 1024);
}

fn millis(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

test "eight players moving at once keep transfer time and memory flat" {
    // Hundreds of WebRTC dials at Debug-speed P-384 time out; the other handoff tests cover Debug
    if (@import("builtin").mode == .debug) return error.SkipZigTest;
    // Every transfer is a full WebRTC dial, so keep the default run short; -Dsoak scales it up
    const rounds = 12 * test_options.soak;
    const warm_up = 4;
    var counting: FailOnce = .{ .child = std.testing.allocator, .fail_at = std.math.maxInt(usize), .armed = .init(false) };
    var rig: Rig = undefined;
    try rig.start(.{ .allocator = counting.allocator() });
    defer rig.deinit();
    var players: [8]*Player = undefined;
    players[0] = rig.player;
    var joined: usize = 1;
    defer for (players[1..joined]) |player| player.destroy();
    for (players[1..], 3..) |*player, seed| {
        player.* = try Player.connect(io, rig.running.address(), @intCast(seed));
        joined += 1;
        // A second login on one account displaces the first, so each player needs its own XUID
        var xuid: [16]u8 = undefined;
        try player.*.login("Alex", try std.fmt.bufPrint(&xuid, "25354000000000{d:0>2}", .{seed}));
        try player.*.spawn();
        // The echo only comes back once the proxy has the player in game
        try player.*.echo("joined");
    }
    for (players) |player| player.timeout_ms = 2;

    var durations: [rounds]u64 = undefined;
    var settled: usize = 0;
    for (1..rounds + 1) |round| {
        const started = std.Io.Clock.awake.now(io);
        // Joins alternate between backends, so player n started on backend (n - 1) % 2
        for (1..players.len + 1) |id| try rig.running.proxy.requestTransfer(id, .of((id - 1 + round) % 2));
        const target = round * players.len;
        for (0..5_000) |_| {
            if (rig.stats().transfers_committed >= target) break;
            for (players) |player| player.pump() catch |err| if (err != error.NoMessage) return err;
        } else return error.WaitTimedOut;
        durations[round - 1] = @intCast(started.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
        // The counter moves just before a link lets go of its transfer, and until then it refuses the next one
        for (players) |player| {
            player.timeout_ms = 5_000;
            try player.echo("settled");
            player.timeout_ms = 2;
        }
        if (round == warm_up) settled = counting.liveBytes();
    }
    const stats = rig.stats();
    try std.testing.expectEqual(@as(u64, 0), stats.transfers_failed_before_commit + stats.transfers_failed_after_commit + stats.transfers_timed_out + stats.transfers_rejected);
    for (players) |player| player.timeout_ms = 5_000;
    for (players) |player| try player.echo("still here");
    const live = counting.liveBytes();

    std.mem.sort(u64, &durations, {}, std.sort.asc(u64));
    if (test_options.report) std.debug.print("\n{d} rounds of 8 concurrent transfers: p50 {d:.2} ms, p95 {d:.2} ms, p99 {d:.2} ms, live bytes {d} after {d} rounds, {d} after {d}\n", .{
        rounds,
        millis(durations[rounds / 2]),
        millis(durations[rounds * 95 / 100]),
        millis(durations[rounds * 99 / 100]),
        settled,
        warm_up,
        live,
        rounds,
    });
    try std.testing.expect(live <= settled + 64 * 1024);
}
