const std = @import("std");
pub const abi = @import("abi.zig");

pub const Player = abi.Player;
pub const PlayerInfo = abi.PlayerInfo;
pub const PlayerAccount = abi.PlayerAccount;
pub const SecurityStats = abi.SecurityStats;
pub const NetworkStats = abi.NetworkStats;
pub const NetworkMetric = abi.NetworkMetric;
pub const Gameplay = abi.Gameplay;
pub const Entity = abi.Entity;
pub const Entities = struct { entities: []Entity, total: usize, complete: bool };
pub const Event = abi.Event;
pub const EventKind = abi.EventKind;
pub const TransferDecision = abi.TransferDecision;
pub const Packet = abi.Packet;
pub const Text = abi.Text;
pub const ChunkRadius = abi.ChunkRadius;
pub const PacketTarget = abi.PacketTarget;
pub const Handler = fn (event: *const Event, decision: ?*TransferDecision) void;
pub const PacketHandler = fn (packet: *Packet) abi.PacketAction;
pub const Command = abi.Command;
pub const CommandHandler = fn (command: *const Command) void;
pub const CommandOptions = struct {
    description: []const u8 = "",
    permission: abi.CommandPermission = .any,
};
pub const TaskResult = abi.TaskResult;

pub const Error = error{ Failed, Incompatible, StaleHandle, InvalidArgument, Unsupported, TooLate, Busy, WrongThread, Canceled, NotFound };

pub const Host = struct {
    raw: *const abi.Host,

    pub fn log(self: Host, level: abi.LogLevel, comptime format: []const u8, args: anytype) void {
        var buffer: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, format, args) catch &buffer;
        self.raw.log(self.raw.context, level, .of(text));
    }

    pub fn on(self: Host, kind: EventKind, comptime handler: Handler) Error!void {
        const Trampoline = struct {
            fn call(_: ?*anyopaque, event: *const Event, decision: ?*TransferDecision) callconv(.c) void {
                handler(event, decision);
            }
        };
        try check(self.raw.subscribe(self.raw.context, kind, Trampoline.call, null));
    }

    pub fn onPacket(self: Host, direction: abi.Direction, id: u10, phase: abi.PacketPhase, flags: abi.PacketFlags, comptime handler: PacketHandler) Error!void {
        if (flags.fields and !self.raw.has(.decode_packet)) return error.Unsupported;
        const Trampoline = struct {
            fn call(_: ?*anyopaque, packet: *Packet) callconv(.c) abi.PacketAction {
                return handler(packet);
            }
        };
        try check(self.raw.subscribe_packet(self.raw.context, direction, id, phase, flags, Trampoline.call, null));
    }

    pub fn decodePacket(self: Host, packet: *const Packet, comptime T: type) Error!T {
        if (!self.raw.has(.decode_packet)) return error.Unsupported;
        var result: T = undefined;
        try check(self.raw.decode_packet(self.raw.context, packet, packetType(T), &result, @sizeOf(T)));
        return result;
    }

    pub fn encodePacket(self: Host, packet: *Packet, value: anytype) Error!void {
        if (!self.raw.has(.encode_packet)) return error.Unsupported;
        const T = @TypeOf(value);
        try check(self.raw.encode_packet(self.raw.context, packet, packetType(T), &value, @sizeOf(T)));
    }

    pub fn command(self: Host, name: []const u8, comptime handler: CommandHandler) Error!void {
        try self.commandWith(name, .{}, handler);
    }

    pub fn commandWith(self: Host, name: []const u8, options: CommandOptions, comptime handler: CommandHandler) Error!void {
        // Hosts before revision 8 let anyone run a command whatever its permission
        if (options.permission != .any and !self.raw.has(.revision)) return error.Unsupported;
        const Trampoline = struct {
            fn call(_: ?*anyopaque, request: *const Command) callconv(.c) void {
                handler(request);
            }
        };
        try check(self.raw.register_command_info(self.raw.context, &.{
            .name = .of(name),
            .description = .of(options.description),
            .permission = options.permission,
            .callback = Trampoline.call,
        }));
    }

    pub fn spawn(self: Host, player: Player, comptime run: fn (user: ?*anyopaque) void, comptime done: fn (user: ?*anyopaque, result: *const TaskResult) void, user: ?*anyopaque) Error!void {
        const Trampoline = struct {
            fn runTask(state: ?*anyopaque) callconv(.c) void {
                run(state);
            }

            fn finish(state: ?*anyopaque, result: *const TaskResult) callconv(.c) void {
                done(state, result);
            }
        };
        try check(self.raw.spawn_task(self.raw.context, player, Trampoline.runTask, Trampoline.finish, user));
    }

    pub fn message(self: Host, player: Player, text: []const u8) Error!void {
        try check(self.raw.send_message(self.raw.context, player, .of(text)));
    }

    pub fn sendPacket(self: Host, player: Player, target: PacketTarget, bytes: []const u8, done: ?abi.TaskDoneFn, user: ?*anyopaque) Error!void {
        if (!self.raw.has(.send_packet)) return error.Unsupported;
        try check(self.raw.send_packet(self.raw.context, player, target, .of(bytes), done, user));
    }

    pub fn post(self: Host, player: Player, comptime done: fn (user: ?*anyopaque, result: *const TaskResult) void, user: ?*anyopaque) Error!void {
        const Trampoline = struct {
            fn finish(state: ?*anyopaque, result: *const TaskResult) callconv(.c) void {
                done(state, result);
            }
        };
        try check(self.raw.post(self.raw.context, player, Trampoline.finish, user));
    }

    pub fn resumeLogin(self: Host, player: Player, done: ?abi.TaskDoneFn, user: ?*anyopaque) Error!void {
        if (!self.raw.has(.resume_login)) return error.Unsupported;
        try check(self.raw.resume_login(self.raw.context, player, done, user));
    }

    pub fn loginHints(self: Host, player: Player) Error!abi.LoginHints {
        if (!self.raw.has(.login_hints)) return error.Unsupported;
        var result: abi.LoginHints = .{};
        try check(self.raw.login_hints(self.raw.context, player, &result, @sizeOf(abi.LoginHints)));
        return result;
    }

    /// Borrowed for this worker callback, invalidated by setClientData.
    pub fn clientData(self: Host, player: Player) Error![]const u8 {
        if (!self.raw.has(.client_data)) return error.Unsupported;
        var result: abi.Str = .{};
        try check(self.raw.client_data(self.raw.context, player, &result));
        return result.slice();
    }

    pub fn setClientData(self: Host, player: Player, json: []const u8) Error!void {
        if (!self.raw.has(.set_client_data)) return error.Unsupported;
        try check(self.raw.set_client_data(self.raw.context, player, .of(json)));
    }

    pub fn workerCount(self: Host) u32 {
        return self.raw.worker_count(self.raw.context);
    }

    pub fn transfer(self: Host, player: Player, backend: u32) Error!void {
        try check(self.raw.transfer(self.raw.context, player, backend));
    }

    pub fn playerName(self: Host, player: Player, buffer: []u8) Error![]const u8 {
        var len: usize = 0;
        try check(self.raw.player_name(self.raw.context, player, buffer.ptr, buffer.len, &len));
        return buffer[0..@min(len, buffer.len)];
    }

    pub fn playerInfo(self: Host, player: Player) Error!PlayerInfo {
        if (!self.raw.has(.player_info)) return error.Unsupported;
        var info: PlayerInfo = undefined;
        try check(self.raw.player_info(self.raw.context, player, &info, @sizeOf(PlayerInfo)));
        return info;
    }

    /// Verified account facts. Check `available` before trusting a field.
    pub fn playerAccount(self: Host, player: Player) Error!PlayerAccount {
        if (!self.raw.has(.player_account)) return error.Unsupported;
        var account: PlayerAccount = .{};
        try check(self.raw.player_account(self.raw.context, player, &account, @sizeOf(PlayerAccount)));
        return account;
    }

    /// Admission and attack state, from any thread.
    pub fn securityStats(self: Host) Error!SecurityStats {
        if (!self.raw.has(.security_stats)) return error.Unsupported;
        var stats: SecurityStats = .{};
        try check(self.raw.security_stats(self.raw.context, &stats, @sizeOf(SecurityStats)));
        return stats;
    }

    /// Inside init, with the `protocols` capability declared. The adapter is copied.
    pub fn registerProtocol(self: Host, adapter: abi.ProtocolAdapter) Error!void {
        if (!self.raw.has(.register_protocol)) return error.Unsupported;
        try check(self.raw.register_protocol(self.raw.context, &adapter));
    }

    /// The protocol the player's client speaks, from any thread.
    pub fn playerProtocol(self: Host, player: Player) Error!u32 {
        if (!self.raw.has(.player_protocol)) return error.Unsupported;
        var protocol: u32 = 0;
        try check(self.raw.player_protocol(self.raw.context, player, &protocol));
        return protocol;
    }

    pub fn findPlayer(self: Host, name_or_xuid: []const u8) Error!Player {
        if (!self.raw.has(.find_player)) return error.Unsupported;
        var player: Player = .{};
        try check(self.raw.find_player(self.raw.context, .of(name_or_xuid), &player));
        return player;
    }

    /// Fills as much of `buffer` as there are players and returns everyone online, which may be more.
    pub fn listPlayers(self: Host, buffer: []Player) Error!usize {
        if (!self.raw.has(.list_players)) return error.Unsupported;
        var total: usize = 0;
        try check(self.raw.list_players(self.raw.context, buffer.ptr, buffer.len, &total));
        return total;
    }

    pub fn networkStats(self: Host, player: Player, target: PacketTarget) Error!NetworkStats {
        if (!self.raw.has(.network_stats)) return error.Unsupported;
        var stats: NetworkStats = undefined;
        try check(self.raw.network_stats(self.raw.context, player, target, &stats, @sizeOf(NetworkStats)));
        return stats;
    }

    pub fn gameplay(self: Host, player: Player) Error!Gameplay {
        if (!self.raw.has(.player_gameplay)) return error.Unsupported;
        var state: Gameplay = undefined;
        try check(self.raw.player_gameplay(self.raw.context, player, &state, @sizeOf(Gameplay)));
        return state;
    }

    pub fn findEntity(self: Host, player: Player, runtime_id: u64) Error!Entity {
        if (!self.raw.has(.find_entity)) return error.Unsupported;
        var found: Entity = undefined;
        try check(self.raw.find_entity(self.raw.context, player, runtime_id, &found, @sizeOf(Entity)));
        return found;
    }

    pub fn listEntities(self: Host, player: Player, buffer: []Entity) Error!Entities {
        if (!self.raw.has(.list_entities)) return error.Unsupported;
        var total: usize = 0;
        var complete: u32 = 0;
        try check(self.raw.list_entities(self.raw.context, player, buffer.ptr, buffer.len, &total, &complete));
        return .{ .entities = buffer[0..@min(total, buffer.len)], .total = total, .complete = complete != 0 };
    }

    pub fn disconnect(self: Host, player: Player, reason: []const u8, done: ?abi.TaskDoneFn, user: ?*anyopaque) Error!void {
        if (!self.raw.has(.disconnect)) return error.Unsupported;
        try check(self.raw.disconnect(self.raw.context, player, .of(reason), done, user));
    }

    pub fn requestTransfer(self: Host, player: Player, backend: u32, done: ?abi.TaskDoneFn, user: ?*anyopaque) Error!void {
        if (!self.raw.has(.request_transfer)) return error.Unsupported;
        try check(self.raw.request_transfer(self.raw.context, player, backend, done, user));
    }

    pub fn backendCount(self: Host) u32 {
        return self.raw.backend_count(self.raw.context);
    }

    pub fn backendHealth(self: Host, player: Player, backend: u32) Error!abi.BackendHealth {
        if (!self.raw.has(.backend_health)) return error.Unsupported;
        var health: abi.BackendHealth = .unknown;
        try check(self.raw.backend_health(self.raw.context, player, backend, &health));
        return health;
    }

    pub fn backendName(self: Host, backend: u32) Error![]const u8 {
        var name: abi.Str = .{};
        try check(self.raw.backend_name(self.raw.context, backend, &name));
        return name.slice();
    }
};

fn packetType(comptime T: type) abi.PacketType {
    return if (T == Text) .text else if (T == ChunkRadius) .chunk_radius else @compileError("unsupported native packet fields");
}

pub fn exportPlugin(comptime Plugin: type) void {
    @export(entry(Plugin), .{ .name = abi.entrypoint });
    @export(manifest(Plugin.manifest), .{ .name = abi.manifest_entrypoint });
}

pub fn manifest(comptime source: []const u8) abi.ManifestFn {
    if (source.len == 0 or source.len > abi.max_manifest_bytes or !std.unicode.utf8ValidateSlice(source))
        @compileError("plugin.toml must be 1 to 4096 bytes of UTF-8");
    return struct {
        fn get(out: ?*abi.Str) callconv(.c) abi.Status {
            const value = out orelse return .invalid_argument;
            value.* = .of(source);
            return .ok;
        }
    }.get;
}

pub fn entry(comptime Plugin: type) abi.InitFn {
    return struct {
        fn init(raw: *const abi.Host, plugin: *abi.Plugin) callconv(.c) abi.Status {
            if (raw.abi_version != abi.version or !raw.has(.register_command_info)) return .incompatible;
            plugin.* = .{
                .name = if (@hasDecl(Plugin, "name")) .of(Plugin.name) else plugin.name,
                .plugin_version = if (@hasDecl(Plugin, "version")) .of(Plugin.version) else plugin.plugin_version,
                .capabilities = if (@hasDecl(Plugin, "capabilities")) Plugin.capabilities else .{ .events = true },
                .shutdown = shutdown,
            };
            if (@hasDecl(Plugin, "description") and raw.has(.set_description)) {
                const status = raw.set_description(raw.context, .of(Plugin.description));
                if (status != .ok) return status;
            }
            const host: Host = .{ .raw = raw };
            Plugin.init(host) catch |err| {
                host.log(.err, "Initialization failed: {t}", .{err});
                return .failed;
            };
            return .ok;
        }

        fn shutdown(_: ?*anyopaque) callconv(.c) void {
            if (@hasDecl(Plugin, "deinit")) Plugin.deinit();
        }
    }.init;
}

fn check(status: abi.Status) Error!void {
    return switch (status) {
        .ok => {},
        .incompatible => error.Incompatible,
        .stale_handle => error.StaleHandle,
        .invalid_argument => error.InvalidArgument,
        .unsupported => error.Unsupported,
        .too_late => error.TooLate,
        .busy => error.Busy,
        .wrong_thread => error.WrongThread,
        .canceled => error.Canceled,
        .not_found => error.NotFound,
        else => error.Failed,
    };
}

test "the command helpers compile" {
    const Probe = struct {
        fn handle(_: *const Command) void {}

        fn register(host: Host) Error!void {
            try host.command("a", handle);
            try host.commandWith("b", .{ .description = "B", .permission = .admin }, handle);
        }
    };
    _ = &Probe.register;
}
