const std = @import("std");
const bedwire = @import("bedwire");
const Peer = @import("../net/Peer.zig");
const Budget = @import("../proxy/Budget.zig");
const PacketQueue = @import("../proxy/PacketQueue.zig");
const Rate = @import("../proxy/Rate.zig");
const Keys = @import("../protocol/Keys.zig");
const Backend = @import("../backend/Backend.zig");
const Stats = @import("../proxy/Stats.zig");
const packs = @import("../content/packs.zig");
pub const registries = @import("../content/registries.zig");
pub const Upstream = @import("Upstream.zig");
const ClientState = @import("ClientState.zig");
pub const Gameplay = @import("Gameplay.zig");
pub const Outbox = @import("Outbox.zig");
pub const self_id = @import("self_id.zig");
const commands = @import("commands.zig");
const Queue = @import("../transfer/Queue.zig");
const Handoff = @import("../transfer/Handoff.zig");
const Plugins = @import("../plugin/Plugins.zig");
const Packets = Plugins.Packets;
const abi = @import("../plugin/abi.zig");
const Work = @import("../plugin/Work.zig");
const trace = @import("../trace.zig");
const clock = @import("../clock.zig");

const protocol = @import("bedrock_protocol");
const Current = protocol.Current;
pub const Ecdsa = bedwire.crypto.spki.Ecdsa;

const Managed = @This();
const log = @import("../log.zig").scoped(.auth);
const session_log = @import("../log.zig").scoped(.session);

// Backends take the proxy's certificate chain in place of a Microsoft token
pub const backend_features: bedwire.SessionFeatures = .{ .login_flow = .certificate_chain };

pub const directions: bedwire.Directions = blk: {
    @setEvalBranchQuota(100_000);
    var table: bedwire.Directions = .{};
    for (std.enums.values(protocol.PacketKind)) |kind| {
        const id = protocol.registry.packetId(kind) orelse continue;
        switch (protocol.registry.packetDirection(kind)) {
            .client_to_server => table.server.unset(id),
            .server_to_client => table.client.unset(id),
            .bidirectional => {},
        }
    }
    break :blk table;
};

// The Mojang key that signed chains before the current one, which clients of that time may still present
const previous_mojang_root = "MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAE8ELkixyLcwlZryUQcu1TvPOmI2B7vX83ndnWRUaXm74wFfa5f/lwQNTfrLVHa2PmenpGI6JhIMUJaWZrjmMj90NoKNFSNBuKdm8rYiXsfaz3K36x/1U26HpG0ZxK/V1V";

// NetherNet frames have no 0xfe header, and DTLS stands in for Minecraft's own encryption
pub const session_policy: bedwire.SessionPolicy = .{ .encryption = .disabled, .batch_header = false, .directions = &directions };

pub fn sessionPolicy(security: Peer.Security) bedwire.SessionPolicy {
    return switch (security) {
        .transport => session_policy,
        .bedrock => .{ .encryption = .required, .batch_header = true, .directions = &directions },
        .none => .{ .encryption = .disabled, .batch_header = true, .directions = &directions },
    };
}

pub const limits: bedwire.Limits = .{
    .max_frame_bytes = 2 * 1024 * 1024,
    .max_batch_bytes = 4 * 1024 * 1024,
    .max_packet_bytes = 2 * 1024 * 1024,
};

const player_compression: bedwire.compression.Algorithm = .deflate;
const player_compression_threshold = 256;
// Used once, right away
pub const login_lifetime_s = 60;

// One per worker, used by one call at a time
pub const Shared = struct {
    pool: bedwire.BufferPool,
    key: Ecdsa.KeyPair,
    keys: *Keys,
    batch: [][]const u8,
    scratch: []u8 = &.{},
    translated: std.heap.ArenaAllocator,
    adapted: [2]Adapted,
    window: []u8 = &.{},
    hooks: ?Hooks = null,
    transfers: bool = true,
    budget: ?*Budget = null,
    logins: ?*Rate = null,
    player_bytes_per_second: u32 = 0,
    player_packets_per_second: u32 = 0,
    backends: []const Backend = &.{},
    external_transfers: bool = false,
    // The key a bare certificate chain must start from, when it isn't one of Mojang's
    chain_root: ?Ecdsa.PublicKey = null,
    sctp_recovery_profile: protocol.packets.network_settings.SctpRecoveryProfile = .default,

    pub fn init(gpa: std.mem.Allocator, key: Ecdsa.KeyPair, keys: *Keys) !Shared {
        // libdeflate's level 1 is about twice as fast as its level 3 with the same output on game traffic
        var pool: bedwire.BufferPool = try .init(gpa, limits, .{ .rx_slots = 1, .tx_slots = 1, .deflate_level = 1 });
        errdefer pool.deinit();
        return .{ .pool = pool, .key = key, .keys = keys, .batch = try gpa.alloc([]const u8, limits.max_packets_per_batch), .translated = .init(gpa), .adapted = @splat(.{ .arena = .init(gpa) }) };
    }

    pub fn deinit(self: *Shared, gpa: std.mem.Allocator) void {
        self.translated.deinit();
        for (&self.adapted) |*side| side.deinit(gpa);
        gpa.free(self.window);
        gpa.free(self.scratch);
        gpa.free(self.batch);
        self.pool.deinit();
    }
};

/// What one pass through a protocol adapter produced, indexed by the direction it translated.
pub const Adapted = struct {
    arena: std.heap.ArenaAllocator,
    // The translated packets, and those the adapter sent back the way the input came
    forward: std.ArrayList([]const u8) = .empty,
    back: std.ArrayList([]const u8) = .empty,
    bytes: usize = 0,
    failed: bool = false,

    // What a batch may hold, twice over, since one chunk can become several packets
    const max_bytes = 2 * limits.max_batch_bytes;
    const max_packets = 2 * limits.max_packets_per_batch;

    fn fits(self: *const Adapted, len: usize) bool {
        return len <= max_bytes - self.bytes and self.forward.items.len + self.back.items.len < max_packets;
    }

    fn deinit(self: *Adapted, gpa: std.mem.Allocator) void {
        self.forward.deinit(gpa);
        self.back.deinit(gpa);
        self.arena.deinit();
    }

    fn reset(self: *Adapted) void {
        self.forward.clearRetainingCapacity();
        self.back.clearRetainingCapacity();
        self.bytes = 0;
        self.failed = false;
        _ = self.arena.reset(.{ .retain_with_limit = 256 * 1024 });
    }
};

const Sink = struct {
    gpa: std.mem.Allocator,
    side: *Adapted,
    direction: abi.Direction,
    reserved: []u8 = &.{},

    fn discard(self: *Sink) void {
        self.side.arena.allocator().free(self.reserved);
        self.reserved = &.{};
    }

    fn reserve(context: *anyopaque, capacity: usize) callconv(.c) ?[*]u8 {
        const self: *Sink = @ptrCast(@alignCast(context));
        const side = self.side;
        self.discard();
        if (capacity == 0 or capacity > limits.max_packet_bytes or !side.fits(capacity)) return null;
        self.reserved = side.arena.allocator().alloc(u8, capacity) catch {
            side.failed = true;
            return null;
        };
        return self.reserved.ptr;
    }

    fn commit(context: *anyopaque, target: abi.PacketTarget, len: usize) callconv(.c) abi.Status {
        const self: *Sink = @ptrCast(@alignCast(context));
        const side = self.side;
        if (len == 0 or len > self.reserved.len or @backingInt(target) > 1) return .invalid_argument;
        const onward: abi.PacketTarget = if (self.direction == .from_player) .backend else .player;
        const list = if (target == onward) &side.forward else &side.back;
        list.append(self.gpa, self.reserved[0..len]) catch {
            side.failed = true;
            return .failed;
        };
        side.bytes += len;
        if (len < self.reserved.len) _ = side.arena.allocator().resize(self.reserved, len);
        self.reserved = &.{};
        return .ok;
    }
};

test "adapter reservations expire and only committed bytes occupy the arena" {
    const gpa = std.testing.allocator;
    var side: Adapted = .{ .arena = .init(gpa) };
    defer side.deinit(gpa);
    var sink: Sink = .{ .gpa = gpa, .side = &side, .direction = .from_player };
    try std.testing.expect(Sink.reserve(&sink, 1024) != null);
    try std.testing.expect(Sink.reserve(&sink, 0) == null);
    try std.testing.expectEqual(abi.Status.invalid_argument, Sink.commit(&sink, .backend, 1));
    for (0..64) |i| {
        const room = Sink.reserve(&sink, 4096) orelse return error.NoSpaceLeft;
        room[0] = @intCast(i);
        try std.testing.expectEqual(abi.Status.ok, Sink.commit(&sink, .backend, 1));
    }
    try std.testing.expect(side.arena.queryCapacity() < 64 * 4096);
    for (side.forward.items, 0..) |bytes, i| try std.testing.expectEqual(i, bytes[0]);
}

pub const Hooks = struct {
    plugins: *Plugins,
    worker: u32,
};

pub const Ends = struct {
    io: std.Io,
    stats: *Stats,
    player: *Peer,
    backend: ?*Peer,
};

pub const PlayerPhase = enum { settings, login, handshake, ready };

gpa: std.mem.Allocator,
shared: *Shared,
player: bedwire.Session,
upstream: Upstream,
player_phase: PlayerPhase = .settings,
// Set once a client of another protocol is recognised; everything to and from the player then goes through it
adapter: ?*const abi.ProtocolAdapter = null,
adapter_state: ?*anyopaque = null,
identity: ?bedwire.Identity = null,
// A verified Login whose sender still has to show it holds the key, which over RakNet only the handshake does
unproven: ?bedwire.Identity = null,
admission_pending: bool = false,
client_data: ?[]u8 = null,
// Signed into backend Logins, since backends only see the proxy's address
player_address: ?std.Io.net.IpAddress = null,
initial_packs: packs.Fingerprint = .{},
initial_registries: registries.Fingerprint = .{},
transferred: bool = false,
client_state: ClientState = .{},
gameplay: Gameplay = .{},
client_dimension: i32 = Handoff.overworld,
// New backend packets wait here until the client is in their dimension
hold: ?*Queue = null,
syncing: bool = false,
dimension_acks: u32 = 0,
// Dimension changes the client hasn't answered. Those still open at a transfer's commit answer the
// old backend, so their acks mustn't count as the handoff's.
unacked_legacy: u32 = 0, // id-less changes, which a legacy PlayerAction answers
// Id'd changes whose screen the client hasn't closed. Backends serialize dimension changes, so
// spillover is rare; a full set evicts its oldest, letting the backend expire that change itself.
backend_pending_ids: [3]?u32 = .{ null, null, null },
stale_acks: u32 = 0,
handoff_acks: u8 = 0,
// The handoff's change the client hasn't answered yet, by the id we sent it. Null once counted.
handoff_pending_id: ?u32 = null,
// Set once a screen ack settles a handoff step, so a legacy twin (some clients send both) is ignored.
ack_by_screen: bool = false,
// The pending handoff id is the via detour's, not the target's. The via's fake world can never
// finish loading, so its step also settles on the screen opening, not only its closing.
handoff_via_pending: bool = false,
// A step was forced at its deadline: this client answers late or not at all, so any legacy ack
// that shows up afterwards names a step already settled and must not stand in for the next one.
handoff_silent: bool = false,
// Source of handoff loading-screen ids, drawn from the band Handoff.allocated reserves for the proxy.
loading_ids: u32 = Handoff.proxy_id_base,
target_spawned: bool = false,
client_ids: self_id.Ids = .{},
backend_ids: self_id.Ids = .{},
chunk_radius: ?struct { radius: i32, max: u8 } = null,
cache_supported: ?bool = null,
plugin_player: abi.Player = .{},
commands_sent: bool = false,
redirect: ?Backend.Id = null,
redirect_warned: bool = false,
moving: bool = false,
// The old backend's kick, held back while the player moves or is about to
held_kick: ?[]u8 = null,
early: PacketQueue,
inbound: Rate = .unlimited,
inbound_packets: Rate = .unlimited,

const AddressText = struct {
    address: ?std.Io.net.IpAddress,

    pub fn format(self: AddressText, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.address) |address| return w.print("{f}", .{address});
        try w.writeAll("an unknown address");
    }
};

fn addressText(self: *const Managed) AddressText {
    return .{ .address = self.player_address };
}

pub fn create(gpa: std.mem.Allocator, shared: *Shared, security: Peer.Security, player_address: std.Io.net.IpAddress, early_packets: u32, early_bytes: u32) !*Managed {
    const self = try gpa.create(Managed);
    errdefer gpa.destroy(self);
    var player: bedwire.Session = try .init(.server, .{ .pool = &shared.pool, .policy = sessionPolicy(security), .protocol_version = protocol.protocol_version });
    errdefer player.deinit();
    self.* = .{
        .gpa = gpa,
        .shared = shared,
        .player = player,
        .upstream = try .init(shared),
        .player_address = if (player_address.getPort() == 0) null else player_address,
        .early = .init(early_packets, early_bytes, shared.budget),
        .inbound = .bytes(shared.player_bytes_per_second),
        .inbound_packets = if (shared.player_packets_per_second == 0) .unlimited else .init(shared.player_packets_per_second, 4 * @as(u64, shared.player_packets_per_second)),
    };
    return self;
}

pub fn destroy(self: *Managed) void {
    if (self.adapter) |adapter| if (adapter.close) |close| {
        const hooks = self.shared.hooks.?;
        const scope: Work.Scope = .enter(hooks.worker, hooks.plugins);
        defer scope.leave();
        close(adapter.user, self.adapter_state);
    };
    self.player.deinit();
    self.upstream.deinit();
    if (self.identity) |*identity| identity.deinit();
    if (self.unproven) |*identity| identity.deinit();
    if (self.client_data) |json| self.gpa.free(json);
    self.client_state.deinit(self.gpa);
    self.gameplay.deinit(self.gpa);
    self.early.deinit(self.gpa);
    self.dropKick();
    self.gpa.destroy(self);
}

pub fn loginHints(self: *Managed, out: *abi.LoginHints) !void {
    out.* = .{};
    const Data = struct { DeviceId: []const u8 = "", ClientRandomId: i64 = 0, SelfSignedId: []const u8 = "" };
    var parsed = try std.json.parseFromSlice(Data, self.gpa, self.client_data orelse return error.NotAuthenticated, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const value = parsed.value;
    if (value.DeviceId.len <= out.device.len) {
        @memcpy(out.device[0..value.DeviceId.len], value.DeviceId);
        out.device_len = @intCast(value.DeviceId.len);
    }
    if (value.SelfSignedId.len <= out.self_signed.len) {
        @memcpy(out.self_signed[0..value.SelfSignedId.len], value.SelfSignedId);
        out.self_len = @intCast(value.SelfSignedId.len);
    }
    if (value.ClientRandomId != 0) out.client_len = @intCast((try std.fmt.bufPrint(&out.client, "{d}", .{value.ClientRandomId})).len);
    if (self.player_address) |address| {
        var ip = address;
        ip.setPort(0);
        out.address_len = @intCast((try std.fmt.bufPrint(&out.address, "{f}", .{ip})).len);
    }
}

pub fn inGame(self: *const Managed) bool {
    return self.upstream.phase == .ready and self.player.state == .in_game;
}

pub fn upstreamContext(self: *Managed, ends: Ends, backend: *Peer) Upstream.Context {
    return .{ .gpa = self.gpa, .io = ends.io, .stats = ends.stats, .shared = self.shared, .backend = backend };
}

pub fn loginUpstream(self: *Managed, upstream: *Upstream, ctx: Upstream.Context) !void {
    try upstream.login(ctx, &self.identity.?, self.client_data.?, self.player_address);
}

pub fn swapUpstream(self: *Managed, next: Upstream) Upstream {
    const previous = self.upstream;
    self.upstream = next;
    self.transferred = true;
    return previous;
}

pub fn deliver(self: *Managed, ends: Ends, packets: []const []const u8) !usize {
    var batch = self.newBatch(ends, true, null);
    errdefer batch.discard();
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    var skipped: usize = 0;
    for (packets) |packet| {
        const header = protocol.packet.decode(packet, .{ .max_packet_bytes = @max(packet.len, 1) }) catch {
            skipped += 1;
            continue;
        };
        const kind = Current.packetKind(header.header.packet_id);
        if (!admits(self.player.state, .server, header.header.packet_id)) {
            skipped += 1;
            continue;
        }
        if (kind == .transfer and self.redirects(ends, packet)) continue;
        var bytes = packet;
        // The new backend's command list replaces the client's, plugin commands included
        if (kind == .available_commands) if (self.pluginCommands()) |plugins| {
            bytes = self.advertise(arena.allocator(), plugins, bytes) orelse bytes;
        };
        _ = try batch.add(header.header.packet_id, bytes);
    }
    try batch.flush();
    return skipped;
}

pub fn spawnTarget(self: *Managed, ends: Ends) !void {
    var buffer: [16]u8 = undefined;
    try self.upstream.send(self.upstreamContext(ends, ends.backend orelse return error.BackendClosed), &.{try encodeTyped(&buffer, .{ .set_local_player_as_initialised = .{ .player_id = self.backend_ids.runtime } })});
    if (self.upstream.session.state == .spawn_ready) try self.upstream.session.advance(.in_game);
}

fn idSwap(self: *const Managed) ?self_id.Swap {
    const ids: self_id.Swap = .{ .client = self.client_ids, .backend = self.backend_ids };
    return if (self.transferred and ids.active()) ids else null;
}

fn newBatch(self: *Managed, ends: Ends, to_player: bool, now_ms: ?u64) Batch {
    var batch: Batch = .{ .managed = self, .ends = ends, .to_player = to_player };
    const hooks = self.shared.hooks orelse return batch;
    if (hooks.plugins.tracking.player) self.gameplay.now_ms = now_ms orelse clock.ms(ends.io);
    if (hooks.plugins.packetTable(if (to_player) .from_backend else .from_player)) |table| {
        if (self.player.state != .in_game or table.in_game) batch.table = table;
    }
    return batch;
}

const Batch = struct {
    managed: *Managed,
    ends: Ends,
    to_player: bool,
    table: ?*const Packets.Table = null,
    count: usize = 0,
    added: usize = 0,

    // Returns what was queued, or null if a plugin cancelled the packet
    fn add(self: *Batch, id: u10, bytes: []const u8) !?[]const u8 {
        const shared = self.managed.shared;
        const kind = Current.packetKind(id);
        var packet = bytes;
        if (self.count == shared.batch.len) try self.flush();
        // Plugins and ClientState see the client's ids in both directions
        const ids = self.managed.idSwap();
        if (self.to_player) if (ids) |swap| {
            const span = trace.zone(@src(), "packet modification");
            defer span.end();
            packet = try swap.apply(shared.translated.allocator(), kind, packet, protocolLimits()) orelse packet;
        };
        // Only this call can borrow the validator's decode. A replacement or ID rewrite changes its input.
        var validated: ?protocol.BorrowedEnvelope = null;
        if (self.table) |table| {
            const in_game = self.managed.player.state == .in_game;
            if (table.wants(id, in_game)) {
                if (shared.scratch.len == 0) shared.scratch = try self.managed.gpa.alloc(u8, Packets.scratch_bytes);
                const hooks = shared.hooks.?;
                const call: Packets.Call = .{
                    .io = self.ends.io,
                    .worker = hooks.worker,
                    .player = self.managed.plugin_player,
                    .direction = if (self.to_player) .from_backend else .from_player,
                    .in_game = in_game,
                    .slow_ns = hooks.plugins.options.slow_callback_ns,
                };
                const checker: Checker = .{ .managed = self.managed, .to_player = self.to_player, .validated = &validated };
                switch (Packets.run(table, call, id, packet, shared.scratch, checker)) {
                    .pass => {},
                    .cancel => return null,
                    .replace => |replacement| {
                        packet = try shared.translated.allocator().dupe(u8, replacement);
                        validated = null;
                    },
                }
            }
        }
        if (!self.to_player and kind == .command_request) if (shared.hooks) |hooks| if (hooks.plugins.hasCommands()) command: {
            const envelope = validated orelse try decode(packet);
            // A split-screen guest shares the host's handle and XUID, so its commands go to the backend
            if (envelope.header.sender_subclient != 0) break :command;
            const request = try typed(envelope, .command_request);
            switch (hooks.plugins.runCommand(hooks.worker, self.ends.io, self.managed.plugin_player, request.command)) {
                .not_plugin => {},
                .ran => return null,
                .denied => {
                    self.managed.sendText(self.ends, "You don't have permission to use this command.") catch |err| {
                        if (err == error.UntranslatablePacket) return err;
                    };
                    return null;
                },
            }
        };
        if (self.to_player) {
            try self.managed.sentToPlayer(kind, packet, validated);
        } else {
            if (ids) |swap| if (try swap.apply(shared.translated.allocator(), kind, packet, protocolLimits())) |translated| {
                packet = translated;
                validated = null;
            };
            if (Gameplay.fromPlayer(kind) and self.managed.tracking().player) {
                if (validated == null) validated = decode(packet) catch null;
                if (validated) |decoded| self.managed.gameplay.reported(decoded);
            }
        }
        shared.batch[self.count] = packet;
        self.count += 1;
        self.added += 1;
        return packet;
    }

    /// Ends a batch that came from one frame of `total` packets. If every one of them was queued as it
    /// arrived, the frame goes out as it came in, which skips encoding and compressing it again.
    /// Not from an encrypted leg: reading the packets decrypted the frame, and its cipher only runs forwards.
    fn finish(self: *Batch, frame: []const u8, total: usize, intact: bool) !void {
        const managed = self.managed;
        const encrypted = if (self.to_player) managed.upstream.session.encrypted() else managed.player.encrypted();
        if (intact and !encrypted and total != 0 and self.added == total and self.count == total) {
            const stats = self.ends.stats;
            const reused = if (self.to_player)
                managed.upstream.session.canRelayTo(&managed.player) and try relay(&managed.upstream.session, &managed.player, self.ends.player, stats, .bytes_to_player, frame)
            else if (self.ends.backend) |backend|
                managed.held_kick == null and managed.player.canRelayTo(&managed.upstream.session) and try relay(&managed.player, &managed.upstream.session, backend, stats, .bytes_to_backend, frame)
            else
                false;
            if (reused) {
                stats.bump(.managed_reused_batches, 1);
                self.count = 0;
            }
        }
        try self.flush();
    }

    fn flush(self: *Batch) !void {
        defer if (!self.managed.shared.translated.reset(.{ .retain_with_limit = 256 * 1024 })) self.discard();
        if (self.count == 0) return;
        const packets = self.managed.shared.batch[0..self.count];
        self.count = 0;
        if (self.to_player) return self.managed.sendToPlayer(self.ends, packets);
        // A backend that kicked the player takes nothing more, and until the move commits there's nowhere else to send it
        if (self.managed.held_kick != null) return;
        const backend = self.ends.backend orelse return if (self.managed.moving) {} else error.BackendClosed;
        try self.managed.upstream.send(self.managed.upstreamContext(self.ends, backend), packets);
    }

    fn discard(self: *Batch) void {
        _ = self.managed.shared.translated.reset(.free_all);
    }
};

const Checker = struct {
    managed: *Managed,
    to_player: bool,
    validated: *?protocol.BorrowedEnvelope,

    pub fn permits(self: Checker, packet_type: abi.PacketType) bool {
        const id = Current.packetId(Packets.Decoded.kind(packet_type) orelse return false) orelse return false;
        return admits(self.managed.player.state, if (self.to_player) .server else .client, id);
    }

    pub fn decode(self: Checker, bytes: []const u8, packet_type: abi.PacketType) Packets.Decoded.Error!Packets.Decoded.Value {
        if (!self.permits(packet_type)) return error.InvalidArgument;
        return Packets.Decoded.decode(bytes, packet_type, protocolLimits());
    }

    pub fn valid(self: Checker, bytes: []const u8) bool {
        const packet = Managed.decode(bytes) catch return false;
        if (!admits(self.managed.player.state, if (self.to_player) .server else .client, packet.header.packet_id)) return false;
        self.validated.* = packet;
        return true;
    }
};

pub fn sendText(self: *Managed, ends: Ends, text: []const u8) !void {
    var buffer: [Plugins.max_message_bytes + 64]u8 = undefined;
    try self.sendToPlayer(ends, &.{try encodeTyped(&buffer, .{ .text = .{
        .localize = false,
        .body = .{ .message_only = .{ .message_type = .raw, .message = text } },
        .senders_xuid = "",
        .platform_id = "",
        .filtered_message = null,
    } })});
}

pub fn sendDisconnect(self: *Managed, ends: Ends, reason: []const u8) !void {
    var buffer: [Plugins.max_message_bytes + 32]u8 = undefined;
    try self.sendToPlayer(ends, &.{try encodeTyped(&buffer, .{ .disconnect = .{
        .reason = .disconnected,
        .messages = .{ .messages = .{ .message = reason, .filtered_message = "" } },
    } })});
}

pub fn inject(self: *Managed, ends: Ends, target: abi.PacketTarget, packet: []const u8) !void {
    if (!self.inGame() or self.hold != null or self.syncing) return error.NotInGame;
    const kind = Current.packetKind((try protocol.packet.decode(packet, protocolLimits())).header.packet_id);
    switch (target) {
        .player => {
            try self.sendToPlayer(ends, &.{packet});
            // Injections bypass newBatch, so a setback needs its own delivery time.
            const tracked = self.tracking();
            if (tracked.player and Gameplay.fromBackend(kind, tracked)) self.gameplay.now_ms = clock.ms(ends.io);
            try self.sentToPlayer(kind, packet, null);
        },
        .backend => {
            try self.upstream.send(self.upstreamContext(ends, ends.backend orelse return error.BackendClosed), &.{packet});
            _ = try self.sentToBackend(kind, packet);
        },
        else => return error.InvalidTarget,
    }
}

pub fn sendOutbox(self: *Managed, ends: Ends, outbox: *const Outbox) !void {
    var start: usize = 0;
    while (start < outbox.count()) {
        const packets = outbox.slices(start, self.shared.batch);
        try self.sendToPlayer(ends, packets);
        start += packets.len;
    }
}

fn tracking(self: *const Managed) Gameplay.Tracking {
    const hooks = self.shared.hooks orelse return .{};
    return hooks.plugins.tracking;
}

// Proxy state follows what was delivered, after plugins had their say
fn sentToPlayer(self: *Managed, kind: ?protocol.PacketKind, packet: []const u8, validated: ?protocol.BorrowedEnvelope) !void {
    const client = ClientState.tracks(kind);
    const gameplay = Gameplay.fromBackend(kind, self.tracking());
    if (kind != .change_dimension and !client and !gameplay) return;
    const decoded = validated orelse decode(packet) catch |err| {
        if (kind == .change_dimension) return err;
        if (client) self.client_state.untracked = true;
        return;
    };
    if (kind == .change_dimension) {
        const change = try typed(decoded, .change_dimension);
        // Clients only answer a change to another dimension
        if (change.dimension_id != self.client_dimension) {
            if (change.loading_screen_id) |id| self.addBackendId(id) else self.unacked_legacy +|= 1;
        }
        self.client_dimension = change.dimension_id;
    }
    if (gameplay) self.gameplay.sent(self.gpa, decoded);
    if (client) self.client_state.observe(self.gpa, decoded) catch {
        self.client_state.untracked = true;
    };
}

fn sentToBackend(self: *Managed, kind: ?protocol.PacketKind, packet: []const u8) !?bedwire.State {
    switch (kind orelse return null) {
        .request_chunk_radius => {
            const request = try typed(try decode(packet), .request_chunk_radius);
            self.chunk_radius = .{ .radius = request.chunk_radius, .max = request.max_chunk_radius };
        },
        .client_cache_status => self.cache_supported = (try typed(try decode(packet), .client_cache_status)).is_cache_supported,
        .container_close => self.client_state.containerClosed(),
        .virtual_container_close => {
            const close = try typed(try decode(packet), .virtual_container_close);
            if (close.kind == .closed) self.client_state.virtualContainerClosed(close.session_id);
        },
        .resource_pack_client_response => {
            const response = try typed(try decode(packet), .resource_pack_client_response);
            return if (response.response == .resource_pack_stack_finished) .waiting_for_start_game else null;
        },
        .set_local_player_as_initialised => return if (self.player.state == .spawn_ready) .in_game else null,
        else => {},
    }
    return null;
}

// The stage rule for the session's own packets, and the protocol's direction for the rest
fn admits(state: bedwire.State, sender: bedwire.Role, id: u10) bool {
    const control = bedwire.PacketKind.fromId(id);
    return state.permits(.{}, sender, control) and (control != null or directions.permits(sender, id));
}

pub fn decode(packet: []const u8) !protocol.BorrowedEnvelope {
    return Current.decodeBorrowed(packet, protocolLimits());
}

fn protocolLimits() protocol.DecodeLimits {
    return .{ .max_packet_bytes = limits.max_packet_bytes, .max_string_bytes = limits.max_packet_bytes, .max_byte_array_bytes = limits.max_packet_bytes, .max_nbt_bytes = limits.max_packet_bytes };
}

pub fn backendConnected(self: *Managed, ends: Ends) !void {
    try self.upstream.connected(self.upstreamContext(ends, ends.backend.?));
}

// ClientState, the chunk radius, gameplay tracking and plugin commands have to see every batch
fn relayable(self: *const Managed, direction: abi.Direction) bool {
    if (self.shared.transfers or !self.inGame() or self.adapter != null) return false;
    if (direction == .from_player and self.shared.player_packets_per_second != 0) return false;
    // Backend Transfer packets are checked against [[backend]] unless any address is allowed
    if (direction == .from_backend and !self.shared.external_transfers) return false;
    const hooks = self.shared.hooks orelse return true;
    const tracked = hooks.plugins.tracking;
    if (tracked.player or (tracked.entities and direction == .from_backend)) return false;
    if (hooks.plugins.packetTable(direction)) |table| if (table.in_game) return false;
    return !hooks.plugins.hasCommands();
}

fn pluginCommands(self: *const Managed) ?*const Plugins {
    const hooks = self.shared.hooks orelse return null;
    return if (hooks.plugins.hasCommands()) hooks.plugins else null;
}

fn advertise(self: *Managed, arena: std.mem.Allocator, plugins: *const Plugins, backend: ?[]const u8) ?[]const u8 {
    self.commands_sent = true;
    return commands.merge(arena, plugins, backend, limits.max_packet_bytes, protocolLimits()) catch |err| {
        session_log.warn("Plugin commands not advertised: {t}", .{err});
        return null;
    };
}

fn relay(source: anytype, dest: anytype, sink: anytype, stats: *Stats, comptime counter: std.meta.FieldEnum(Stats), payload: []const u8) !bool {
    const span = trace.zone(@src(), "opaque relay");
    defer span.end();
    const frame = source.relayTo(dest, payload) catch |err| switch (err) {
        error.IncompatibleRelay => {
            stats.bump(.managed_relay_incompatible, 1);
            return false;
        },
        else => return err,
    };
    defer frame.release();
    sink.send(frame.bytes) catch |err| {
        dest.close();
        return err;
    };
    stats.bump(counter, frame.bytes.len);
    stats.bump(messages(counter), 1);
    return true;
}

fn relayed(stats: *Stats, payload: []const u8) void {
    stats.bump(.managed_relayed_batches, 1);
    stats.bump(.managed_relayed_bytes, payload.len);
}

pub fn fromPlayer(self: *Managed, ends: Ends, payload: []const u8) !void {
    if (self.relayable(.from_player)) if (ends.backend) |client| {
        if (self.player.canRelayTo(&self.upstream.session)) {
            // Nothing was inflated here, so the limit counts what came off the wire
            try self.charge(ends, payload.len, clock.ms(ends.io));
            if (try relay(&self.player, &self.upstream.session, client, ends.stats, .bytes_to_backend, payload)) return relayed(ends.stats, payload);
        } else ends.stats.bump(.managed_relay_incompatible, 1);
    };
    if (self.player_phase == .settings) try self.adopt(ends, payload);
    ends.stats.bump(.managed_decoded_batches, 1);
    ends.stats.bump(.managed_decoded_bytes, payload.len);
    const span = trace.zone(@src(), "bedwire ingest");
    // Peer.next lends the frame through this call. Queued packets are copied before it returns.
    var packets = try self.player.ingestBorrowed(payload);
    span.end();
    defer packets.deinit();
    const now_ms = clock.ms(ends.io);
    try self.charge(ends, packets.reader.bytes.len, now_ms);
    if (self.player_phase == .ready) return self.relayFromPlayer(ends, &packets, payload, now_ms);

    // Bedwire allows one packet per batch until the login is through
    const packet = packets.next() orelse return error.MalformedBatch;
    switch (self.player_phase) {
        .settings => try self.answerSettings(ends, packet),
        .login => {
            try self.authenticate(ends, packet);
            if (ends.player.security() == .bedrock) return self.startEncryption(ends);
            try self.verified(ends);
        },
        .handshake => {
            // Only the holder of the Login's key could have encrypted this
            if (packet.kind != .client_to_server_handshake) return error.UnexpectedPacket;
            try self.verified(ends);
        },
        .ready => unreachable,
    }
}

// A client that opens with Login speaks a protocol from before RequestNetworkSettings. If a plugin adapts it,
// the session starts over with that protocol's framing, and the frame is then read as usual.
fn adopt(self: *Managed, ends: Ends, payload: []const u8) !void {
    const hooks = self.shared.hooks orelse return;
    if (!hooks.plugins.hasLoginFirstAdapter() or !self.player.policy.batch_header) return;
    const version = try self.openingLogin(payload) orelse return;
    const adapter = hooks.plugins.adapter(version) orelse {
        ends.stats.bump(.logins_rejected, 1);
        log.info("Rejected a login from {f}: no plugin adapts protocol {d}", .{ self.addressText(), version });
        return error.UnsupportedVersion;
    };
    var policy = sessionPolicy(ends.player.security());
    // The adapter's protocol numbers its packets differently, so the native direction table says nothing about them
    policy.directions = null;
    if (adapter.flags.legacy_chain) policy.connection_request_format = .legacy_chain;
    var player: bedwire.Session = try .init(.server, .{ .pool = &self.shared.pool, .policy = policy, .protocol_version = version, .features = .{
        .uses_request_network_settings = false,
        .compression_mode = .implicit,
        .initial_algorithm = .deflate,
        .supports_snappy = false,
        .login_flow = if (adapter.flags.legacy_chain) .certificate_chain else .oidc,
        .resource_pack_flow = .classic,
        .resource_pack_response = if (adapter.flags.fixed_pack_response) .fixed else .current,
        .cipher = if (adapter.flags.cfb8) .cfb8 else .ctr,
    } });
    errdefer player.deinit();
    var state: ?*anyopaque = null;
    if (adapter.open) |open| {
        const scope: Work.Scope = .enter(hooks.worker, hooks.plugins);
        defer scope.leave();
        if (open(adapter.user, &.{ .protocol = version, .worker = hooks.worker }, &state) != .ok) return error.AdapterRefused;
    }
    self.player.deinit();
    self.player = player;
    self.adapter = adapter;
    self.adapter_state = state;
    hooks.plugins.handles.setProtocol(self.plugin_player, version);
    self.player_phase = .login;
    ends.stats.bump(.adapted_sessions, 1);
}

// The protocol a frame's Login names, if the frame is one raw DEFLATE batch that starts with a Login
fn openingLogin(self: *Managed, payload: []const u8) !?u32 {
    // The native opening is an uncompressed RequestNetworkSettings, whose length byte isn't a DEFLATE block header
    if (payload.len < 3 or payload[0] != 0xfe or payload[1] & 0b110 == 0b110) return null;
    const shared = self.shared;
    if (shared.window.len == 0) shared.window = try self.gpa.alloc(u8, std.compress.flate.max_window_len);
    var reader: std.Io.Reader = .fixed(payload[1..]);
    var inflate: std.compress.flate.Decompress = .init(&reader, .raw, shared.window);
    // The batch's length prefix, the Login header and the big-endian protocol number
    var head: [16]u8 = undefined;
    const len = inflate.reader.readSliceShort(&head) catch return null;
    var at: usize = 0;
    while (at < len and head[at] & 0x80 != 0) at += 1;
    at += 1;
    if (at + 5 > len or head[at] != Current.packetId(.login).?) return null;
    return std.mem.readInt(u32, head[at + 1 ..][0..4], .big);
}

fn startEncryption(self: *Managed, ends: Ends) !void {
    var salt: [16]u8 = undefined;
    ends.io.random(&salt);
    const token = try bedwire.auth.login.serverHandshake(self.gpa, self.shared.key, salt, limits);
    defer self.gpa.free(token);
    const buffer = try self.gpa.alloc(u8, token.len + 16);
    defer self.gpa.free(buffer);
    try self.sendToPlayer(ends, &.{try encodeTyped(buffer, .{ .server_to_client_handshake = .{ .handshake_web_token = token } })});
    try self.player.installServerCrypto(self.shared.key.secret_key, salt);
    self.player_phase = .handshake;
}

fn verified(self: *Managed, ends: Ends) !void {
    try self.player.advance(.resource_packs);
    const identity = self.unproven.?;
    self.unproven = null;
    self.identity = identity;
    self.player_phase = .ready;
    ends.stats.bump(.logins_verified, 1);
    log.debug("Verified {s}", .{identity.display_name});
    if (!self.admission_pending and self.upstream.phase == .waiting_for_login) try self.loginUpstream(&self.upstream, self.upstreamContext(ends, ends.backend orelse return error.BackendClosed));
}

fn charge(self: *Managed, ends: Ends, bytes: usize, now_ms: u64) !void {
    if (self.inbound.take(now_ms, bytes)) return;
    ends.stats.bump(.player_floods, 1);
    return error.Flooding;
}

pub fn fromBackend(self: *Managed, ends: Ends, payload: []const u8) !void {
    // Bedwire refuses anything after a Disconnect, and the backend that sent it is on its way out
    if (self.held_kick != null) return;
    if (self.relayable(.from_backend)) {
        if (try relay(&self.upstream.session, &self.player, ends.player, ends.stats, .bytes_to_player, payload)) {
            // A virtual screen may have opened without ClientState seeing it.
            self.client_state.untracked = true;
            return relayed(ends.stats, payload);
        }
    }
    ends.stats.bump(.managed_decoded_batches, 1);
    ends.stats.bump(.managed_decoded_bytes, payload.len);
    const span = trace.zone(@src(), "bedwire ingest");
    var packets = try self.upstream.session.ingestBorrowed(payload);
    span.end();
    defer packets.deinit();
    if (self.upstream.phase == .ready) return self.relayFromBackend(ends, &packets, payload);

    const packet = packets.next() orelse return error.MalformedBatch;
    const ctx = self.upstreamContext(ends, ends.backend orelse return error.BackendClosed);
    const progress = self.upstream.receive(ctx, packet) catch |err| {
        if (err == error.BackendRefused and self.player_phase == .ready) self.sendToPlayer(ends, &.{packet.bytes}) catch {};
        return err;
    };
    switch (progress) {
        .wants_login => if (!self.admission_pending and self.player_phase == .ready) try self.loginUpstream(&self.upstream, ctx),
        .encrypted => {},
        .logged_in => {
            defer self.early.clear(self.gpa);
            var batch = self.newBatch(ends, false, null);
            errdefer batch.discard();
            var next_state: ?bedwire.State = null;
            for (self.early.items()) |bytes| {
                const id = Packets.packetId(bytes) orelse return error.MalformedBatch;
                const sent = try batch.add(id, bytes) orelse continue;
                if (try self.sentToBackend(Current.packetKind(id), sent)) |state| next_state = state;
            }
            try batch.flush();
            if (next_state) |state| try self.advance(state);
            // The player waits for this PlayStatus too, and packs may share its batch
            packets.reset();
            try self.relayFromBackend(ends, &packets, payload);
        },
    }
}

fn answerSettings(self: *Managed, ends: Ends, packet: bedwire.Packet) !void {
    const request = try typed(try decode(packet.bytes), .request_network_settings);
    var buffer: [32]u8 = undefined;
    if (request.client_network_version != Current.protocol_number) {
        const outdated = request.client_network_version < Current.protocol_number;
        self.sendToPlayer(ends, &.{try encodeTyped(&buffer, .{ .play_status = .{ .status = if (outdated) .loginfailed_clientold else .loginfailed_serverold } })}) catch {};
        return error.UnsupportedVersion;
    }
    try self.sendToPlayer(ends, &.{try encodeTyped(&buffer, .{ .network_settings = .{
        .compression_threshold = player_compression_threshold,
        .compression_algorithm = .zlib,
        .client_throttle_enabled = false,
        .client_throttle_threshold = 0,
        .client_throttle_scalar = 0,
        .sctp_recovery_profile = self.shared.sctp_recovery_profile,
    } })});
    try self.player.negotiateCompression(player_compression, player_compression_threshold);
    self.player_phase = .login;
}

fn authenticate(self: *Managed, ends: Ends, packet: bedwire.Packet) !void {
    if (self.shared.logins) |logins| if (!logins.take(clock.ms(ends.io), 1)) {
        ends.stats.bump(.logins_throttled, 1);
        self.sendDisconnect(ends, "Server is busy, try again shortly") catch {};
        return error.ServerBusy;
    };
    const keys = self.shared.keys.acquire();
    defer self.shared.keys.release(keys);
    const now = std.Io.Clock.real.now(ends.io).toSeconds();
    const policy: bedwire.TrustPolicy = if (self.player.features().login_flow == .certificate_chain)
        .{ .certificate_chain = .{ .now = now, .root = self.shared.chain_root, .previous_root = if (self.shared.chain_root == null) bedwire.crypto.spki.fromBase64(previous_mojang_root) catch unreachable else null } }
    else
        .{ .oidc = .{ .now = now, .keys = &keys.login } };
    var identity = self.player.authenticateLoginPacket(self.gpa, packet, policy) catch |err| {
        if (err == error.UnknownKey) self.shared.keys.markStale();
        if (err == error.OutOfMemory) ends.stats.bump(.auth_unavailable, 1) else ends.stats.bump(.logins_rejected, 1);
        log.info("Rejected a login from {f}: {t}", .{ self.addressText(), err });
        return err;
    };
    errdefer identity.deinit();
    const client_data = try clientData(self.gpa, try typed(try decode(packet.bytes), .login));
    errdefer self.gpa.free(client_data);
    // Without Minecraft encryption a captured Login could be replayed, unless it has to match the key the connection proved
    if (ends.player.security() != .bedrock) {
        const proven = ends.player.identityKey() orelse return error.Unauthenticated;
        if (!std.mem.eql(u8, &proven.toUncompressedSec1(), &identity.public_key.toUncompressedSec1())) {
            ends.stats.bump(.logins_rejected, 1);
            log.info("Rejected {s} from {f}: their login is signed with a key the connection never proved, likely a replay", .{ identity.display_name, self.addressText() });
            return error.Unauthenticated;
        }
    }

    self.unproven = identity;
    self.client_data = client_data;
}

fn relayFromPlayer(self: *Managed, ends: Ends, packets: *bedwire.Packets, frame: []const u8, now: u64) !void {
    var pass: FromPlayer = .{ .batch = self.newBatch(ends, false, now) };
    errdefer pass.batch.discard();
    const side = &self.shared.adapted[@backingInt(abi.Direction.from_player)];
    defer if (self.adapter != null) side.reset();
    while (packets.next()) |packet| {
        if (!self.inbound_packets.take(now, 1)) {
            ends.stats.bump(.packet_floods, 1);
            return error.Flooding;
        }
        if (self.adapter == null) {
            try self.fromPlayerPacket(ends, &pass, packet.id, packet.bytes);
            continue;
        }
        pass.intact = false;
        const first = side.forward.items.len;
        try self.translate(ends, .from_player, packet.id, packet.bytes);
        for (first..side.forward.items.len) |index| {
            const native = side.forward.items[index];
            const id = Packets.packetId(native) orelse return error.MalformedBatch;
            if (!admits(self.player.state, .client, id)) return error.UntranslatablePacket;
            try self.fromPlayerPacket(ends, &pass, id, native);
        }
    }
    try pass.batch.finish(frame, pass.total, pass.intact);
    if (side.back.items.len != 0) try send(&self.player, ends.player, ends.stats, .bytes_to_player, side.back.items);
    if (pass.next_state) |state| try self.advance(state);
    if (pass.next_state == .in_game and !self.commands_sent) if (self.pluginCommands()) |plugins| {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        if (self.advertise(arena.allocator(), plugins, null)) |packet| try self.sendToPlayer(ends, &.{packet});
    };
}

const FromPlayer = struct {
    batch: Batch,
    next_state: ?bedwire.State = null,
    total: usize = 0,
    intact: bool = true,
};

fn fromPlayerPacket(self: *Managed, ends: Ends, pass: *FromPlayer, id: u10, bytes: []const u8) !void {
    pass.total += 1;
    const kind = Current.packetKind(id);
    // Screen acks always name a loading screen, ours or the backend's, so they're checked even
    // when nothing is owed: a late answer to one of our steps must never reach the target.
    const acked: ?Handoff.Ack = if (kind == .server_bound_loading_screen or (kind == .player_action and (self.syncing or self.unacked() != 0)))
        Handoff.isAck(try decode(bytes))
    else
        null;
    if (acked) |ack| {
        const consumed = self.consumeAck(ack);
        if (self.syncing) log.debug("Dimension ack {s} {s}", .{ @tagName(ack), if (consumed) "consumed" else "forwarded" });
        if (consumed) return;
    } else if (kind == .virtual_container_close and try self.closedElsewhere(ends, bytes)) {
        return;
    } else if (self.syncing and Handoff.staleDuringSync(kind)) return;
    if (self.upstream.phase != .ready) return self.early.push(self.gpa, bytes);
    const sent = try pass.batch.add(id, bytes) orelse return;
    if (sent.ptr != bytes.ptr) pass.intact = false;
    if (try self.sentToBackend(kind, sent)) |state| pass.next_state = state;
}

/// Runs one packet through the session's adapter and queues what comes out in `shared.adapted`.
fn translate(self: *Managed, ends: Ends, direction: abi.Direction, id: u10, bytes: []const u8) !void {
    const adapter = self.adapter.?;
    const hooks = self.shared.hooks.?;
    const side = &self.shared.adapted[@backingInt(direction)];
    var sink: Sink = .{ .gpa = self.gpa, .side = side, .direction = direction };
    defer sink.discard();
    const result = result: {
        const span = trace.zone(@src(), "protocol adapter");
        defer span.end();
        const scope: Work.Scope = .enter(hooks.worker, hooks.plugins);
        defer scope.leave();
        break :result adapter.translate.?(adapter.user, &.{
            .direction = direction,
            .worker = hooks.worker,
            .id = id,
            .player = self.plugin_player,
            .state = self.adapter_state,
            .bytes = .of(bytes),
            .sink = &.{ .context = &sink, .reserve = Sink.reserve, .commit = Sink.commit },
        });
    };
    if (side.failed) return error.OutOfMemory;
    switch (result) {
        .pass => {
            if (!side.fits(bytes.len)) return error.LimitExceeded;
            try side.forward.append(self.gpa, bytes);
            side.bytes += bytes.len;
        },
        .handled => {},
        else => {
            ends.stats.bump(.adapter_failures, 1);
            return error.UntranslatablePacket;
        },
    }
}

// A close for a screen of a backend the player left never reaches the current one. The proxy confirms
// those it asked for in the old backend's place.
fn closedElsewhere(self: *Managed, ends: Ends, packet: []const u8) !bool {
    const close = try typed(try decode(packet), .virtual_container_close);
    if (self.client_state.closedForProxy(close)) {
        var buffer: [32]u8 = undefined;
        try self.sendToPlayer(ends, &.{try encodeTyped(&buffer, .{ .virtual_container_close = .{ .session_id = close.session_id, .kind = .confirmed, .cause = .unknown } })});
        return true;
    }
    return !self.client_state.ownsVirtual(close.session_id);
}

pub fn startSync(self: *Managed, handoff_acks: u8, target_dimension: i32) void {
    self.syncing = true;
    self.dimension_acks = 0;
    self.stale_acks = self.unacked();
    self.unacked_legacy = 0;
    self.backend_pending_ids = .{ null, null, null };
    self.handoff_acks = handoff_acks;
    self.handoff_pending_id = null;
    self.handoff_via_pending = false;
    self.ack_by_screen = false;
    self.handoff_silent = false;
    self.client_dimension = target_dimension;
}

fn unacked(self: *const Managed) u32 {
    var total = self.unacked_legacy;
    for (self.backend_pending_ids) |id| {
        if (id != null) total += 1;
    }
    return total;
}

fn addBackendId(self: *Managed, id: u32) void {
    for (&self.backend_pending_ids) |*slot| if (slot.* == null) {
        slot.* = id;
        return;
    };
    self.backend_pending_ids = .{ self.backend_pending_ids[1], self.backend_pending_ids[2], id };
}

fn dropBackendId(self: *Managed, id: u32) bool {
    for (&self.backend_pending_ids) |*slot| if (slot.* == id) {
        slot.* = null;
        return true;
    };
    return false;
}

/// Takes one dimension-change ack, saying whether the proxy consumed it. A true answer keeps the
/// packet from the backend: it named a step of ours, or the old side of the switch.
fn consumeAck(self: *Managed, ack: Handoff.Ack) bool {
    switch (ack) {
        // Screen acks name the change they settle, so they can't be confused with the handoff's.
        .screen => |id| {
            if (self.handoff_pending_id) |pending| if (id == pending) return self.takeHandoffScreenAck();
            // Stale or late: it answers a screen the proxy itself handed out, or a change already
            // settled. The target never issued an id in our band, so it must not see this.
            if (self.syncing or Handoff.allocated(id)) return true;
            // The backend's own id: our bookkeeping drops it, and the close still goes through so
            // the backend can release whatever the open screen was holding.
            _ = self.dropBackendId(id);
            return false;
        },
        .start => |id| {
            if (self.handoff_via_pending) {
                if (self.handoff_pending_id) |pending| if (id == pending) return self.takeHandoffScreenAck();
            }
            // A screen in our band was opened by us alone; any other open screen during a switch
            // belongs to its old side. Either way the target must not hear about it.
            return self.syncing or Handoff.allocated(id);
        },
        // A legacy ack names no step. Outside a transfer it answers the current backend; during
        // one only the pending step can take it, so duplicates and early answers die here rather
        // than skip a step forward.
        .legacy => {
            if (!self.syncing) {
                if (self.unacked_legacy != 0) self.unacked_legacy -= 1;
                return false;
            }
            if (self.ack_by_screen or self.handoff_silent) return true;
            return self.takeHandoffAck();
        },
    }
}

// Acks of changes from before the commit are dropped, then the handoff's own are counted, and later ones
// answer the target
fn takeHandoffAck(self: *Managed) bool {
    if (self.stale_acks != 0) {
        self.stale_acks -= 1;
        return true;
    }
    if (self.handoff_acks == 0) return self.unacked() == 0;
    // No pending id means the next step's change isn't out yet: drop the duplicate ack rather than skip ahead.
    if (self.handoff_pending_id == null) return true;
    self.handoff_acks -= 1;
    self.dimension_acks += 1;
    self.handoff_pending_id = null;
    self.handoff_via_pending = false;
    return true;
}

// A screen ack proved which step it settles by its id, so unlike the legacy one it never
// answers the old backend's still-open changes.
fn takeHandoffScreenAck(self: *Managed) bool {
    if (self.handoff_acks == 0) return false;
    self.handoff_acks -= 1;
    self.dimension_acks += 1;
    self.handoff_pending_id = null;
    self.handoff_via_pending = false;
    self.ack_by_screen = true;
    return true;
}

// A client that answers the handoff changes not at all must still get across: the transfer counts
// the silent step settled once its deadline passes, like a backend gives up on a stuck screen.
pub fn forceHandoffAck(self: *Managed) bool {
    if (self.handoff_acks == 0) return false;
    self.handoff_acks -= 1;
    self.dimension_acks += 1;
    self.handoff_pending_id = null;
    self.handoff_via_pending = false;
    self.handoff_silent = true;
    return true;
}

// Handoff loading-screen ids, wrapped inside the reserved band so they never fall into the small
// per-session range backends hand out. The band is wide enough that one session can't cycle it
// while a screen it opened is still answerable.
pub fn nextLoadingId(self: *Managed) u32 {
    self.loading_ids = if (self.loading_ids == std.math.maxInt(u32)) Handoff.proxy_id_base + 1 else self.loading_ids + 1;
    return self.loading_ids;
}

fn relayFromBackend(self: *Managed, ends: Ends, packets: *bedwire.Packets, frame: []const u8) !void {
    var start_game = false;
    var kicked = false;
    var batch = self.newBatch(ends, true, null);
    errdefer batch.discard();
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    var total: usize = 0;
    var intact = true;
    while (packets.next()) |packet| {
        total += 1;
        const kind = Current.packetKind(packet.id);
        if (self.syncing and kind == .play_status) {
            if ((try typed(try decode(packet.bytes), .play_status)).status == .playerspawn) self.target_spawned = true;
        }
        if (kind == .transfer and self.redirects(ends, packet.bytes)) continue;
        // A backend shutting down, or sending the player on, doesn't take them with it before the move is decided
        if (kind == .disconnect and (self.moving or (self.redirect != null and self.inGame()))) {
            session_log.debug("Holding back the old backend's kick of {s} while they move", .{self.displayName()});
            if (self.held_kick == null) self.held_kick = try self.gpa.dupe(u8, packet.bytes);
            continue;
        }
        if (registries.isRegistry(kind)) {
            if (self.transferred) {
                try self.checkRegistry(packet.bytes);
                continue;
            }
            if (self.player.state != .in_game) {
                const decoded = try decode(packet.bytes);
                try self.initial_registries.record(decoded);
                if (decoded.value == .typed and decoded.value.typed == .start_game) {
                    const start = decoded.value.typed.start_game;
                    self.client_ids = .{ .runtime = start.runtime_id, .unique = start.entity_id };
                    self.backend_ids = self.client_ids;
                    self.client_state.own_runtime_id = start.runtime_id;
                    self.client_dimension = start.settings.spawn_settings.dimension;
                }
            }
        }
        // Held packets go through `deliver` later, which adds the plugin commands then
        if (self.hold) |hold| if (kind != .disconnect) {
            try hold.push(self.gpa, packet.bytes);
            continue;
        };
        if (self.player.state == .resource_packs) try self.capturePacks(kind, packet.bytes);
        var bytes = packet.bytes;
        if (kind == .available_commands) if (self.pluginCommands()) |plugins| {
            bytes = self.advertise(arena.allocator(), plugins, bytes) orelse bytes;
        };
        const sent = try batch.add(packet.id, bytes) orelse continue;
        if (sent.ptr != packet.bytes.ptr) intact = false;
        if (kind == .start_game) start_game = true;
        if (kind == .disconnect) kicked = true;
    }
    try batch.finish(frame, total, intact);
    if (kicked) self.player.beginClose() else if (start_game) try self.advance(.spawn_ready);
}

// A Transfer to a listed backend moves the player inside the proxy. Anywhere else would hand a server the
// player doesn't know about a fresh Microsoft-signed login, so it's dropped unless allowed.
fn redirects(self: *Managed, ends: Ends, packet: []const u8) bool {
    const envelope = decode(packet) catch null;
    const transfer = (if (envelope) |value| typed(value, .transfer) catch null else null) orelse {
        ends.stats.bump(.redirects_blocked, 1);
        session_log.debug("Dropped a malformed Transfer for {s}", .{self.displayName()});
        return true;
    };
    if (findBackend(self.shared.backends, transfer.server_address, transfer.server_port)) |id| {
        if (self.redirect == null) self.redirect = id;
        return true;
    }
    if (self.shared.external_transfers) return false;
    ends.stats.bump(.redirects_blocked, 1);
    const format = "Dropped a backend's transfer of {s} to {s}:{d}, which isn't a [[backend]] ([transfer] external = true allows it)";
    const args = .{ self.displayName(), transfer.server_address, transfer.server_port };
    // A backend retrying would flood the log
    if (self.redirect_warned) session_log.debug(format, args) else session_log.warn(format, args);
    self.redirect_warned = true;
    return true;
}

pub fn releaseKick(self: *Managed, ends: Ends) !void {
    const kick = self.held_kick orelse return;
    defer self.dropKick();
    try self.sendToPlayer(ends, &.{kick});
    self.player.beginClose();
}

pub fn dropKick(self: *Managed) void {
    if (self.held_kick) |kick| self.gpa.free(kick);
    self.held_kick = null;
}

fn findBackend(backends: []const Backend, host: []const u8, port: u16) ?Backend.Id {
    const address = std.Io.net.IpAddress.parse(host, port) catch null;
    var named: ?Backend.Id = null;
    for (backends, 0..) |*backend, i| {
        if (backend.address.matches(host, address, port)) return .of(i);
        if (std.mem.eql(u8, backend.name(), host)) named = .of(i);
    }
    return named;
}

test "backend hostname transfers match the configured host and port" {
    const backends = [_]Backend{
        try .initAddress("factions", try .parse("factions.tunnel:19133")),
        try .init("lobby", .{ .ip4 = .loopback(19134) }),
    };
    try std.testing.expectEqual(Backend.Id.of(0), findBackend(&backends, "FACTIONS.TUNNEL", 19133).?);
    try std.testing.expectEqual(Backend.Id.of(0), findBackend(&backends, "factions", 0).?);
    try std.testing.expectEqual(Backend.Id.of(1), findBackend(&backends, "127.0.0.1", 19134).?);
    try std.testing.expectEqual(null, findBackend(&backends, "factions.tunnel", 19134));

    const colliding = [_]Backend{
        try .init("factions.tunnel", .{ .ip4 = .loopback(19134) }),
        backends[0],
    };
    try std.testing.expectEqual(Backend.Id.of(1), findBackend(&colliding, "factions.tunnel", 19133).?);
    try std.testing.expectEqual(Backend.Id.of(0), findBackend(&colliding, "factions.tunnel", 0).?);
}

fn displayName(self: *const Managed) []const u8 {
    return if (self.identity) |identity| identity.display_name else "a player";
}

fn checkRegistry(self: *Managed, packet: []const u8) !void {
    var late: registries.Fingerprint = .{};
    try late.record(try decode(packet));
    for (std.enums.values(registries.Kind)) |kind| {
        const value = late.get(kind) orelse continue;
        if (value != self.initial_registries.get(kind)) return error.IncompatibleRegistry;
    }
}

fn capturePacks(self: *Managed, kind: ?protocol.PacketKind, packet: []const u8) !void {
    switch (kind orelse return) {
        .resource_packs_info => self.initial_packs.info = try packs.infoHash(try typed(try decode(packet), .resource_packs_info)),
        .resource_pack_stack => self.initial_packs.stack = try packs.stackHash(try typed(try decode(packet), .resource_pack_stack)),
        else => {},
    }
}

fn advance(self: *Managed, state: bedwire.State) !void {
    if (self.upstream.phase != .ready) return error.UnexpectedPacket;
    try self.player.advance(state);
    try self.upstream.session.advance(state);
}

fn sendToPlayer(self: *Managed, ends: Ends, packets: []const []const u8) !void {
    if (self.adapter == null) return send(&self.player, ends.player, ends.stats, .bytes_to_player, packets);
    const side = &self.shared.adapted[@backingInt(abi.Direction.from_backend)];
    defer side.reset();
    for (packets) |packet| try self.translate(ends, .from_backend, Packets.packetId(packet) orelse return error.MalformedBatch, packet);
    if (side.forward.items.len != 0) try send(&self.player, ends.player, ends.stats, .bytes_to_player, side.forward.items);
    // What the adapter answers for the client goes to the backend as it is, like an injected packet
    if (side.back.items.len == 0 or self.upstream.phase != .ready or self.held_kick != null) return;
    const backend = ends.backend orelse return;
    var next_state: ?bedwire.State = null;
    for (side.back.items) |packet| {
        const id = Packets.packetId(packet) orelse return error.MalformedBatch;
        if (!admits(self.upstream.session.state, .client, id)) return error.UntranslatablePacket;
        if (try self.sentToBackend(Current.packetKind(id), packet)) |state| next_state = state;
    }
    try send(&self.upstream.session, backend, ends.stats, .bytes_to_backend, side.back.items);
    if (next_state) |state| try self.advance(state);
}

pub fn send(session: anytype, sink: anytype, stats: *Stats, comptime counter: std.meta.FieldEnum(Stats), packets: []const []const u8) !void {
    var rest = packets;
    var chunk = @min(packets.len, limits.max_packets_per_batch);
    while (rest.len != 0) {
        const count = @min(chunk, rest.len);
        const span = trace.zone(@src(), "bedwire encode");
        defer span.end();
        const frame = session.encode(rest[0..count]) catch |err| {
            if (count > 1 and (err == error.NoSpaceLeft or err == error.LimitExceeded)) {
                chunk = count / 2;
                continue;
            }
            return err;
        };
        defer frame.release();
        sink.send(frame.bytes) catch |err| {
            session.close();
            return err;
        };
        stats.bump(counter, frame.bytes.len);
        stats.bump(messages(counter), 1);
        rest = rest[count..];
    }
}

test "expanded adapter output splits at the batch byte limit without duplicating packets" {
    const Receiver = struct {
        next: u8 = 1,

        fn send(self: *@This(), frame: []const u8) !void {
            try std.testing.expectEqual(603, frame.len);
            try std.testing.expectEqual(self.next, frame[frame.len - 1]);
            self.next += 1;
        }
    };
    var pool: bedwire.BufferPool = try .init(std.testing.allocator, .{
        .max_frame_bytes = 1024,
        .max_batch_bytes = 1024,
        .max_packet_bytes = 1024,
    }, .{ .rx_slots = 1, .tx_slots = 1 });
    defer pool.deinit();
    var session: bedwire.Session = try .init(.server, .{ .pool = &pool, .policy = session_policy });
    defer session.deinit();
    session.state = .in_game;
    var packets: [2][601]u8 = @splat(@splat(0));
    for (&packets, 1..) |*packet, i| {
        @memcpy(packet[0..2], "\xfc\x07"); // Unknown packet 1020
        packet[600] = @intCast(i);
    }
    var receiver: Receiver = .{};
    var stats: Stats = .{};
    try send(&session, &receiver, &stats, .bytes_to_player, &.{ &packets[0], &packets[1] });
    try std.testing.expectEqual(2, stats.messages_to_player);
}

fn messages(comptime bytes: std.meta.FieldEnum(Stats)) std.meta.FieldEnum(Stats) {
    return if (bytes == .bytes_to_backend) .messages_to_backend else .messages_to_player;
}

pub fn encodeTyped(buffer: []u8, packet: protocol.typed.Packet) ![]const u8 {
    var writer = protocol.Writer.init(buffer);
    try protocol.typed.encode(&writer, .{ .header = .{ .packet_id = Current.packetId(protocol.typed.packetKind(packet)).? }, .packet = packet });
    return writer.written();
}

pub fn typed(envelope: protocol.BorrowedEnvelope, comptime kind: protocol.PacketKind) !@FieldType(protocol.typed.Packet, @tagName(kind)) {
    if (envelope.value != .typed or envelope.value.typed != kind) return error.InvalidProfile;
    return @field(envelope.value.typed, @tagName(kind));
}

// Bedwire has already verified this against the player's key
fn clientData(gpa: std.mem.Allocator, login: @FieldType(protocol.typed.Packet, "login")) ![]u8 {
    const request = try bedwire.auth.decodeConnectionRequest(login.connection_request, limits);
    var parts = std.mem.splitScalar(u8, request.client_data, '.');
    _ = parts.first();
    const encoded = parts.next() orelse return error.InvalidClaims;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return error.InvalidClaims;
    if (size > limits.max_jwt_payload_bytes) return error.LimitExceeded;
    const json = try gpa.alloc(u8, size);
    errdefer gpa.free(json);
    decoder.decode(json, encoded) catch return error.InvalidClaims;
    try checkClientData(gpa, json);
    return json;
}

// The proxy key signs ClientData as is, so it must never also read as a chain link or a transport proof
const reserved_claims = [_][]const u8{ "identityPublicKey", "extraData", "certificateAuthority", "fingerprint", "cpk" };

pub fn checkClientData(gpa: std.mem.Allocator, json: []const u8) !void {
    var parsed = try bedwire.auth.jwt.parseJson(gpa, json, limits);
    defer parsed.deinit();
    for (reserved_claims) |claim| if (parsed.value.object.contains(claim)) return error.InvalidClaims;
}

test "client data that could pass for another signed claim is refused" {
    const gpa = std.testing.allocator;
    try checkClientData(gpa, "{\"DeviceId\":\"x\",\"SkinData\":\"\",\"ClientRandomId\":1}");
    try std.testing.expectError(error.InvalidClaims, checkClientData(gpa, "{\"fingerprint\":[{\"algorithm\":\"sha-256\",\"digest\":\"AA\"}]}"));
    try std.testing.expectError(error.InvalidClaims, checkClientData(gpa, "{\"identityPublicKey\":\"k\",\"extraData\":{\"XUID\":\"1\"}}"));
    try std.testing.expectError(error.InvalidClaims, checkClientData(gpa, "{\"DeviceId\":\"x\",\"extraData\":{}}"));
    try std.testing.expectError(error.InvalidJson, checkClientData(gpa, "[1]"));
    try std.testing.expectError(error.InvalidJson, checkClientData(gpa, "\"text\""));
}

test "failed managed batches release replacement storage before the next player" {
    const Replace = struct {
        var calls: usize = 0;

        fn init(host: *const abi.Host, plugin: *abi.Plugin) callconv(.c) abi.Status {
            plugin.name = .of("batch-cleanup");
            plugin.plugin_version = .of("1");
            plugin.capabilities.packets = true;
            return host.subscribe_packet(host.context, .from_backend, 1020, .in_game, .{}, replace, null);
        }

        fn replace(_: ?*anyopaque, packet: *abi.Packet) callconv(.c) abi.PacketAction {
            calls += 1;
            const out = packet.replacement.?[0..packet.replacement_capacity];
            @memset(out, 'x');
            const header = packet.bytes.slice();
            @memcpy(out[0..header.len], header);
            packet.replacement_len = out.len;
            return .replace;
        }
    };
    const gpa = std.testing.allocator;
    var plugins: Plugins = try .init(gpa, &.{}, .{});
    defer plugins.deinit();
    try plugins.add(Replace.init, null);
    var storage: [16][]const u8 = undefined;
    var shared: Shared = .{ .pool = undefined, .key = undefined, .keys = undefined, .batch = &storage, .translated = .init(gpa), .adapted = @splat(.{ .arena = .init(gpa) }), .hooks = .{ .plugins = &plugins, .worker = 0 } };
    defer shared.translated.deinit();
    defer gpa.free(shared.scratch);
    var managed: Managed = .{ .gpa = gpa, .shared = &shared, .player = undefined, .upstream = undefined, .early = .init(0, 0, null) };
    managed.player.state = .in_game;
    var header_buffer: [4]u8 = undefined;
    var writer = protocol.Writer.init(&header_buffer);
    try writer.writeVarU32(1020);
    try std.testing.expect(Current.packetKind(1020) == null);
    var packets: [9][]const u8 = @splat(writer.written());
    var malformed: [4]u8 = undefined;
    writer = protocol.Writer.init(&malformed);
    try writer.writeVarU32(Current.packetId(.change_dimension).?);
    packets[8] = writer.written();
    var stats: Stats = .{};
    var session: Peer = undefined;
    const ends: Ends = .{ .io = std.testing.io, .stats = &stats, .player = &session, .backend = null };
    Replace.calls = 0;
    for (0..3) |_| {
        try std.testing.expectError(error.EndOfStream, managed.deliver(ends, &packets));
        try std.testing.expectEqual(@as(usize, 0), shared.translated.queryCapacity());
    }
    try std.testing.expectEqual(@as(usize, 24), Replace.calls);
}

test "managed batches free storage when arena retention allocation fails" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .resize_fail_index = 0 });
    var shared: Shared = undefined;
    shared.translated = .init(failing.allocator());
    defer shared.translated.deinit();
    _ = try shared.translated.allocator().alloc(u8, 512 * 1024);
    failing.fail_index = failing.alloc_index;
    var managed: Managed = .{ .gpa = failing.allocator(), .shared = &shared, .player = undefined, .upstream = undefined, .early = .init(0, 0, null) };
    var batch: Batch = .{ .managed = &managed, .ends = undefined, .to_player = true };
    try batch.flush();
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), shared.translated.queryCapacity());
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "a backend whose kick is held back is neither read nor sent to" {
    const gpa = std.testing.allocator;
    var storage: [1][]const u8 = .{"dropped"};
    var shared: Shared = .{ .pool = undefined, .key = undefined, .keys = undefined, .batch = &storage, .translated = .init(gpa), .adapted = @splat(.{ .arena = .init(gpa) }) };
    defer shared.translated.deinit();
    // Touching either session would fault, so getting through shows neither was used
    var managed: Managed = .{ .gpa = gpa, .shared = &shared, .player = undefined, .upstream = undefined, .early = .init(0, 0, null) };
    var kick = [_]u8{5};
    managed.held_kick = &kick;
    var stats: Stats = .{};
    var peer: Peer = undefined;
    const ends: Ends = .{ .io = std.testing.io, .stats = &stats, .player = &peer, .backend = &peer };
    try managed.fromBackend(ends, "not a frame");
    try std.testing.expectEqual(@as(u64, 0), stats.managed_decoded_batches);
    var batch: Batch = .{ .managed = &managed, .ends = ends, .to_player = false, .count = 1 };
    try batch.flush();
    try std.testing.expectEqual(@as(usize, 0), batch.count);
    try std.testing.expectEqual(@as(u64, 0), stats.bytes_to_backend);
}

test "player milestones and container tracking use the delivered packet" {
    var managed: Managed = .{ .gpa = std.testing.allocator, .shared = undefined, .player = undefined, .upstream = undefined, .early = .init(0, 0, null) };
    managed.player.state = .resource_packs;
    var buffer: [32]u8 = undefined;
    const downloading = try encodeTyped(&buffer, .{ .resource_pack_client_response = .{ .response = .{ .downloading_finished = "" } } });
    try std.testing.expectEqual(@as(?bedwire.State, null), try managed.sentToBackend(.resource_pack_client_response, downloading));
    const finished = try encodeTyped(&buffer, .{ .resource_pack_client_response = .{ .response = .{ .resource_pack_stack_finished = "" } } });
    try std.testing.expectEqual(@as(?bedwire.State, .waiting_for_start_game), try managed.sentToBackend(.resource_pack_client_response, finished));
    try std.testing.expectError(error.EndOfStream, managed.sentToBackend(.resource_pack_client_response, finished[0..1]));

    const spawned = try encodeTyped(&buffer, .{ .set_local_player_as_initialised = .{ .player_id = 1 } });
    try std.testing.expectEqual(@as(?bedwire.State, null), try managed.sentToBackend(.set_local_player_as_initialised, spawned));
    managed.player.state = .spawn_ready;
    try std.testing.expectEqual(@as(?bedwire.State, .in_game), try managed.sentToBackend(.set_local_player_as_initialised, spawned));
    managed.client_state.container = .{ .id = 1, .kind = 0 };
    const closed = try encodeTyped(&buffer, .{ .container_close = .{ .container_id = 1, .container_type = 0, .server_initiated_close = false } });
    try std.testing.expectEqual(@as(?bedwire.State, null), try managed.sentToBackend(.container_close, closed));
    try std.testing.expectEqual(null, managed.client_state.container);
}

test "entity tracking alone keeps player batches on the opaque relay" {
    var plugins: Plugins = try .init(std.testing.allocator, &.{}, .{});
    defer plugins.deinit();
    var shared: Shared = undefined;
    shared.transfers = false;
    shared.player_packets_per_second = 0;
    shared.external_transfers = false;
    shared.hooks = .{ .plugins = &plugins, .worker = 0 };
    var managed: Managed = .{ .gpa = std.testing.allocator, .shared = &shared, .player = undefined, .upstream = undefined, .early = .init(0, 0, null) };
    managed.player.state = .in_game;
    managed.upstream.phase = .ready;
    // Backend Transfer packets have to be checked
    try std.testing.expect(managed.relayable(.from_player) and !managed.relayable(.from_backend));
    shared.external_transfers = true;
    try std.testing.expect(managed.relayable(.from_player) and managed.relayable(.from_backend));
    plugins.tracking = .{ .entities = true };
    try std.testing.expect(managed.relayable(.from_player) and !managed.relayable(.from_backend));
    plugins.tracking = .{ .player = true };
    try std.testing.expect(!managed.relayable(.from_player) and !managed.relayable(.from_backend));
}

test "typed plugin fields respect session phase and packet direction" {
    var managed: Managed = .{ .gpa = std.testing.allocator, .shared = undefined, .player = undefined, .upstream = undefined, .early = .init(0, 0, null) };
    var validated: ?protocol.BorrowedEnvelope = null;
    var checker: Checker = .{ .managed = &managed, .to_player = false, .validated = &validated };
    managed.player.state = .resource_packs;
    try std.testing.expect(!checker.permits(.text));
    managed.player.state = .spawn_ready;
    try std.testing.expect(checker.permits(.text) and checker.permits(.chunk_radius));
    checker.to_player = true;
    try std.testing.expect(checker.permits(.text) and !checker.permits(.chunk_radius));
    managed.player.state = .in_game;
    try std.testing.expect(checker.permits(.chunk_radius));
    managed.player.state = .disconnected;
    try std.testing.expect(!checker.permits(.text));
}

test "sessions hold packets to the side the protocol lets send them" {
    const text = Current.packetId(.text).?;
    const chunk = Current.packetId(.level_chunk).?;
    const drag = Current.packetId(.serverbound_cursor_item_drag).?;
    const seat = Current.packetId(.set_passenger_of_block).?;
    try std.testing.expect(directions.permits(.client, text) and directions.permits(.server, text));
    try std.testing.expect(directions.permits(.server, chunk) and !directions.permits(.client, chunk));
    try std.testing.expect(directions.permits(.client, drag) and !directions.permits(.server, drag));
    try std.testing.expect(directions.permits(.server, seat) and !directions.permits(.client, seat));
    try std.testing.expect(directions.permits(.client, 1020) and directions.permits(.server, 1020));
    try std.testing.expect(admits(.in_game, .client, text) and !admits(.in_game, .client, chunk));
    try std.testing.expect(!admits(.resource_packs, .client, text));
}

test "a modern client settles handoff steps by screen id, once each" {
    var managed: Managed = .{ .gpa = std.testing.allocator, .shared = undefined, .player = undefined, .upstream = undefined, .early = .init(0, 0, null) };
    managed.startSync(2, Handoff.overworld);
    managed.handoff_pending_id = managed.nextLoadingId();
    managed.handoff_via_pending = true;
    const via = managed.handoff_pending_id.?;

    // Opening the via's screen proves the client saw the detour
    try std.testing.expect(managed.consumeAck(.{ .start = via }));
    try std.testing.expectEqual(@as(u32, 1), managed.dimension_acks);
    try std.testing.expectEqual(@as(?u32, null), managed.handoff_pending_id);

    // The next step's change goes out, and closing its screen finishes the handoff
    managed.handoff_pending_id = managed.nextLoadingId();
    const target = managed.handoff_pending_id.?;
    try std.testing.expect(managed.consumeAck(.{ .screen = target }));
    try std.testing.expectEqual(@as(u32, 2), managed.dimension_acks);
    try std.testing.expectEqual(@as(u8, 0), managed.handoff_acks);

    // Duplicates of either step die here, and so does the legacy twin of a screen answer
    try std.testing.expect(managed.consumeAck(.{ .screen = via }));
    try std.testing.expect(managed.consumeAck(.{ .screen = target }));
    try std.testing.expect(managed.consumeAck(.legacy));
    try std.testing.expectEqual(@as(u32, 2), managed.dimension_acks);

    // Once the switch is over, a late answer to our own screen must not reach the target
    managed.syncing = false;
    managed.ack_by_screen = false;
    try std.testing.expect(managed.consumeAck(.{ .screen = target }));
    try std.testing.expect(managed.consumeAck(.{ .start = via }));
    try std.testing.expectEqual(@as(u32, 2), managed.dimension_acks);
}

test "a duplicate legacy ack can't settle a step whose change isn't out yet" {
    var managed: Managed = .{ .gpa = std.testing.allocator, .shared = undefined, .player = undefined, .upstream = undefined, .early = .init(0, 0, null) };
    managed.startSync(2, Handoff.overworld);
    managed.handoff_pending_id = managed.nextLoadingId();
    managed.handoff_via_pending = true;

    try std.testing.expect(managed.consumeAck(.legacy)); // settles the via step
    try std.testing.expectEqual(@as(u32, 1), managed.dimension_acks);

    // The target's change hasn't been queued: the duplicate is dropped without advancing a step
    try std.testing.expect(managed.consumeAck(.legacy));
    try std.testing.expectEqual(@as(u32, 1), managed.dimension_acks);
    try std.testing.expectEqual(@as(u8, 1), managed.handoff_acks);

    // Once it is out, the answer to it settles it, and a trailing duplicate waits unless the target sent its own change
    managed.handoff_pending_id = managed.nextLoadingId();
    try std.testing.expect(managed.consumeAck(.legacy));
    try std.testing.expectEqual(@as(u32, 2), managed.dimension_acks);
    try std.testing.expect(managed.consumeAck(.legacy));
    managed.unacked_legacy = 1;
    try std.testing.expect(!managed.consumeAck(.legacy));
}

test "a forced silent step turns away the answers that arrive late" {
    var managed: Managed = .{ .gpa = std.testing.allocator, .shared = undefined, .player = undefined, .upstream = undefined, .early = .init(0, 0, null) };
    managed.startSync(1, Handoff.overworld);
    managed.handoff_pending_id = managed.nextLoadingId();
    const id = managed.handoff_pending_id.?;

    try std.testing.expect(managed.forceHandoffAck());
    try std.testing.expectEqual(@as(u32, 1), managed.dimension_acks);
    // Neither the legacy nor the screen answer that shows up afterwards counts a second time
    try std.testing.expect(managed.consumeAck(.legacy));
    managed.syncing = false;
    try std.testing.expect(managed.consumeAck(.{ .screen = id }));
    try std.testing.expectEqual(@as(u32, 1), managed.dimension_acks);
}

test "backend acks keep every outstanding id and survive mixed clients" {
    var managed: Managed = .{ .gpa = std.testing.allocator, .shared = undefined, .player = undefined, .upstream = undefined, .early = .init(0, 0, null) };
    managed.addBackendId(11);
    managed.addBackendId(12);
    try std.testing.expectEqual(@as(u32, 2), managed.unacked());
    try std.testing.expect(managed.dropBackendId(11));
    try std.testing.expect(managed.dropBackendId(12));
    try std.testing.expectEqual(@as(u32, 0), managed.unacked());

    // A set that overflows forgets its oldest rather than losing count of the newest
    managed.addBackendId(1);
    managed.addBackendId(2);
    managed.addBackendId(3);
    managed.addBackendId(4);
    try std.testing.expectEqual(@as(u32, 3), managed.unacked());
    try std.testing.expect(!managed.dropBackendId(1));
    try std.testing.expect(managed.dropBackendId(4));
    try std.testing.expect(managed.dropBackendId(2));
    try std.testing.expect(managed.dropBackendId(3));

    // A close of the backend's own id still reaches the backend; its legacy twin can't underflow
    managed.addBackendId(21);
    try std.testing.expect(!managed.consumeAck(.{ .screen = 21 }));
    try std.testing.expectEqual(@as(u32, 0), managed.unacked());
    try std.testing.expect(!managed.consumeAck(.legacy));
    try std.testing.expectEqual(@as(u32, 0), managed.unacked());

    // Legacy answers count against legacy (id-less) changes only
    managed.unacked_legacy = 1;
    try std.testing.expect(!managed.consumeAck(.legacy));
    try std.testing.expectEqual(@as(u32, 0), managed.unacked_legacy);
    try std.testing.expect(!managed.consumeAck(.legacy));
    try std.testing.expectEqual(@as(u32, 0), managed.unacked_legacy);
}

test "handoff loading ids stay and wrap inside the reserved band" {
    var managed: Managed = .{ .gpa = std.testing.allocator, .shared = undefined, .player = undefined, .upstream = undefined, .early = .init(0, 0, null) };
    try std.testing.expectEqual(@as(u32, Handoff.proxy_id_base + 1), managed.nextLoadingId());
    managed.loading_ids = std.math.maxInt(u32);
    const id = managed.nextLoadingId();
    try std.testing.expectEqual(@as(u32, Handoff.proxy_id_base + 1), id);
    try std.testing.expect(Handoff.allocated(id));
}

test "repeated transfers reuse the ack machine" {
    var managed: Managed = .{ .gpa = std.testing.allocator, .shared = undefined, .player = undefined, .upstream = undefined, .early = .init(0, 0, null) };
    for (0..3) |round| {
        managed.startSync(2, if (round % 2 == 0) Handoff.nether else Handoff.overworld);
        managed.handoff_pending_id = managed.nextLoadingId();
        managed.handoff_via_pending = true;
        try std.testing.expect(managed.consumeAck(.{ .start = managed.handoff_pending_id.? }));
        managed.handoff_pending_id = managed.nextLoadingId();
        const target = managed.handoff_pending_id.?;
        try std.testing.expect(managed.consumeAck(.{ .screen = target }));
        try std.testing.expectEqual(@as(u32, 2), managed.dimension_acks);
        try std.testing.expectEqual(@as(u8, 0), managed.handoff_acks);
        managed.syncing = false;
        // A late duplicate of this round's screen must not touch the target; the next round's
        // startSync resets the machine either way
        try std.testing.expect(managed.consumeAck(.{ .screen = target }));
    }
    try std.testing.expectEqual(@as(u32, 2), managed.dimension_acks);
}
