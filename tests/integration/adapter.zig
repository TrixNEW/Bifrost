const std = @import("std");
const bedwire = @import("bedwire");
const bifrost = @import("bifrost");
const protocol = @import("bedrock_protocol");
const managed = @import("../support/managed.zig");
const net = @import("../support/net.zig");
const sample = @import("../support/sample.zig");
const Rig = @import("../support/rig.zig").Rig;

const abi = bifrost.plugin_abi;
const control = bedwire.control;
const Ecdsa = managed.Ecdsa;
const io = std.testing.io;
const gpa = std.testing.allocator;

const old_protocol = 419;
const game = managed.game_packet_id;

// Stands in for a protocol whose game packets differ by a prefix, so every path through the adapter shows
const Old = struct {
    var opened: std.atomic.Value(u32) = .init(0);
    var closed: std.atomic.Value(u32) = .init(0);
    var seen_protocol: std.atomic.Value(u32) = .init(0);
    var api: *const abi.Host = undefined;

    fn init(host: *const abi.Host, plugin: *abi.Plugin) callconv(.c) abi.Status {
        api = host;
        plugin.name = .of("old-protocol");
        plugin.plugin_version = .of("1");
        plugin.capabilities = .{ .protocols = true, .events = true };
        const status = host.subscribe(host.context, .player_authenticated, authenticated, null);
        if (status != .ok) return status;
        return host.register_protocol(host.context, &.{
            .protocol = old_protocol,
            .flags = .{ .login_first = true, .legacy_chain = true, .cfb8 = true, .fixed_pack_response = true },
            .raknet_version = 10,
            .open = open,
            .close = close,
            .translate = translate,
        });
    }

    fn authenticated(_: ?*anyopaque, event: *const abi.Event, _: ?*abi.TransferDecision) callconv(.c) void {
        var value: u32 = 0;
        if (api.player_protocol(api.context, event.player, &value) != .ok) return;
        if (value != protocol.protocol_version) seen_protocol.store(value, .release);
    }

    fn open(_: ?*anyopaque, session: *const abi.ProtocolSession, state: *?*anyopaque) callconv(.c) abi.Status {
        if (session.protocol != old_protocol) return .failed;
        state.* = @ptrFromInt(0x1000 + opened.fetchAdd(1, .acq_rel));
        return .ok;
    }

    fn close(_: ?*anyopaque, state: ?*anyopaque) callconv(.c) void {
        if (@intFromPtr(state) >= 0x1000) _ = closed.fetchAdd(1, .acq_rel);
    }

    fn emit(call: *const abi.Translation, target: abi.PacketTarget, id: u10, parts: []const []const u8) bool {
        var len: usize = 2;
        for (parts) |part| len += part.len;
        const room = (call.sink.reserve(call.sink.context, len) orelse return false)[0..len];
        var at = (sample.rawPacket(room, id, "") catch return false).len;
        for (parts) |part| {
            @memcpy(room[at..][0..part.len], part);
            at += part.len;
        }
        return call.sink.commit(call.sink.context, target, at) == .ok;
    }

    fn translate(_: ?*anyopaque, call: *const abi.Translation) callconv(.c) abi.TranslateResult {
        if (@intFromPtr(call.state) < 0x1000) return .fail;
        var version: u32 = 0;
        if (api.player_protocol(api.context, call.player, &version) != .ok or version != old_protocol) return .fail;
        const bytes = call.bytes.slice();
        if (call.direction == .from_player) {
            if (call.id == control.PacketKind.resource_pack_client_response.id()) {
                const old = control.decode(control.FixedResourcePackClientResponse, bytes, .{}) catch return .fail;
                const room = (call.sink.reserve(call.sink.context, 64) orelse return .fail)[0..64];
                const native = control.encode(room, control.ResourcePackClientResponse{ .status = old.status, .text = if (old.status == .resource_pack_stack_finished) "resourcepackstackfinished" else "" }) catch return .fail;
                return if (call.sink.commit(call.sink.context, .backend, native.len) == .ok) .handled else .fail;
            }
            if (call.id != game) return .pass;
            const payload = bytes[2..];
            if (std.mem.eql(u8, payload, "break")) return .fail;
            if (std.mem.eql(u8, payload, "message")) {
                if (api.send_message(api.context, call.player, .of("hello")) != .ok) return .pass;
                return .handled;
            }
            if (std.mem.eql(u8, payload, "drop")) return .handled;
            // Answered without the backend hearing of it
            if (std.mem.eql(u8, payload, "ping")) return if (emit(call, .player, game, &.{"pong"})) .handled else .fail;
            if (std.mem.eql(u8, payload, "twice") and !emit(call, .backend, game, &.{"first"})) return .fail;
            return if (emit(call, .backend, game, &.{ "up:", payload })) .handled else .fail;
        }
        if (call.id == protocol.Current.packetId(.text).?) return .fail;
        if (call.id != game) return .pass;
        const payload = bytes[2..];
        // Something the old client can't answer itself
        if (std.mem.eql(u8, payload, "up:ask")) {
            const room = (call.sink.reserve(call.sink.context, 32) orelse return .fail)[0..32];
            const radius = sample.typedPacket(room, .{ .request_chunk_radius = .{ .chunk_radius = 6, .max_chunk_radius = 10 } }) catch return .fail;
            if (call.sink.commit(call.sink.context, .backend, radius.len) != .ok) return .fail;
            if (!emit(call, .backend, game, &.{"answered"})) return .fail;
        }
        return if (emit(call, .player, game, &.{ "down:", payload })) .handled else .fail;
    }
};

fn keyHeader(allocator: std.mem.Allocator, key: Ecdsa.KeyPair) ![]u8 {
    return std.fmt.allocPrint(allocator, "{{\"alg\":\"ES384\",\"x5u\":\"{s}\"}}", .{bedwire.auth.login.encodedPublicKey(key.public_key)});
}

// The Login of a client from before Microsoft tokens: three links, the second key being the root
fn chainRequest(allocator: std.mem.Allocator, keys: [3]Ecdsa.KeyPair, name: []const u8, xuid: []const u8, now: i64) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tokens: [3][]u8 = undefined;
    for (keys, &tokens, 0..) |key, *token, i| {
        const payload = try std.fmt.allocPrint(arena, "{{\"iss\":\"Mojang\",\"exp\":{d},\"certificateAuthority\":true,\"identityPublicKey\":\"{s}\"," ++
            "\"extraData\":{{\"displayName\":\"{s}\",\"identity\":\"b1b01c3d-6df3-3635-b286-9a2cfbcf76be\",\"XUID\":\"{s}\"}}}}", .{ now + 3600, bedwire.auth.login.encodedPublicKey(keys[(i + 1) % 3].public_key), name, xuid });
        token.* = try bedwire.auth.login.sign(arena, key, try keyHeader(arena, key), payload, .{});
    }
    const chain = try std.fmt.allocPrint(arena, "{{\"chain\":[\"{s}\",\"{s}\",\"{s}\"]}}", .{ tokens[0], tokens[1], tokens[2] });
    const client_data = try bedwire.auth.login.sign(arena, keys[0], try keyHeader(arena, keys[0]), "{\"SkinId\":\"old\",\"ServerAddress\":\"proxy\"}", .{});
    return bedwire.auth.encodeConnectionRequest(allocator, .{ .chain_data = chain, .client_data = client_data }, .{});
}

fn chainKeys() ![3]Ecdsa.KeyPair {
    return .{ try managed.proxyKey(40), try managed.proxyKey(41), try managed.proxyKey(42) };
}

const old_features: bedwire.SessionFeatures = .{
    .uses_request_network_settings = false,
    .compression_mode = .implicit,
    .initial_algorithm = .deflate,
    .supports_snappy = false,
    .login_flow = .certificate_chain,
    .resource_pack_flow = .classic,
    .resource_pack_response = .fixed,
    .cipher = .cfb8,
};

fn connectOld(rig: *Rig) !*managed.Player {
    const player = try managed.Player.connectOver(.raknet, io, rig.running.raknetAddress(), 40, managed.limits);
    errdefer player.destroy();
    player.session.deinit();
    player.session = try .init(.client, .{ .pool = player.pool, .policy = .{ .encryption = .required, .connection_request_format = .legacy_chain }, .features = old_features, .protocol_version = old_protocol });
    return player;
}

fn sendOldLogin(player: *managed.Player, version: u32, keys: [3]Ecdsa.KeyPair) !void {
    const request = try chainRequest(gpa, keys, "Alex", "2535400000000040", std.Io.Clock.real.now(io).toSeconds());
    defer gpa.free(request);
    const storage = try gpa.alloc(u8, request.len + 32);
    defer gpa.free(storage);
    try player.send(&.{try bedwire.auth.login.encodeLoginPacket(version, storage, request, managed.limits)});
}

fn joinOld(rig: *Rig) !*managed.Player {
    const keys = try chainKeys();
    rig.running.proxy.managed.?.chain_root = keys[1].public_key;
    const player = try connectOld(rig);
    errdefer player.destroy();
    try sendOldLogin(player, old_protocol, keys);
    try player.encrypt(keys[0]);
    try player.awaitLoginStatus();

    var buffer: [64]u8 = undefined;
    try player.send(&.{try control.encode(&buffer, control.FixedResourcePackClientResponse{ .status = .resource_pack_stack_finished })});
    try player.session.advance(.waiting_for_start_game);
    player.runtime_id = blk: {
        var packets = try player.receive();
        defer packets.deinit();
        const start = packets.next() orelse return error.NoPacket;
        if (start.kind != .start_game) return error.UnexpectedPacket;
        break :blk (try player.session.decodeControl(control.StartGame, start)).runtime_id;
    };
    try player.session.advance(.spawn_ready);
    try player.send(&.{try sample.typedPacket(&buffer, .{ .request_chunk_radius = .{ .chunk_radius = 8, .max_chunk_radius = 12 } })});
    while (true) {
        var packets = try player.receive();
        defer packets.deinit();
        const spawned = while (packets.next()) |packet| {
            if (packet.kind == .play_status) break true;
        } else false;
        if (spawned) break;
    }
    try player.send(&.{try control.encode(&buffer, control.SetLocalPlayerAsInitialised{ .runtime_id = player.runtime_id })});
    try player.session.advance(.in_game);
    return player;
}

fn say(player: *managed.Player, text: []const u8) !void {
    var buffer: [64]u8 = undefined;
    try player.send(&.{try sample.rawPacket(&buffer, game, text)});
}

fn expectHeard(player: *managed.Player, expected: []const u8) !void {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings(expected, try player.nextGamePacket(&buffer));
}

fn startRig(rig: *Rig, plugins: *bifrost.Plugins) !void {
    Old.opened.store(0, .release);
    Old.closed.store(0, .release);
    Old.seen_protocol.store(0, .release);
    try plugins.add(Old.init, null);
    try rig.start(.{ .player_over = .raknet, .plugins = plugins });
}

test "a client of an adapted protocol logs in, plays and leaves, and a native player beside it is untouched" {
    var plugins: bifrost.Plugins = try .init(gpa, &.{}, .{});
    defer plugins.deinit();
    var rig: Rig = undefined;
    try startRig(&rig, &plugins);
    defer rig.deinit();
    var versions: [7]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{10}, try plugins.raknetVersions(&versions));
    try std.testing.expectError(error.TooManyRakNetVersions, plugins.raknetVersions(versions[0..0]));

    const old = try joinOld(&rig);
    var left = false;
    defer if (!left) old.destroy();
    try std.testing.expectEqual(1, Old.opened.load(.acquire));
    try std.testing.expectEqual(old_protocol, Old.seen_protocol.load(.acquire));
    try std.testing.expectEqual(1, rig.stats().adapted_sessions);

    // One to one both ways, one to none, one to many, and answers in both directions
    try say(old, "hello");
    try expectHeard(old, "down:up:hello");
    try say(old, "drop");
    try say(old, "ping");
    try expectHeard(old, "pong");
    try say(old, "twice");
    try expectHeard(old, "down:first");
    try expectHeard(old, "down:up:twice");
    try say(old, "ask");
    try expectHeard(old, "down:up:ask");
    try expectHeard(old, "down:answered");
    // Larger than one batch of the old client's compression window
    const large = try gpa.alloc(u8, 150_000);
    defer gpa.free(large);
    io.random(large);
    {
        const buffer = try gpa.alloc(u8, large.len + 8);
        defer gpa.free(buffer);
        try old.send(&.{try sample.rawPacket(buffer, game, large)});
        const heard = try gpa.alloc(u8, large.len + 16);
        defer gpa.free(heard);
        const payload = try old.nextGamePacket(heard);
        try std.testing.expectEqualStrings("down:up:", payload[0..8]);
        try std.testing.expectEqualSlices(u8, large, payload[8..]);
    }

    // The target replays the adapter's latest radius, not the client's original request.
    try rig.running.proxy.requestTransfer(2, .of(0));
    {
        const native = rig.player;
        rig.player = old;
        defer rig.player = native;
        try rig.waitFor(.transfers_committed, 1);
    }
    try std.testing.expectEqual(6, rig.a.requested_radius.load(.acquire));
    try std.testing.expectEqual(10, rig.a.requested_max_radius.load(.acquire));

    // The native player's packets never meet the adapter
    try rig.player.echo("native");
    try std.testing.expectEqual(0, rig.stats().adapter_failures);

    old.destroy();
    left = true;
    try rig.pumpUntil({}, adapterClosed);
}

fn adapterClosed(_: void) bool {
    return Old.closed.load(.acquire) == 1;
}

test "an adapter that can't translate a packet ends that session only" {
    for ([_][]const u8{ "break", "message" }) |trigger| try expectAdapterFailure(trigger);
}

fn expectAdapterFailure(trigger: []const u8) !void {
    var plugins: bifrost.Plugins = try .init(gpa, &.{}, .{});
    defer plugins.deinit();
    var rig: Rig = undefined;
    try startRig(&rig, &plugins);
    defer rig.deinit();
    const old = try joinOld(&rig);
    defer old.destroy();
    try say(old, trigger);
    try rig.waitFor(.adapter_failures, 1);
    try rig.pumpUntil({}, adapterClosed);
    try rig.player.echo("still here");
}

test "an adapted session still open when the proxy stops is closed before the plugin could be unloaded" {
    var plugins: bifrost.Plugins = try .init(gpa, &.{}, .{});
    defer plugins.deinit();
    var rig: Rig = undefined;
    try startRig(&rig, &plugins);
    const old = old: {
        errdefer rig.deinit();
        break :old try joinOld(&rig);
    };
    defer old.destroy();
    rig.deinit();
    try std.testing.expectEqual(1, Old.closed.load(.acquire));
}

test "a Login for a protocol nobody adapts, or from a chain with another root, is refused" {
    var plugins: bifrost.Plugins = try .init(gpa, &.{}, .{});
    defer plugins.deinit();
    var rig: Rig = undefined;
    try startRig(&rig, &plugins);
    defer rig.deinit();
    const keys = try chainKeys();
    const rejected = rig.stats().logins_rejected;
    {
        const stranger = try connectOld(&rig);
        defer stranger.destroy();
        try sendOldLogin(stranger, 407, keys);
        try rig.waitFor(.logins_rejected, rejected + 1);
    }
    {
        // Mojang's keys are the roots here, and the test chain isn't signed by them
        const forger = try connectOld(&rig);
        defer forger.destroy();
        try sendOldLogin(forger, old_protocol, keys);
        try rig.waitFor(.logins_rejected, rejected + 2);
    }
    try std.testing.expectEqual(1, Old.opened.load(.acquire));
    try rig.player.echo("still here");
}

test "an adapter is only taken during init, once per protocol, and never for the native protocol" {
    const Probe = struct {
        var results: [7]abi.Status = undefined;
        var late: *const abi.Host = undefined;
        fn pass(_: ?*anyopaque, _: *const abi.Translation) callconv(.c) abi.TranslateResult {
            return .pass;
        }
        fn init(host: *const abi.Host, plugin: *abi.Plugin) callconv(.c) abi.Status {
            late = host;
            plugin.name = .of("probe");
            plugin.plugin_version = .of("1");
            plugin.capabilities = .{ .protocols = true };
            const flags: abi.ProtocolFlags = .{ .login_first = true };
            results[0] = host.register_protocol(host.context, null);
            results[1] = host.register_protocol(host.context, &.{ .protocol = 419, .flags = flags });
            results[2] = host.register_protocol(host.context, &.{ .protocol = protocol.protocol_version, .flags = flags, .translate = pass });
            results[3] = host.register_protocol(host.context, &.{ .protocol = 900, .translate = pass });
            results[4] = host.register_protocol(host.context, &.{ .protocol = 419, .flags = flags, .translate = pass });
            results[5] = host.register_protocol(host.context, &.{ .protocol = 419, .flags = flags, .translate = pass });
            results[6] = host.register_protocol(host.context, &.{ .protocol = 0, .flags = flags, .translate = pass });
            return .ok;
        }
        fn undeclared(host: *const abi.Host, plugin: *abi.Plugin) callconv(.c) abi.Status {
            plugin.name = .of("undeclared");
            plugin.plugin_version = .of("1");
            return host.register_protocol(host.context, &.{ .protocol = 475, .flags = .{ .login_first = true }, .translate = pass });
        }
    };
    var plugins: bifrost.Plugins = try .init(gpa, &.{}, .{});
    defer plugins.deinit();
    try plugins.add(Probe.init, null);
    try std.testing.expectEqualSlices(abi.Status, &.{ .invalid_argument, .invalid_argument, .invalid_argument, .unsupported, .ok, .invalid_argument, .invalid_argument }, &Probe.results);
    try std.testing.expect(plugins.adapter(419) != null and plugins.hasLoginFirstAdapter());
    try std.testing.expectEqual(abi.Status.wrong_thread, Probe.late.register_protocol(Probe.late.context, &.{ .protocol = 430, .flags = .{ .login_first = true }, .translate = Probe.pass }));
    try std.testing.expectError(error.UndeclaredCapability, plugins.add(Probe.undeclared, null));
    try std.testing.expect(plugins.adapter(475) == null);
}
