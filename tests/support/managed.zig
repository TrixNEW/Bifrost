const std = @import("std");
const bedwire = @import("bedwire");
const bifrost = @import("bifrost");
const fixtures = @import("fixtures.zig");
const net = @import("net.zig");
const sample = @import("sample.zig");

const protocol = @import("bedrock_protocol");
const Current = protocol.Current;
pub const Ecdsa = bedwire.crypto.spki.Ecdsa;
const IpAddress = std.Io.net.IpAddress;
const gpa = std.testing.allocator;

pub const limits: bedwire.Limits = .{
    .max_frame_bytes = 256 * 1024,
    .max_batch_bytes = 1024 * 1024,
    .max_packet_bytes = 256 * 1024,
};
// Unknown id, so Bedwire relays it without decoding
pub const game_packet_id: u10 = 1020;

pub fn proxyKey(seed: u8) !Ecdsa.KeyPair {
    return Ecdsa.KeyPair.generateDeterministic(@splat(seed));
}

pub fn keySet() !bifrost.Keys {
    return .parse(gpa, std.testing.io, sample.jwks_json);
}

pub const rawPacket = sample.rawPacket;
pub const typedPacket = sample.typedPacket;

pub fn config(backends: []const IpAddress) !bifrost.Config {
    var result = try fixtures.config(backends);
    result.session_mode = .managed;
    return result;
}

fn sendFrame(session: anytype, client: *net.Server.Client, packets: []const []const u8) !void {
    const frame = try session.encode(packets);
    defer frame.release();
    try client.send(frame.bytes);
}

// Nothing expensive happens in a RakNet handshake, so one that got lost shows quickly
const raknet_dial_ms = 2_000;

pub const Player = struct {
    io: std.Io,
    connection: *net.Connection,
    pool: *bedwire.BufferPool,
    session: bedwire.Session,
    key: Ecdsa.KeyPair,
    transport: net.Transport = .nethernet,
    timeout_ms: i64 = 5_000,
    game_packets: std.ArrayList([]u8) = .empty,
    kinds: std.ArrayList(protocol.PacketKind) = .empty,
    changes: std.ArrayList(protocol.packets.change_dimension.Packet) = .empty,
    actor_packets: std.ArrayList([]u8) = .empty,
    commands: ?[]u8 = null,
    hold_acks: bool = false,
    held_acks: usize = 0,
    // modern clients answer an id'd change by opening (and, if close_screens, closing) its screen
    modern_acks: bool = false,
    close_screens: bool = true,
    // like a real client, only close a screen once the spawn says the new world loaded
    close_on_spawn: bool = false,
    open_screens: std.ArrayList(u32) = .empty,
    runtime_id: u64 = 0,

    pub fn connect(io: std.Io, address: IpAddress, seed: u8) !*Player {
        return connectWithLimits(io, address, seed, limits);
    }

    pub fn connectWithLimits(io: std.Io, address: IpAddress, seed: u16, player_limits: bedwire.Limits) !*Player {
        return connectOver(.nethernet, io, address, seed, player_limits);
    }

    pub fn connectOver(transport: net.Transport, io: std.Io, address: IpAddress, seed: u16, player_limits: bedwire.Limits) !*Player {
        const self = try gpa.create(Player);
        errdefer gpa.destroy(self);
        const pool = try gpa.create(bedwire.BufferPool);
        errdefer gpa.destroy(pool);
        pool.* = try .init(gpa, player_limits, .conservative());
        errdefer pool.deinit();
        const key = if (seed <= 255) try proxyKey(@intCast(seed)) else blk: {
            var bytes: [Ecdsa.KeyPair.seed_length]u8 = @splat(0);
            std.mem.writeInt(u16, bytes[0..2], seed, .big);
            break :blk try Ecdsa.KeyPair.generateDeterministic(bytes);
        };
        self.* = .{
            .io = io,
            .connection = switch (transport) {
                .nethernet => try fixtures.dialAs(io, address, key),
                .raknet => try net.dialRakNet(gpa, io, address, raknet_dial_ms),
            },
            .transport = transport,
            .pool = pool,
            .session = try .init(.client, .{ .pool = pool, .policy = bifrost.Managed.sessionPolicy(if (transport == .raknet) .bedrock else .transport), .protocol_version = Current.protocol_number }),
            .key = key,
        };
        return self;
    }

    pub fn destroy(self: *Player) void {
        self.session.deinit();
        self.connection.destroy();
        self.pool.deinit();
        gpa.destroy(self.pool);
        for (self.game_packets.items) |packet| gpa.free(packet);
        self.game_packets.deinit(gpa);
        self.kinds.deinit(gpa);
        self.changes.deinit(gpa);
        self.open_screens.deinit(gpa);
        for (self.actor_packets.items) |packet| gpa.free(packet);
        self.actor_packets.deinit(gpa);
        if (self.commands) |packet| gpa.free(packet);
        gpa.destroy(self);
    }

    pub fn login(self: *Player, name: []const u8, xuid: []const u8) !void {
        try self.settings(@intCast(Current.protocol_number));
        try self.sendLogin(name, xuid, self.key);
        if (self.transport == .raknet) try self.encrypt(self.key);
        try self.awaitLoginStatus();
    }

    /// Answers the proxy's encryption handshake with the key the Login named, or with one that can't be right.
    pub fn encrypt(self: *Player, key: Ecdsa.KeyPair) !void {
        {
            var packets = try self.receive();
            defer packets.deinit();
            const packet = packets.next() orelse return error.NoPacket;
            if (packet.kind != .server_to_client_handshake) return error.UnexpectedPacket;
            try self.session.acceptServerHandshakePacket(gpa, packet, key.secret_key);
        }
        var buffer: [8]u8 = undefined;
        try self.send(&.{try typedPacket(&buffer, .{ .client_to_server_handshake = .{} })});
        try self.session.advance(.resource_packs);
    }

    pub fn settings(self: *Player, version: i32) !void {
        var buffer: [64]u8 = undefined;
        try self.send(&.{try typedPacket(&buffer, .{ .request_network_settings = .{ .client_network_version = version } })});
        var packets = try self.receive();
        defer packets.deinit();
        try self.session.negotiateFromSettings(packets.next() orelse return error.NoPacket);
    }

    pub fn refusedSettings(self: *Player, version: i32) !protocol.packets.play_status.PlayStatusType {
        var buffer: [64]u8 = undefined;
        try self.send(&.{try typedPacket(&buffer, .{ .request_network_settings = .{ .client_network_version = version } })});
        var packets = try self.receive();
        defer packets.deinit();
        const packet = packets.next() orelse return error.NoPacket;
        return (try Current.decodeBorrowed(packet.bytes, .{})).value.typed.play_status.status;
    }

    pub fn sendLogin(self: *Player, name: []const u8, xuid: []const u8, client_data_signer: Ecdsa.KeyPair) !void {
        const request = try self.loginRequest(gpa, name, xuid, client_data_signer);
        defer gpa.free(request);
        try self.sendLoginRequest(request);
    }

    // Signing ClientData with another key forges it
    pub fn loginRequest(self: *Player, allocator: std.mem.Allocator, name: []const u8, xuid: []const u8, client_data_signer: Ecdsa.KeyPair) ![]u8 {
        return sample.request(allocator, self.key, client_data_signer, name, xuid, std.Io.Clock.real.now(self.io).toSeconds());
    }

    pub fn sendLoginRequest(self: *Player, request: []const u8) !void {
        const storage = try gpa.alloc(u8, request.len + 32);
        defer gpa.free(storage);
        try self.send(&.{try bedwire.auth.login.encodeLoginPacket(Current.protocol_number, storage, request, limits)});
    }

    // Only the backend sends this, so the proxy logged in upstream too
    pub fn awaitLoginStatus(self: *Player) !void {
        var packets = try self.receive();
        defer packets.deinit();
        const packet = packets.next() orelse return error.NoPacket;
        if (packet.kind != .play_status) return error.UnexpectedPacket;
        const status = (try protocol.Current.decodeBorrowed(packet.bytes, .{})).value.typed.play_status.status;
        if (status != .loginsuccess) return error.LoginRefused;
    }

    pub fn spawn(self: *Player) !void {
        var buffer: [64]u8 = undefined;
        try self.send(&.{try typedPacket(&buffer, .{ .resource_pack_client_response = .{ .response = .{ .resource_pack_stack_finished = "resourcepackstackfinished" } } })});
        try self.session.advance(.waiting_for_start_game);
        self.runtime_id = blk: {
            var packets = try self.receive();
            defer packets.deinit();
            const start = packets.next() orelse return error.NoPacket;
            if (start.kind != .start_game) return error.UnexpectedPacket;
            break :blk (try protocol.Current.decodeBorrowed(start.bytes, .{})).value.typed.start_game.runtime_id;
        };
        try self.session.advance(.spawn_ready);
        try self.send(&.{try typedPacket(&buffer, .{ .request_chunk_radius = .{ .chunk_radius = 8, .max_chunk_radius = 12 } })});
        while (true) {
            var packets = try self.receive();
            defer packets.deinit();
            const spawned = while (packets.next()) |packet| {
                if (packet.kind == .play_status) break true;
            } else false;
            if (spawned) break;
        }
        try self.send(&.{try typedPacket(&buffer, .{ .set_local_player_as_initialised = .{ .player_id = self.runtime_id } })});
        try self.session.advance(.in_game);
    }

    pub fn send(self: *Player, packets: []const []const u8) !void {
        const frame = try self.session.encode(packets);
        defer frame.release();
        try self.connection.send(frame.bytes, .reliable);
    }

    pub fn receive(self: *Player) !bedwire.Session.Packets {
        const message = (try net.receive(self.connection, self.timeout_ms)) orelse return error.NoMessage;
        return self.session.ingest(message.data);
    }

    pub fn echo(self: *Player, payload: []const u8) !void {
        const buffer = try gpa.alloc(u8, payload.len + 8);
        defer gpa.free(buffer);
        try self.send(&.{try rawPacket(buffer, game_packet_id, payload)});
        const echoed = try gpa.alloc(u8, payload.len + 8);
        defer gpa.free(echoed);
        try std.testing.expectEqualSlices(u8, payload, try self.nextGamePacket(echoed));
    }

    pub fn nextGamePacket(self: *Player, out: []u8) ![]const u8 {
        while (self.game_packets.items.len == 0) try self.pump();
        const payload = self.game_packets.orderedRemove(0);
        defer gpa.free(payload);
        @memcpy(out[0..payload.len], payload);
        return out[0..payload.len];
    }

    // Acks dimension changes like a client
    pub fn pump(self: *Player) !void {
        var acks: usize = 0;
        {
            var packets = try self.receive();
            defer packets.deinit();
            while (packets.next()) |packet| {
                const kind = protocol.registry.packetKind(packet.id) orelse {
                    try self.game_packets.ensureUnusedCapacity(gpa, 1);
                    self.game_packets.appendAssumeCapacity(try gpa.dupe(u8, packet.bytes[2..]));
                    continue;
                };
                try self.kinds.append(gpa, kind);
                if (protocol.actor_refs.packets.contains(kind) or kind == .virtual_container_open or kind == .virtual_container_close) {
                    try self.actor_packets.ensureUnusedCapacity(gpa, 1);
                    self.actor_packets.appendAssumeCapacity(try gpa.dupe(u8, packet.bytes));
                }
                if (kind == .available_commands) {
                    const copy = try gpa.dupe(u8, packet.bytes);
                    if (self.commands) |old| gpa.free(old);
                    self.commands = copy;
                }
                if (kind == .change_dimension) {
                    try self.changes.append(gpa, (try protocol.Current.decodeBorrowed(packet.bytes, .{})).value.typed.change_dimension);
                    acks += 1;
                }
                if (kind == .play_status and self.close_on_spawn and self.open_screens.items.len != 0) {
                    const status = (try protocol.Current.decodeBorrowed(packet.bytes, .{})).value.typed.play_status.status;
                    if (status == .playerspawn) try self.closeScreens();
                }
            }
        }
        if (self.hold_acks) {
            self.held_acks += acks;
        } else try self.ack(acks);
    }

    pub fn releaseAcks(self: *Player) !void {
        self.hold_acks = false;
        try self.ack(self.held_acks);
        self.held_acks = 0;
    }

    fn ack(self: *Player, count: usize) !void {
        var buffer: [64]u8 = undefined;
        for (self.changes.items[self.changes.items.len - count ..]) |change| {
            const id = if (self.modern_acks) change.loading_screen_id else null;
            if (id) |screen| {
                try self.send(&.{try typedPacket(&buffer, .{ .server_bound_loading_screen = .{
                    .loading_screen_packet_type = .startloadingscreen,
                    .loading_screen_id = screen,
                } })});
                if (self.close_on_spawn) try self.open_screens.append(gpa, screen) else if (self.close_screens) try self.send(&.{try typedPacket(&buffer, .{ .server_bound_loading_screen = .{
                    .loading_screen_packet_type = .endloadingscreen,
                    .loading_screen_id = screen,
                } })});
            } else try self.send(&.{try typedPacket(&buffer, .{ .player_action = .{
                .player_runtime_id = self.runtime_id,
                .action = .changedimensionack,
                .block_position = .{ .x = 0, .y = 0, .z = 0 },
                .result_pos = .{ .x = 0, .y = 0, .z = 0 },
                .face = 0,
            } })});
        }
    }

    fn closeScreens(self: *Player) !void {
        var buffer: [64]u8 = undefined;
        for (self.open_screens.items) |screen| try self.send(&.{try typedPacket(&buffer, .{ .server_bound_loading_screen = .{
            .loading_screen_packet_type = .endloadingscreen,
            .loading_screen_id = screen,
        } })});
        self.open_screens.clearRetainingCapacity();
    }

    pub fn last(self: *const Player, comptime kind: protocol.PacketKind) !@FieldType(protocol.typed.Packet, @tagName(kind)) {
        var i = self.actor_packets.items.len;
        while (i > 0) {
            i -= 1;
            const envelope = try protocol.typed.decode(self.actor_packets.items[i], .{});
            if (envelope.packet == kind) return @field(envelope.packet, @tagName(kind));
        }
        return error.NotReceived;
    }

    // Has the backend send these packets back, and waits until they arrive
    pub fn relay(self: *Player, packets: []const []const u8) !void {
        var buffer: [8192]u8 = undefined;
        var writer = protocol.Writer.init(&buffer);
        try writer.writeVarU32(game_packet_id);
        try writer.writeRaw("relay");
        for (packets) |packet| {
            try writer.writeRaw(&std.mem.toBytes(std.mem.nativeToLittle(u16, @intCast(packet.len))));
            try writer.writeRaw(packet);
        }
        try self.send(&.{writer.written()});
        var marker: [256]u8 = undefined;
        while (!std.mem.eql(u8, try self.nextGamePacket(&marker), "relayed")) {}
    }

    pub fn received(self: *const Player, kind: protocol.PacketKind) usize {
        return std.mem.count(protocol.PacketKind, self.kinds.items, &.{kind});
    }

    pub fn lastIndex(self: *const Player, kind: protocol.PacketKind) ?usize {
        return std.mem.lastIndexOfScalar(protocol.PacketKind, self.kinds.items, kind);
    }

    pub fn countGamePackets(self: *Player, suffix: []const u8, ms: i64) !usize {
        const saved = self.timeout_ms;
        defer self.timeout_ms = saved;
        self.timeout_ms = 20;
        var count: usize = 0;
        var buffer: [64]u8 = undefined;
        const started = std.Io.Clock.awake.now(self.io);
        while (started.durationTo(std.Io.Clock.awake.now(self.io)).toMilliseconds() < ms) {
            const payload = self.nextGamePacket(&buffer) catch |err| switch (err) {
                error.NoMessage => continue,
                else => return err,
            };
            if (std.mem.endsWith(u8, payload, suffix)) count += 1;
        }
        return count;
    }

    pub fn awaitClosed(self: *Player) !void {
        return net.awaitClosed(self.connection);
    }
};

pub const Backend = struct {
    const Session = bedwire.Session;

    const Connection = struct {
        session: Session,
        carrier: *net.Server.Client,
    };

    pub const Over = enum { nethernet, raknet, raknet_plain };
    pub const torrent_messages = 64;
    pub const pack_chunk_bytes = 64 * 1024;
    pub const Mode = enum { normal, silent_login, kick_login, silent_stack, kick_packs, welcome, flood, chatter, spawn_first, early_start, double_stack, kick_on_sub_chunk };
    pub const scene_entities = 200;

    io: std.Io,
    server: net.Server = undefined,
    over: Over = .nethernet,
    // Signs the encryption handshake over RakNet
    key: Ecdsa.KeyPair,
    pool: *bedwire.BufferPool,
    trusted: Ecdsa.PublicKey,
    task: ?std.Io.Future(void) = null,
    stopping: std.atomic.Value(bool) = .init(false),
    connections: std.ArrayList(*Connection) = .empty,
    logins: std.atomic.Value(u32) = .init(0),
    handshakes: std.atomic.Value(u32) = .init(0),
    echoes: std.atomic.Value(u32) = .init(0),
    admitted: std.atomic.Value(u32) = .init(0),
    chunk_requests: std.atomic.Value(u32) = .init(0),
    script_messages: std.atomic.Value(u32) = .init(0),
    shutdown_notices: std.atomic.Value(u32) = .init(0),
    requested_max_radius: std.atomic.Value(u32) = .init(0),
    requested_radius: std.atomic.Value(i32) = .init(0),
    spawns: std.atomic.Value(u32) = .init(0),
    disconnects: std.atomic.Value(u32) = .init(0),
    sub_chunk_requests: std.atomic.Value(u32) = .init(0),
    loading_acks: std.atomic.Value(u32) = .init(0),
    commands: std.atomic.Value(u32) = .init(0),
    virtual_closes: std.atomic.Value(u32) = .init(0),
    cache_reports: std.atomic.Value(u32) = .init(0),
    cache_supported: std.atomic.Value(bool) = .init(false),
    hold_spawn: std.atomic.Value(bool) = .init(false),
    hold_login: std.atomic.Value(bool) = .init(false),
    held_login: ?*Connection = null,
    drop_all: std.atomic.Value(bool) = .init(false),
    held: ?*Connection = null,
    refuse: bool = false,
    deflate: bool = false,
    // Rides in the StartGame batch, set it before a player joins
    join_packet: ?[]const u8 = null,
    // Resource pack chunks streamed right after the pack stack, set it before a player joins
    pack_chunks: u32 = 0,
    mode: Mode = .normal,
    content: sample.Content = .{},
    chattered_ns: u64 = 0,
    identity_name: [64]u8 = undefined,
    identity_name_len: usize = 0,
    identity_xuid_len: usize = 0,
    identity_online: bool = true,
    // Nonzero values replace the content's ids for the next login
    runtime_id: std.atomic.Value(u64) = .init(0),
    unique_id: std.atomic.Value(i64) = .init(0),
    seen_runtime: Seen = .{},
    seen_unique: Seen = .{},

    // Every actor id the player has sent, most recent 64
    pub const Seen = struct {
        ids: [64]std.atomic.Value(u64) = @splat(.init(0)),
        len: std.atomic.Value(usize) = .init(0),

        fn add(self: *Seen, id: u64) void {
            const i = self.len.fetchAdd(1, .acq_rel);
            self.ids[i % self.ids.len].store(id, .release);
        }

        pub fn clear(self: *Seen) void {
            self.len.store(0, .release);
        }

        pub fn contains(self: *const Seen, id: u64) bool {
            const len = @min(self.len.load(.acquire), self.ids.len);
            for (self.ids[0..len]) |*seen| if (seen.load(.acquire) == id) return true;
            return false;
        }
    };

    const Recorder = struct {
        backend: *Backend,

        pub fn runtime(self: Recorder, id: u64) u64 {
            self.backend.seen_runtime.add(id);
            return id;
        }

        pub fn unique(self: Recorder, id: i64) i64 {
            self.backend.seen_unique.add(@bitCast(id));
            return id;
        }
    };

    fn loginContent(self: *const Backend) sample.Content {
        var content = self.content;
        const runtime_id = self.runtime_id.load(.acquire);
        const unique_id = self.unique_id.load(.acquire);
        if (runtime_id != 0) content.runtime_id = runtime_id;
        if (unique_id != 0) content.unique_id = unique_id;
        return content;
    }

    fn record(self: *Backend, packet: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var envelope = try protocol.typed.decode(packet, .{});
        _ = try protocol.actor_refs.rewrite(arena.allocator(), &envelope.packet, Recorder{ .backend = self });
    }

    // Sends back the length-prefixed packets the player asked for, then a marker
    fn relay(session: *Session, carrier: *net.Server.Client, list: []const u8) !void {
        var packets: [32][]const u8 = undefined;
        var count: usize = 0;
        var rest = list;
        while (rest.len != 0) : (count += 1) {
            const len = std.mem.readInt(u16, rest[0..2], .little);
            packets[count] = rest[2..][0..len];
            rest = rest[2 + len ..];
        }
        var marker: [16]u8 = undefined;
        packets[count] = try rawPacket(&marker, game_packet_id, "relayed");
        try sendFrame(session, carrier, packets[0 .. count + 1]);
    }

    pub fn start(self: *Backend, io: std.Io, trusted: Ecdsa.PublicKey) !void {
        return self.startAs(io, trusted, .normal, .{});
    }

    // Set before the poll task starts, which reads them
    pub fn startAs(self: *Backend, io: std.Io, trusted: Ecdsa.PublicKey, mode: Mode, content: sample.Content) !void {
        return self.startOver(.nethernet, io, trusted, mode, content);
    }

    pub fn startOver(self: *Backend, over: Over, io: std.Io, trusted: Ecdsa.PublicKey, mode: Mode, content: sample.Content) !void {
        const pool = try gpa.create(bedwire.BufferPool);
        errdefer gpa.destroy(pool);
        pool.* = try .init(gpa, limits, .{ .rx_slots = 4, .tx_slots = 4 });
        errdefer pool.deinit();
        self.* = .{
            .io = io,
            .pool = pool,
            .over = over,
            .key = try proxyKey(77),
            .trusted = trusted,
            .mode = mode,
            .content = content,
        };
        if (over == .nethernet) try self.server.start(gpa, io, net.loopback, null) else try self.server.startRakNet(gpa, io, net.loopback, .{ .context = self, .get = serverStatus });
        errdefer self.server.deinit();
        self.task = try io.concurrent(run, .{self});
    }

    pub const shown_players: u32 = 37;

    fn serverStatus(_: *anyopaque) bifrost.RakNet.Status {
        return .{ .name = "backend; one", .protocol = 1, .version = "1", .level = "test", .players = shown_players, .max_players = 100, .game_type = 0 };
    }

    pub fn deinit(self: *Backend) void {
        if (self.task) |*task| {
            self.stopping.store(true, .release);
            self.server.wakeup.signal(self.io);
            task.await(self.io);
        }
        self.server.deinit();
        for (self.connections.items) |connection| freeConnection(connection);
        self.connections.deinit(gpa);
        self.pool.deinit();
        gpa.destroy(self.pool);
    }

    pub fn address(self: *const Backend) IpAddress {
        return self.server.address();
    }

    pub fn name(self: *const Backend) []const u8 {
        return self.identity_name[0..self.identity_name_len];
    }

    fn run(self: *Backend) void {
        while (!self.stopping.load(.acquire)) {
            self.server.poll(5, self);
            if (self.mode == .chatter) self.chatter();
            if (self.held) |connection| if (!self.hold_spawn.load(.acquire)) {
                self.held = null;
                self.sendWorld(connection, .spawn_only) catch {};
            };
            if (self.held_login) |connection| if (!self.hold_login.load(.acquire)) {
                self.held_login = null;
                self.admit(connection) catch {};
            };
            if (self.drop_all.swap(false, .acq_rel)) {
                var i = self.connections.items.len;
                while (i > 0) {
                    i -= 1;
                    if (i < self.connections.items.len) self.connections.items[i].carrier.close();
                }
            }
        }
    }

    const World = enum { full, without_spawn, spawn_only };

    fn sendWorld(self: *Backend, connection: *Connection, world: World) !void {
        var buffers: [4][64]u8 = undefined;
        var packets: [4][]const u8 = undefined;
        var count: usize = 0;
        const spawned = try typedPacket(&buffers[3], .{ .play_status = .{ .status = .playerspawn } });
        if (world == .spawn_only) return sendFrame(&connection.session, connection.carrier, &.{spawned});
        if (world == .full and self.mode == .spawn_first) {
            packets[count] = spawned;
            count += 1;
        }
        const position = self.content.position orelse protocol.Vec3f{ .x = 0, .y = 0, .z = 0 };
        const block: protocol.BlockPosition = .{ .x = std.math.lossyCast(i32, position.x), .y = std.math.lossyCast(i32, position.y), .z = std.math.lossyCast(i32, position.z) };
        packets[count] = try typedPacket(&buffers[0], .{ .chunk_radius_updated = .{ .chunk_radius = 8 } });
        packets[count + 1] = try typedPacket(&buffers[1], .{ .network_chunk_publisher_update = .{ .new_position_for_view = block, .new_radius_for_view = 128, .server_built_chunks_list = .empty } });
        packets[count + 2] = try typedPacket(&buffers[2], .{ .level_chunk = .{
            .chunk_position = .{ .x = block.x >> 4, .z = block.z >> 4 },
            .dimension_id = self.content.dimension orelse 0,
            .sub_chunks_count = 0,
            .client_request_sub_chunk_limit = null,
            .cache_enabled = false,
            .cache_metadata = .empty,
            .serialized_chunk_data = "",
            .is_client_biome_update = false,
        } });
        count += 3;
        if (world == .full and self.mode != .spawn_first) {
            packets[count] = spawned;
            count += 1;
        }
        try sendFrame(&connection.session, connection.carrier, packets[0..count]);
    }

    fn sendScene(connection: *Connection) !void {
        var buffers: [50][128]u8 = undefined;
        var packets: [50][]const u8 = undefined;
        var next: i64 = 1000;
        while (next < 1000 + scene_entities) {
            for (&buffers, &packets) |*buffer, *packet| {
                packet.* = try typedPacket(buffer, .{ .add_painting = .{ .target_actor_id = next, .target_runtime_id = @intCast(next), .position = .{ .x = 0, .y = 0, .z = 0 }, .direction = 0, .motif = "Kebab" } });
                next += 1;
            }
            try sendFrame(&connection.session, connection.carrier, &packets);
        }
        try sendFrame(&connection.session, connection.carrier, &.{
            try typedPacket(&buffers[0], .{ .container_open = .{ .container_id = 3, .container_type = 0, .position = .{ .x = 0, .y = 0, .z = 0 }, .target_actor_id = -1 } }),
            try typedPacket(&buffers[1], .{ .set_display_objective = .{ .display_slot_name = "sidebar", .objective_name = "kills", .objective_display_name = "Kills", .criteria_name = "dummy", .sort_order = 0 } }),
            try typedPacket(&buffers[2], .{ .boss_event = .{ .target_actor_id = 5, .event_type = .add, .name = "boss", .filtered_name = "", .health_percent = 1, .color = .red, .overlay = .progress } }),
            try typedPacket(&buffers[3], .{ .mob_effect = .{ .target_runtime_id = sample.runtimeId(), .event_id = .add, .effect_id = 1, .effect_amplifier = 0, .show_particles = true, .effect_duration_ticks = 100, .tick = 0, .ambient = false } }),
        });
    }

    fn chatter(self: *Backend) void {
        const now: u64 = @intCast(std.Io.Clock.awake.now(self.io).nanoseconds);
        if (now - self.chattered_ns < 5 * std.time.ns_per_ms) return;
        self.chattered_ns = now;
        var buffer: [16]u8 = undefined;
        const packet = rawPacket(&buffer, game_packet_id, "chatter") catch unreachable;
        for (self.connections.items) |connection| {
            if (connection.session.state != .in_game and connection.session.state != .spawn_ready) continue;
            sendFrame(&connection.session, connection.carrier, &.{packet}) catch {};
        }
    }

    pub fn connected(self: *Backend, client: *net.Server.Client) !void {
        try self.connections.ensureUnusedCapacity(gpa, 1);
        const connection = try gpa.create(Connection);
        errdefer gpa.destroy(connection);
        connection.* = .{
            .session = try Session.init(.server, .{ .pool = self.pool, .policy = bifrost.Managed.sessionPolicy(switch (self.over) {
                .nethernet => .transport,
                .raknet => .bedrock,
                .raknet_plain => .none,
            }), .features = bifrost.Managed.backend_features, .protocol_version = Current.protocol_number }),
            .carrier = client,
        };
        self.connections.appendAssumeCapacity(connection);
        client.user = connection;
    }

    pub fn disconnected(self: *Backend, client: *net.Server.Client) void {
        _ = self.disconnects.fetchAdd(1, .release);
        const connection: *Connection = @ptrCast(@alignCast(client.user orelse return));
        client.user = null;
        if (self.held == connection) self.held = null;
        if (self.held_login == connection) self.held_login = null;
        for (self.connections.items, 0..) |item, i| if (item == connection) {
            _ = self.connections.swapRemove(i);
            break;
        };
        freeConnection(connection);
    }

    fn freeConnection(connection: *Connection) void {
        connection.session.deinit();
        gpa.destroy(connection);
    }

    pub fn message(self: *Backend, client: *net.Server.Client, frame: []const u8) !void {
        const connection: *Connection = @ptrCast(@alignCast(client.user orelse return error.UnknownClient));
        try self.handle(connection, client, frame);
    }

    fn encrypt(self: *Backend, connection: *Connection) !void {
        const salt: [16]u8 = @splat(7);
        const token = try bedwire.auth.login.serverHandshake(gpa, self.key, salt, limits);
        defer gpa.free(token);
        const buffer = try gpa.alloc(u8, token.len + 16);
        defer gpa.free(buffer);
        try sendFrame(&connection.session, connection.carrier, &.{try typedPacket(buffer, .{ .server_to_client_handshake = .{ .handshake_web_token = token } })});
        try connection.session.installServerCrypto(self.key.secret_key, salt);
    }

    fn admit(self: *Backend, connection: *Connection) !void {
        const session = &connection.session;
        const carrier = connection.carrier;
        var buffer: [64]u8 = undefined;
        // Without an encryption handshake the login is done already
        try session.advance(.resource_packs);
        _ = self.admitted.fetchAdd(1, .release);
        const status = try typedPacket(&buffer, .{ .play_status = .{ .status = .loginsuccess } });
        if (self.mode == .silent_stack) return sendFrame(session, carrier, &.{status});
        if (self.pack_chunks != 0) return self.streamPack(session, carrier, status);
        var stack: [128]u8 = undefined;
        const packs = try sample.packStack(&stack, self.content);
        switch (self.mode) {
            .early_start => {
                try session.advance(.waiting_for_start_game);
                var start_buffer: [1024]u8 = undefined;
                return sendFrame(session, carrier, &.{ status, try sample.startGame(&start_buffer, self.content) });
            },
            .double_stack => return sendFrame(session, carrier, &.{ status, packs, packs }),
            else => try sendFrame(session, carrier, &.{ status, packs }),
        }
    }

    // Offers one pack and sends all of it at once, random so compression can't shrink it
    fn streamPack(self: *Backend, session: *Session, carrier: *net.Server.Client, status: []const u8) !void {
        var info: [128]u8 = undefined;
        var data_info: [128]u8 = undefined;
        try sendFrame(session, carrier, &.{
            status,
            try typedPacket(&info, .{ .resource_packs_info = .{
                .resource_pack_required = true,
                .has_addon_packs = false,
                .has_scripts = false,
                .force_disable_vibrant_visuals = false,
                .world_template_id_and_version = .{ .pack_uuid = @splat(0), .pack_version = "" },
                .resource_packs = .empty,
            } }),
            try typedPacket(&data_info, .{ .resource_pack_data_info = .{
                .resource_name = "pack",
                .chunk_size = pack_chunk_bytes,
                .number_of_chunks = self.pack_chunks,
                .file_size = @as(u64, self.pack_chunks) * pack_chunk_bytes,
                .file_hash = "",
                .is_premium_pack = false,
                .pack_type = 1,
            } }),
        });
        const data = try gpa.alloc(u8, pack_chunk_bytes);
        defer gpa.free(data);
        self.io.random(data);
        const packet = try gpa.alloc(u8, pack_chunk_bytes + 64);
        defer gpa.free(packet);
        for (0..self.pack_chunks) |i| try sendFrame(session, carrier, &.{try typedPacket(packet, .{ .resource_pack_chunk_data = .{
            .resource_name = "pack",
            .chunk_id = @intCast(i),
            .byte_offset = i * pack_chunk_bytes,
            .chunk_data = data,
        } })});
    }

    fn handle(self: *Backend, connection: *Connection, carrier: *net.Server.Client, frame: []const u8) !void {
        const session = &connection.session;
        var packets = try session.ingest(frame);
        defer packets.deinit();
        var buffer: [512]u8 = undefined;
        while (packets.next()) |packet| switch (protocol.registry.packetKind(packet.id) orelse {
            if (std.mem.startsWith(u8, packet.bytes[2..], "relay")) {
                try relay(session, carrier, packet.bytes[2 + "relay".len ..]);
                continue;
            }
            // A redirect in this batch must reach the proxy before the disconnect.
            if (std.mem.endsWith(u8, packet.bytes, "kick")) return carrier.connection.shutdown();
            // Random, so compression can't shrink it
            if (std.mem.endsWith(u8, packet.bytes, "torrent")) {
                const payload = try gpa.alloc(u8, 64 * 1024);
                defer gpa.free(payload);
                self.io.random(payload);
                const storage = try gpa.alloc(u8, payload.len + 8);
                defer gpa.free(storage);
                for (0..torrent_messages) |_| try sendFrame(session, carrier, &.{try rawPacket(storage, game_packet_id, payload)});
                continue;
            }
            if (std.mem.endsWith(u8, packet.bytes, "scene")) {
                try sendScene(connection);
                continue;
            }
            if (std.mem.endsWith(u8, packet.bytes, "virtual")) {
                const slot: protocol.types.NetworkItemStackDescriptor = .{ .id = 0, .stack_size = 0, .aux_value = 0, .net_id_variant = null, .block_runtime_id = 0, .user_data_buffer = "" };
                try sendFrame(session, carrier, &.{try typedPacket(&buffer, .{ .virtual_container_open = .{ .container_id = 4, .session_id = 1, .title = "Shop", .slots = .init(&.{slot}) } })});
                continue;
            }
            if (std.mem.endsWith(u8, packet.bytes, "late")) {
                var items: [256]u8 = undefined;
                try sendFrame(session, carrier, &.{try sample.itemRegistry(&items, .{ .custom_item = "custom:late" })});
                continue;
            }
            _ = self.echoes.fetchAdd(1, .release);
            try sendFrame(session, carrier, &.{packet.bytes});
            continue;
        }) {
            .text => try sendFrame(session, carrier, &.{packet.bytes}),
            .virtual_container_close => _ = self.virtual_closes.fetchAdd(1, .release),
            .script_message => {
                const script = (try protocol.Current.decodeBorrowed(packet.bytes, .{})).value.typed.script_message;
                if (std.mem.eql(u8, script.message_id, "suko:shutdown")) {
                    _ = self.shutdown_notices.fetchAdd(1, .release);
                    continue;
                }
                try std.testing.expectEqualStrings("suko:staff_rank", script.message_id);
                try std.testing.expectEqualStrings("Moderator", script.message_value);
                _ = self.script_messages.fetchAdd(1, .release);
            },
            .player_action, .animate, .emote, .interact, .actor_pick_request, .command_request, .move_player => |kind| {
                try self.record(packet.bytes);
                if (kind == .command_request) _ = self.commands.fetchAdd(1, .release);
            },
            .request_network_settings => {
                try sendFrame(session, carrier, &.{try typedPacket(&buffer, .{ .network_settings = .{
                    .compression_threshold = 1,
                    .compression_algorithm = if (self.deflate) .zlib else .snappy,
                    .client_throttle_enabled = false,
                    .client_throttle_threshold = 0,
                    .client_throttle_scalar = 0,
                    .sctp_recovery_profile = .fast,
                } })});
                try session.negotiateCompression(if (self.deflate) .deflate else .snappy, 1);
            },
            .login => {
                var identity = session.authenticateLoginPacket(gpa, packet, .{ .certificate_chain = .{
                    .now = std.Io.Clock.real.now(self.io).toSeconds(),
                    .trusted_issuer_key = self.trusted,
                } }) catch return carrier.close();
                defer identity.deinit();
                @memcpy(self.identity_name[0..identity.display_name.len], identity.display_name);
                self.identity_name_len = identity.display_name.len;
                self.identity_xuid_len = identity.xuid.len;
                self.identity_online = identity.online;
                _ = self.logins.fetchAdd(1, .release);
                if (self.mode == .silent_login) return;
                if (self.mode == .kick_login) return carrier.close();
                if (self.refuse) {
                    try sendFrame(session, carrier, &.{try typedPacket(&buffer, .{ .play_status = .{ .status = .loginfailed_serverold } })});
                    return;
                }
                if (self.hold_login.load(.acquire)) {
                    self.held_login = connection;
                    return;
                }
                if (self.over == .raknet) try self.encrypt(connection) else try self.admit(connection);
            },
            .client_to_server_handshake => {
                _ = self.handshakes.fetchAdd(1, .release);
                try self.admit(connection);
            },
            .resource_pack_client_response => {
                const response = (try protocol.Current.decodeBorrowed(packet.bytes, .{})).value.typed.resource_pack_client_response.response;
                if (response != .resource_pack_stack_finished or !std.mem.eql(u8, response.resource_pack_stack_finished, "resourcepackstackfinished")) return carrier.close();
                if (self.mode == .kick_packs) return carrier.close();
                try session.advance(.waiting_for_start_game);
                var start_buffer: [1024]u8 = undefined;
                var items_buffer: [256]u8 = undefined;
                var batch: [303][]const u8 = undefined;
                batch[0] = try sample.startGame(&start_buffer, self.loginContent());
                batch[1] = try sample.itemRegistry(&items_buffer, self.content);
                batch[2] = &sample.biome_definitions;
                var extra: [16]u8 = undefined;
                const count: usize = switch (self.mode) {
                    .welcome => count: {
                        batch[3] = try rawPacket(&extra, game_packet_id, "welcome");
                        break :count 4;
                    },
                    .flood => count: {
                        @memset(batch[3..], try rawPacket(&extra, game_packet_id, "flood"));
                        break :count batch.len;
                    },
                    else => count: {
                        batch[3] = self.join_packet orelse break :count 3;
                        break :count 4;
                    },
                };
                try sendFrame(session, carrier, batch[0..count]);
                try session.advance(.spawn_ready);
            },
            .request_chunk_radius => {
                const request = (try protocol.Current.decodeBorrowed(packet.bytes, .{})).value.typed.request_chunk_radius;
                self.requested_radius.store(request.chunk_radius, .release);
                self.requested_max_radius.store(request.max_chunk_radius, .release);
                if (session.state == .in_game) {
                    try sendFrame(session, carrier, &.{try typedPacket(&buffer, .{ .chunk_radius_updated = .{ .chunk_radius = request.chunk_radius } })});
                } else if (self.hold_spawn.load(.acquire)) {
                    try self.sendWorld(connection, .without_spawn);
                    self.held = connection;
                } else try self.sendWorld(connection, .full);
                _ = self.chunk_requests.fetchAdd(1, .release);
            },
            .client_cache_status => {
                const status = (try protocol.Current.decodeBorrowed(packet.bytes, .{})).value.typed.client_cache_status;
                self.cache_supported.store(status.is_cache_supported, .release);
                _ = self.cache_reports.fetchAdd(1, .release);
            },
            .sub_chunk_request => {
                _ = self.sub_chunk_requests.fetchAdd(1, .release);
                if (self.mode == .kick_on_sub_chunk) try sendFrame(session, carrier, &.{try typedPacket(&buffer, .{ .disconnect = .{
                    .reason = .disconnected,
                    .messages = .{ .messages = .{ .message = "World unavailable", .filtered_message = "" } },
                } })});
            },
            .server_bound_loading_screen => _ = self.loading_acks.fetchAdd(1, .release),
            .set_local_player_as_initialised => {
                if (session.state == .spawn_ready) try session.advance(.in_game);
                _ = self.spawns.fetchAdd(1, .release);
            },
            else => {},
        };
    }
};
