const std = @import("std");
const bedwire = @import("bedwire");
const toml = @import("toml");
const Backend = @import("../backend/Backend.zig");
const Config = @import("Config.zig");
const log = @import("../log.zig");
const IpAddress = std.Io.net.IpAddress;

pub const max_file_size = 64 * 1024;

pub const Error = error{ InvalidSyntax, InvalidConfig, OutOfMemory };

pub const Diagnostic = struct {
    line: usize = 0,
    column: usize = 0,
    buffer: [192]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const Diagnostic) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn format(self: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.line != 0) try w.print("line {d}, column {d}: ", .{ self.line, self.column });
        try w.writeAll(self.message());
    }

    fn set(self: *Diagnostic, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.buffer, fmt, args) catch {
            self.len = self.buffer.len;
            return;
        };
        self.len = written.len;
    }
};

const Key = struct {
    section: []const u8,
    index: ?usize = null,
    name: ?[]const u8 = null,

    pub fn format(self: Key, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(self.section);
        if (self.index) |i| try w.print("[{d}]", .{i});
        if (self.name) |name| try w.print(".{s}", .{name});
    }
};

pub fn loadFile(gpa: std.mem.Allocator, io: std.Io, path: []const u8, diag: *Diagnostic) (Error || std.Io.Dir.ReadFileAllocError)!Config {
    const source = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_size)) catch |err| switch (err) {
        error.StreamTooLong => {
            diag.set("file is larger than {d} bytes", .{max_file_size});
            return error.InvalidConfig;
        },
        else => return err,
    };
    defer gpa.free(source);
    return parse(gpa, source, diag);
}

pub fn parse(gpa: std.mem.Allocator, source: []const u8, diag: *Diagnostic) Error!Config {
    diag.* = .{};
    var parser = toml.Parser(toml.Table).init(gpa);
    defer parser.deinit();
    var parsed = parser.parseString(source) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (parser.error_info) |info| switch (info) {
            .parse => |position| {
                diag.line = position.line;
                diag.column = position.pos;
            },
            .struct_mapping, .unknown_fields => {},
        };
        diag.set("invalid TOML ({t})", .{err});
        return error.InvalidSyntax;
    };
    defer parsed.deinit();

    var config: Config = .{};
    try readRoot(&config, &parsed.value, diag);
    if (config.backend_count == 0) return fail(diag, .{ .section = "backend" }, "at least one [[backend]] is required", .{});
    if (config.max_players_per_ip > config.max_players)
        return fail(diag, .{ .section = "server", .name = "max_players_per_ip" }, "can't be more than max_players", .{});
    if (config.health_timeout_ms >= config.health_interval_ms)
        return fail(diag, .{ .section = "health", .name = "timeout_ms" }, "must be shorter than interval_ms", .{});
    if (config.auth == .verify and config.keysFile() == null)
        return fail(diag, .{ .section = "auth", .name = "keys_file" }, "is required when mode = \"verify\"", .{});
    if (config.total_pending_bytes < config.pending_bytes)
        return fail(diag, .{ .section = "limits", .name = "total_pending_bytes" }, "can't be less than pending_bytes", .{});
    if ((config.port_min == 0) != (config.port_max == 0) or config.port_min > config.port_max)
        return fail(diag, .{ .section = "nethernet", .name = "port_max" }, "set port_min and port_max together, with port_min <= port_max", .{});
    if (config.transfer_timeout_ms < config.transfer_phase_timeout_ms)
        return fail(diag, .{ .section = "transfer", .name = "timeout_ms" }, "can't be shorter than phase_timeout_ms", .{});
    if (config.session_mode == .managed) {
        if (config.auth != .verify)
            return fail(diag, .{ .section = "session", .name = "mode" }, "\"managed\" needs [auth] mode = \"verify\"", .{});
        if (config.proxyKeyFile() == null)
            return fail(diag, .{ .section = "session", .name = "proxy_key_file" }, "is required when mode = \"managed\"", .{});
    }
    if (config.shutdownNotice() != null and config.session_mode != .managed)
        return fail(diag, .{ .section = "session", .name = "shutdown_notice" }, "needs mode = \"managed\"", .{});
    if (config.session_mode != .managed) {
        if (config.raknet_bind != null) return fail(diag, .{ .section = "raknet", .name = "bind" }, "RakNet players require managed sessions", .{});
        for (config.backends(), 0..) |*backend, i| if (backend.transport == .raknet)
            return fail(diag, .{ .section = "backend", .index = i, .name = "transport" }, "RakNet requires managed sessions", .{});
    }
    if (config.usesIris()) for (config.backends(), 0..) |*backend, i| {
        if (backend.transport.isIris() and config.session_mode != .managed)
            return fail(diag, .{ .section = "backend", .index = i, .name = "transport" }, "Iris requires managed sessions", .{});
        if (backend.identity_key == null)
            return fail(diag, .{ .section = "backend", .index = i, .name = "identity_key" }, "all backends must be pinned when using Iris", .{});
    };
    return config;
}

fn readRoot(config: *Config, root: *const toml.Table, diag: *Diagnostic) Error!void {
    var it = root.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        const key: Key = .{ .section = name };
        if (eql(name, "server")) {
            try readServer(config, try table(diag, key, value), diag);
        } else if (eql(name, "limits")) {
            try readLimits(config, try table(diag, key, value), diag);
        } else if (eql(name, "health")) {
            try readHealth(config, try table(diag, key, value), diag);
        } else if (eql(name, "protection")) {
            try readProtection(config, try table(diag, key, value), diag);
        } else if (eql(name, "auth")) {
            try readAuth(config, try table(diag, key, value), diag);
        } else if (eql(name, "transfer")) {
            try readTransfer(config, try table(diag, key, value), diag);
        } else if (eql(name, "session")) {
            try readSession(config, try table(diag, key, value), diag);
        } else if (eql(name, "backend")) {
            if (value != .array) return fail(diag, key, "expected [[backend]] tables", .{});
            for (value.array.items, 0..) |item, i| {
                try readBackend(config, try table(diag, .{ .section = name, .index = i }, item), i, diag);
            }
        } else if (eql(name, "nethernet")) {
            try readNetherNet(config, try table(diag, key, value), diag);
        } else if (eql(name, "raknet")) {
            try readRakNet(config, try table(diag, key, value), diag);
        } else if (eql(name, "plugins")) {
            try readPlugins(config, try table(diag, key, value), diag);
        } else if (eql(name, "logging")) {
            try readLogging(config, try table(diag, key, value), diag);
        } else if (eql(name, "commands")) {
            try readCommands(config, try table(diag, key, value), diag);
        } else if (eql(name, "routing")) {
            // Names backends, so it's read once they're all known
            _ = try table(diag, key, value);
        } else if (eql(name, "plugin")) {
            return fail(diag, key, "[[plugin]] path is gone; put native libraries with embedded manifests directly in plugins/", .{});
        } else return fail(diag, key, "unknown section", .{});
    }
    if (root.get("routing")) |value| try readRouting(config, value.table, diag);
}

fn readCommands(config: *Config, section: *const toml.Table, diag: *Diagnostic) Error!void {
    var it = section.iterator();
    while (it.next()) |entry| {
        const key: Key = .{ .section = "commands", .name = entry.key_ptr.* };
        const value = entry.value_ptr.*;
        if (eql(key.name.?, "operators")) {
            if (value != .array) return fail(diag, key, "expected a list of XUIDs", .{});
            for (value.array.items) |item| {
                const xuid = try string(diag, key, item);
                config.addOperator(xuid) catch |err| return switch (err) {
                    error.InvalidXuid => fail(diag, key, "\"{s}\" isn't a XUID; operators are listed by XUID, not name", .{xuid}),
                    error.TooManyOperators => fail(diag, key, "at most {d} operators", .{Config.max_operators}),
                };
            }
        } else return fail(diag, key, "unknown key", .{});
    }
}

fn readRouting(config: *Config, section: *const toml.Table, diag: *Diagnostic) Error!void {
    var it = section.iterator();
    while (it.next()) |entry| {
        const key: Key = .{ .section = "routing", .name = entry.key_ptr.* };
        const value = entry.value_ptr.*;
        if (eql(key.name.?, "join") or eql(key.name.?, "fallback")) {
            if (value != .array) return fail(diag, key, "expected a list of backend names", .{});
            if (eql(key.name.?, "join") and value.array.items.len == 0) return fail(diag, key, "needs at least one backend", .{});
            for (value.array.items) |item| {
                const name = try string(diag, key, item);
                const added = if (eql(key.name.?, "join")) config.addJoin(name) else config.addFallback(name);
                added catch |err| return switch (err) {
                    error.UnknownBackend => fail(diag, key, "no [[backend]] is named \"{s}\"", .{name}),
                    error.DuplicateRoute => fail(diag, key, "\"{s}\" is listed more than once in join and fallback", .{name}),
                };
            }
        } else if (eql(key.name.?, "balance")) {
            const text = try string(diag, key, value);
            config.balance = std.meta.stringToEnum(Config.Balance, text) orelse
                return fail(diag, key, "expected \"round_robin\", \"least_players\" or \"first\", got \"{s}\"", .{text});
        } else return fail(diag, key, "unknown key", .{});
    }
}

fn readLogging(config: *Config, section: *const toml.Table, diag: *Diagnostic) Error!void {
    var it = section.iterator();
    while (it.next()) |entry| {
        const key: Key = .{ .section = "logging", .name = entry.key_ptr.* };
        const value = entry.value_ptr.*;
        if (eql(key.name.?, "level")) {
            config.log_level = try level(diag, key, value);
        } else if (eql(key.name.?, "file_level")) {
            config.log_file_level = try level(diag, key, value);
        } else if (eql(key.name.?, "color")) {
            const text = try string(diag, key, value);
            config.log_color = std.meta.stringToEnum(log.Color, text) orelse
                return fail(diag, key, "expected \"auto\", \"always\" or \"never\", got \"{s}\"", .{text});
        } else if (eql(key.name.?, "timestamps")) {
            if (value != .boolean) return fail(diag, key, "expected true or false", .{});
            config.log_timestamps = value.boolean;
        } else if (eql(key.name.?, "file")) {
            config.setLogFile(try string(diag, key, value)) catch
                return fail(diag, key, "must be at most {d} bytes", .{Config.max_path_len});
        } else if (eql(key.name.?, "file_max_mb")) {
            config.log_file_max_mb = try integer(u32, diag, key, value, 1, 4096);
        } else return fail(diag, key, "unknown key", .{});
    }
}

fn level(diag: *Diagnostic, key: Key, value: toml.Value) Error!log.Level {
    const text = try string(diag, key, value);
    return log.Level.parse(text) orelse
        fail(diag, key, "expected \"error\", \"warn\", \"info\", \"debug\" or \"trace\", got \"{s}\"", .{text});
}

fn readPlugins(config: *Config, section: *const toml.Table, diag: *Diagnostic) Error!void {
    var it = section.iterator();
    while (it.next()) |entry| {
        const key: Key = .{ .section = "plugins", .name = entry.key_ptr.* };
        const value = entry.value_ptr.*;
        if (eql(key.name.?, "directory")) {
            config.setPluginsDir(try string(diag, key, value)) catch
                return fail(diag, key, "must be 1 to {d} bytes", .{Config.max_path_len});
        } else if (eql(key.name.?, "disabled")) {
            if (value != .array) return fail(diag, key, "expected a list of plugin filename stems", .{});
            for (value.array.items) |item| config.disablePlugin(try string(diag, key, item)) catch |err| return switch (err) {
                error.InvalidName => fail(diag, key, "names must be 1 to {d} bytes", .{Config.max_plugin_dir_name}),
                error.TooManyPlugins => fail(diag, key, "at most {d} names", .{Config.max_disabled_plugins}),
            };
        } else return fail(diag, key, "unknown key", .{});
    }
}

fn readServer(config: *Config, section: *const toml.Table, diag: *Diagnostic) Error!void {
    var it = section.iterator();
    while (it.next()) |entry| {
        const key: Key = .{ .section = "server", .name = entry.key_ptr.* };
        const value = entry.value_ptr.*;
        if (eql(key.name.?, "bind")) {
            config.bind = try address(diag, key, value, true);
        } else if (eql(key.name.?, "metrics")) {
            config.metrics_bind = try address(diag, key, value, false);
        } else if (eql(key.name.?, "metrics_timings")) {
            if (value != .boolean) return fail(diag, key, "expected true or false", .{});
            config.metrics_timings = value.boolean;
        } else if (eql(key.name.?, "motd")) {
            const text = try string(diag, key, value);
            if (std.mem.startsWith(u8, text, "MCPE;"))
                return fail(diag, key, "is now just the server name, the RakNet \"MCPE;...\" form is gone", .{});
            config.setMotd(text) catch
                return fail(diag, key, "must be 1 to {d} bytes of UTF-8", .{Config.max_motd_len});
        } else if (eql(key.name.?, "workers")) {
            config.workers = try integer(u8, diag, key, value, 1, Config.max_workers);
        } else if (eql(key.name.?, "max_players")) {
            config.max_players = try integer(u32, diag, key, value, 1, 100_000);
        } else if (eql(key.name.?, "max_players_per_ip")) {
            config.max_players_per_ip = try integer(u32, diag, key, value, 0, 100_000);
        } else return fail(diag, key, "unknown key", .{});
    }
}

fn readLimits(config: *Config, section: *const toml.Table, diag: *Diagnostic) Error!void {
    var it = section.iterator();
    while (it.next()) |entry| {
        const key: Key = .{ .section = "limits", .name = entry.key_ptr.* };
        const value = entry.value_ptr.*;
        if (eql(key.name.?, "connect_timeout_ms")) {
            config.connect_timeout_ms = try integer(u32, diag, key, value, Config.min_connect_timeout_ms, 60_000);
        } else if (eql(key.name.?, "pending_packets")) {
            config.pending_packets = try integer(u32, diag, key, value, 1, 4096);
        } else if (eql(key.name.?, "pending_bytes")) {
            config.pending_bytes = try integer(u32, diag, key, value, 1, 64 * 1024 * 1024);
        } else if (eql(key.name.?, "total_pending_bytes")) {
            config.total_pending_bytes = try integer(u64, diag, key, value, 64 * 1024, 16 * 1024 * 1024 * 1024);
        } else if (eql(key.name.?, "login_timeout_ms")) {
            config.login_timeout_ms = try integer(u32, diag, key, value, 1_000, 600_000);
        } else if (eql(key.name.?, "resource_pack_timeout_ms")) {
            config.resource_pack_timeout_ms = try integer(u32, diag, key, value, 1_000, 3_600_000);
        } else if (eql(key.name.?, "join_timeout_ms")) {
            config.join_timeout_ms = try integer(u32, diag, key, value, 1_000, 600_000);
        } else if (eql(key.name.?, "slow_player_timeout_ms")) {
            config.slow_player_timeout_ms = try integer(u32, diag, key, value, 100, 60_000);
        } else if (eql(key.name.?, "logins_per_second")) {
            config.logins_per_second = try integer(u32, diag, key, value, 1, 100_000);
        } else if (eql(key.name.?, "player_bytes_per_second")) {
            config.player_bytes_per_second = try integer(u32, diag, key, value, 64 * 1024, 1024 * 1024 * 1024);
        } else if (eql(key.name.?, "player_packets_per_second")) {
            config.player_packets_per_second = try integer(u32, diag, key, value, 0, 1_000_000);
        } else if (eql(key.name.?, "max_pending_logins")) {
            config.max_pending_logins = try integer(u32, diag, key, value, 1, 100_000);
        } else if (eql(key.name.?, "max_pending_logins_per_ip")) {
            config.max_pending_logins_per_ip = try integer(u32, diag, key, value, 0, 100_000);
        } else if (eql(key.name.?, "slow_plugin_callback_ms")) {
            config.slow_plugin_callback_ms = try integer(u32, diag, key, value, 1, 60_000);
        } else if (eql(key.name.?, "plugin_task_threads")) {
            config.plugin_task_threads = try integer(u8, diag, key, value, 1, 64);
        } else return fail(diag, key, "unknown key", .{});
    }
}

fn readProtection(config: *Config, section: *const toml.Table, diag: *Diagnostic) Error!void {
    var it = section.iterator();
    while (it.next()) |entry| {
        const key: Key = .{ .section = "protection", .name = entry.key_ptr.* };
        const value = entry.value_ptr.*;
        if (eql(key.name.?, "mode")) {
            const mode = try string(diag, key, value);
            config.protection = std.meta.stringToEnum(Config.Protection, mode) orelse
                return fail(diag, key, "expected \"off\", \"monitor\" or \"enforce\", got \"{s}\"", .{mode});
        } else if (eql(key.name.?, "block_ms")) {
            config.protection_block_ms = try integer(u32, diag, key, value, 1_000, 86_400_000);
        } else if (eql(key.name.?, "recovery_ms")) {
            config.protection_recovery_ms = try integer(u32, diag, key, value, 1_000, 3_600_000);
        } else if (eql(key.name.?, "new_addresses_per_second")) {
            config.new_addresses_per_second = try integer(u32, diag, key, value, 1, 100_000);
        } else return fail(diag, key, "unknown key", .{});
    }
}

fn readNetherNet(config: *Config, section: *const toml.Table, diag: *Diagnostic) Error!void {
    var it = section.iterator();
    while (it.next()) |entry| {
        const key: Key = .{ .section = "nethernet", .name = entry.key_ptr.* };
        const value = entry.value_ptr.*;
        if (eql(key.name.?, "identity_file")) {
            config.setIdentityFile(try string(diag, key, value)) catch
                return fail(diag, key, "must be 1 to {d} bytes", .{Config.max_path_len});
        } else if (eql(key.name.?, "threads")) {
            config.native_threads = try integer(u8, diag, key, value, 0, 64);
        } else if (eql(key.name.?, "port_min")) {
            config.port_min = try integer(u16, diag, key, value, 1, 65535);
        } else if (eql(key.name.?, "port_max")) {
            config.port_max = try integer(u16, diag, key, value, 1, 65535);
        } else if (eql(key.name.?, "ice_bind")) {
            const text = try string(diag, key, value);
            config.setIceBind(text) catch return fail(diag, key, "expected an IP address without a port, got \"{s}\"", .{text});
        } else if (eql(key.name.?, "ice_servers")) {
            if (value != .array) return fail(diag, key, "expected a list of stun: or turn: URLs", .{});
            for (value.array.items) |item| config.addIceServer(try string(diag, key, item)) catch |err| return switch (err) {
                error.InvalidUrl => fail(diag, key, "expected stun:, turn: or turns: URLs up to {d} bytes", .{Config.max_ice_url_len}),
                error.TooManyServers => fail(diag, key, "at most {d} servers", .{Config.max_ice_servers}),
            };
        } else if (eql(key.name.?, "advertise_addresses")) {
            if (value != .array) return fail(diag, key, "expected a list of public IP addresses", .{});
            for (value.array.items) |item| config.addAdvertiseAddress(try string(diag, key, item)) catch |err| return switch (err) {
                error.InvalidAddress => fail(diag, key, "expected distinct public IP addresses without a port", .{}),
                error.TooManyAddresses => fail(diag, key, "at most {d} addresses", .{Config.max_advertise_addresses}),
            };
        } else if (eql(key.name.?, "udp_mux")) {
            if (value != .boolean) return fail(diag, key, "expected true or false", .{});
            config.udp_mux = value.boolean;
        } else if (eql(key.name.?, "backend_ice")) {
            const mode = try string(diag, key, value);
            if (eql(mode, "private")) {
                config.private_backend_ice = true;
            } else if (!eql(mode, "shared")) return fail(diag, key, "expected shared or private", .{});
        } else if (eql(key.name.?, "sctp_recovery_profile")) {
            const profile = try string(diag, key, value);
            config.sctp_recovery_profile = if (eql(profile, "default"))
                .default
            else if (eql(profile, "balanced"))
                .balanced
            else if (eql(profile, "fast"))
                .fast
            else
                return fail(diag, key, "expected default, balanced or fast", .{});
        } else if (eql(key.name.?, "max_negotiations")) {
            config.max_negotiations = try integer(u32, diag, key, value, 1, 1024);
        } else if (eql(key.name.?, "max_negotiations_per_ip")) {
            config.max_negotiations_per_ip = try integer(u32, diag, key, value, 1, 1024);
        } else if (eql(key.name.?, "max_joins_per_second")) {
            config.max_joins_per_second = try integer(u32, diag, key, value, 1, 100_000);
        } else if (eql(key.name.?, "max_joins_per_second_per_ip")) {
            config.max_joins_per_second_per_ip = try integer(u32, diag, key, value, 1, 1024);
        } else return fail(diag, key, "unknown key", .{});
    }
}

fn readRakNet(config: *Config, section: *const toml.Table, diag: *Diagnostic) Error!void {
    var it = section.iterator();
    while (it.next()) |entry| {
        const key: Key = .{ .section = "raknet", .name = entry.key_ptr.* };
        const value = entry.value_ptr.*;
        if (eql(key.name.?, "bind")) {
            config.raknet_bind = try address(diag, key, value, false);
        } else if (eql(key.name.?, "max_handshakes_per_second_per_ip")) {
            config.raknet_handshakes_per_second_per_ip = try integer(u32, diag, key, value, 1, 100_000);
        } else return fail(diag, key, "unknown key", .{});
    }
}

fn readHealth(config: *Config, section: *const toml.Table, diag: *Diagnostic) Error!void {
    var it = section.iterator();
    while (it.next()) |entry| {
        const key: Key = .{ .section = "health", .name = entry.key_ptr.* };
        const value = entry.value_ptr.*;
        if (eql(key.name.?, "interval_ms")) {
            config.health_interval_ms = try integer(u32, diag, key, value, 1_000, 600_000);
        } else if (eql(key.name.?, "timeout_ms")) {
            config.health_timeout_ms = try integer(u32, diag, key, value, 100, 10_000);
        } else return fail(diag, key, "unknown key", .{});
    }
}

fn readAuth(config: *Config, section: *const toml.Table, diag: *Diagnostic) Error!void {
    var it = section.iterator();
    while (it.next()) |entry| {
        const key: Key = .{ .section = "auth", .name = entry.key_ptr.* };
        const value = entry.value_ptr.*;
        if (eql(key.name.?, "mode")) {
            const text = try string(diag, key, value);
            config.auth = std.meta.stringToEnum(Config.Auth, text) orelse
                return fail(diag, key, "expected \"off\" or \"verify\", got \"{s}\"", .{text});
        } else if (eql(key.name.?, "keys_file")) {
            config.setKeysFile(try string(diag, key, value)) catch
                return fail(diag, key, "must be 1 to {d} bytes", .{Config.max_path_len});
        } else if (eql(key.name.?, "refresh_hours")) {
            config.keys_refresh_hours = try integer(u32, diag, key, value, 0, 24 * 30);
        } else return fail(diag, key, "unknown key", .{});
    }
}

fn readTransfer(config: *Config, section: *const toml.Table, diag: *Diagnostic) Error!void {
    var it = section.iterator();
    while (it.next()) |entry| {
        const key: Key = .{ .section = "transfer", .name = entry.key_ptr.* };
        const value = entry.value_ptr.*;
        if (eql(key.name.?, "phase_timeout_ms")) {
            config.transfer_phase_timeout_ms = try integer(u32, diag, key, value, 100, 60_000);
        } else if (eql(key.name.?, "timeout_ms")) {
            config.transfer_timeout_ms = try integer(u32, diag, key, value, 100, 300_000);
        } else if (eql(key.name.?, "max_concurrent")) {
            config.max_transfers = try integer(u32, diag, key, value, 1, 100_000);
        } else if (eql(key.name.?, "external")) {
            if (value != .boolean) return fail(diag, key, "expected true or false", .{});
            config.external_transfers = value.boolean;
        } else if (eql(key.name.?, "content")) {
            const text = try string(diag, key, value);
            config.content_policy = std.meta.stringToEnum(@TypeOf(config.content_policy), text) orelse
                return fail(diag, key, "expected \"initial\" or \"match\", got \"{s}\"", .{text});
        } else return fail(diag, key, "unknown key", .{});
    }
}

fn readSession(config: *Config, section: *const toml.Table, diag: *Diagnostic) Error!void {
    var it = section.iterator();
    while (it.next()) |entry| {
        const key: Key = .{ .section = "session", .name = entry.key_ptr.* };
        const value = entry.value_ptr.*;
        if (eql(key.name.?, "mode")) {
            const text = try string(diag, key, value);
            config.session_mode = std.meta.stringToEnum(Config.SessionMode, text) orelse
                return fail(diag, key, "expected \"passthrough\" or \"managed\", got \"{s}\"", .{text});
        } else if (eql(key.name.?, "proxy_key_file")) {
            config.setProxyKeyFile(try string(diag, key, value)) catch
                return fail(diag, key, "must be 1 to {d} bytes", .{Config.max_path_len});
        } else if (eql(key.name.?, "shutdown_notice")) {
            config.setShutdownNotice(try string(diag, key, value)) catch
                return fail(diag, key, "must be 1 to {d} printable ASCII bytes", .{Config.max_notice_len});
        } else return fail(diag, key, "unknown key", .{});
    }
}

fn readBackend(config: *Config, section: *const toml.Table, index: usize, diag: *Diagnostic) Error!void {
    var backend: ?Backend.Address = null;
    var name: ?[]const u8 = null;
    var max_players: u32 = 0;
    var draining = false;
    var encryption: ?bool = null;
    var identity_key: @FieldType(Backend, "identity_key") = null;
    var transport: Backend.Transport = .nethernet;
    var path: ?[]const u8 = null;
    var ca: ?[]const u8 = null;
    var cert: ?[]const u8 = null;
    var private_key: ?[]const u8 = null;
    var pin: ?[32]u8 = null;
    var it = section.iterator();
    while (it.next()) |entry| {
        const key: Key = .{ .section = "backend", .index = index, .name = entry.key_ptr.* };
        const value = entry.value_ptr.*;
        if (eql(key.name.?, "address")) {
            const text = try string(diag, key, value);
            backend = Backend.Address.parse(text) catch |err| return switch (err) {
                error.InvalidAddress => fail(diag, key, "expected \"host:port\" or \"[IPv6]:port\", got \"{s}\"", .{text}),
                error.InvalidPort => fail(diag, key, "needs a non-zero port, got \"{s}\"", .{text}),
            };
        } else if (eql(key.name.?, "name")) {
            name = try string(diag, key, value);
        } else if (eql(key.name.?, "transport")) {
            transport = std.meta.stringToEnum(Backend.Transport, try string(diag, key, value)) orelse
                return fail(diag, key, "expected nethernet, raknet, iris_unix or iris_tls", .{});
        } else if (eql(key.name.?, "iris_path")) {
            path = try string(diag, key, value);
        } else if (eql(key.name.?, "iris_ca")) {
            ca = try string(diag, key, value);
        } else if (eql(key.name.?, "iris_cert")) {
            cert = try string(diag, key, value);
        } else if (eql(key.name.?, "iris_key")) {
            private_key = try string(diag, key, value);
        } else if (eql(key.name.?, "iris_pin")) {
            const hex = try string(diag, key, value);
            if (hex.len != 64) return fail(diag, key, "expected a 64-digit SHA-256 hex SPKI pin", .{});
            pin = @splat(0);
            _ = std.fmt.hexToBytes(&pin.?, hex) catch return fail(diag, key, "invalid hex", .{});
        } else if (eql(key.name.?, "identity_key")) {
            identity_key = bedwire.crypto.spki.fromBase64(try string(diag, key, value)) catch
                return fail(diag, key, "expected a base64 DER P-384 public key", .{});
        } else if (eql(key.name.?, "max_players")) {
            max_players = try integer(u32, diag, key, value, 0, 100_000);
        } else if (eql(key.name.?, "draining")) {
            if (value != .boolean) return fail(diag, key, "expected true or false", .{});
            draining = value.boolean;
        } else if (eql(key.name.?, "encryption")) {
            if (value != .boolean) return fail(diag, key, "expected true or false", .{});
            encryption = value.boolean;
        } else return fail(diag, key, "unknown key", .{});
    }
    const key: Key = .{ .section = "backend", .index = index, .name = "address" };
    const name_key: Key = .{ .section = "backend", .index = index, .name = "name" };
    config.addBackendAddress(name, backend orelse return fail(diag, key, "is required", .{})) catch |err| return switch (err) {
        error.InvalidPort => fail(diag, key, "needs a non-zero port", .{}),
        error.DuplicateBackend => fail(diag, key, "duplicates an earlier backend", .{}),
        error.TooManyBackends => fail(diag, key, "more than {d} backends", .{Config.max_backends}),
        error.InvalidName => fail(diag, name_key, "must be 1 to {d} of a-z A-Z 0-9 - _ . : [ ]", .{Backend.max_name_len}),
        error.DuplicateName => fail(diag, name_key, "duplicates an earlier backend", .{}),
    };
    const added = &config.backend_storage[config.backend_count - 1];
    added.max_players = max_players;
    added.draining = draining;
    added.identity_key = identity_key;
    added.transport = transport;
    const mode: Key = .{ .section = "backend", .index = index, .name = "transport" };
    if (transport != .iris_unix and path != null) return fail(diag, mode, "iris_path requires iris_unix", .{});
    if (transport != .iris_tls and (ca != null or cert != null or private_key != null or pin != null))
        return fail(diag, mode, "Iris TLS options require iris_tls", .{});
    if (encryption) |enabled| {
        const encryption_key: Key = .{ .section = "backend", .index = index, .name = "encryption" };
        if (transport != .raknet) return fail(diag, encryption_key, "only RakNet backends have this setting", .{});
        if (!enabled and identity_key != null) return fail(diag, encryption_key, "a pinned identity_key can only be checked with encryption", .{});
        added.encryption = enabled;
    }
    if (!transport.isIris()) return;
    if (@import("builtin").os.tag != .linux) return fail(diag, mode, "Iris requires Linux", .{});
    if (identity_key == null) return fail(diag, mode, "Iris requires identity_key", .{});
    if (transport == .iris_unix) {
        if (path == null or !std.mem.startsWith(u8, path.?, "/") or path.?.len > 107)
            return fail(diag, mode, "expected an absolute iris_path of at most 107 bytes", .{});
        added.setIrisPaths(.{ path.?, "", "" }) catch return fail(diag, mode, "invalid socket path", .{});
    } else {
        if (added.address != .ip) return fail(diag, key, "iris_tls requires a numeric IP address", .{});
        if (pin == null or ca == null or cert == null or private_key == null or ca.?.len == 0 or cert.?.len == 0 or private_key.?.len == 0)
            return fail(diag, mode, "iris_tls requires iris_ca, iris_cert, iris_key and iris_pin", .{});
        added.iris_pin = pin.?;
        added.setIrisPaths(.{ ca.?, cert.?, private_key.? }) catch
            return fail(diag, mode, "invalid Iris PEM paths (maximum {d} bytes combined)", .{Backend.max_iris_paths});
    }
}

fn table(diag: *Diagnostic, key: Key, value: toml.Value) Error!*const toml.Table {
    if (value != .table) return fail(diag, key, "expected a table", .{});
    return value.table;
}

fn string(diag: *Diagnostic, key: Key, value: toml.Value) Error![]const u8 {
    if (value != .string) return fail(diag, key, "expected a string", .{});
    return value.string;
}

fn integer(comptime T: type, diag: *Diagnostic, key: Key, value: toml.Value, min: T, max: T) Error!T {
    if (value != .integer) return fail(diag, key, "expected an integer", .{});
    if (value.integer < min or value.integer > max) return fail(diag, key, "must be between {d} and {d}", .{ min, max });
    return @intCast(value.integer);
}

fn address(diag: *Diagnostic, key: Key, value: toml.Value, allow_any_port: bool) Error!IpAddress {
    const text = try string(diag, key, value);
    const parsed = IpAddress.parseLiteral(text) catch
        return fail(diag, key, "expected \"ip:port\", got \"{s}\"", .{text});
    if (!allow_any_port and parsed.getPort() == 0) return fail(diag, key, "needs a non-zero port, got \"{s}\"", .{text});
    return parsed;
}

fn fail(diag: *Diagnostic, key: Key, comptime fmt: []const u8, args: anytype) error{InvalidConfig} {
    diag.set("{f}: " ++ fmt, .{key} ++ args);
    return error.InvalidConfig;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn expectInvalid(source: []const u8, expected: []const u8) !void {
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.InvalidConfig, parse(std.testing.allocator, source, &diag));
    try std.testing.expectEqualStrings(expected, diag.message());
}

test "minimal config uses defaults" {
    var diag: Diagnostic = .{};
    const config = try parse(std.testing.allocator, "[[backend]]\naddress = \"127.0.0.1:19133\"\n", &diag);
    const defaults: Config = .{};
    try std.testing.expectEqual(defaults.bind.getPort(), config.bind.getPort());
    try std.testing.expectEqual(defaults.max_players, config.max_players);
    try std.testing.expectEqual(defaults.connect_timeout_ms, config.connect_timeout_ms);
    try std.testing.expect(!config.private_backend_ice);
    try std.testing.expectEqual(.default, config.sctp_recovery_profile);
    try std.testing.expectEqualStrings(Config.default_motd, config.motd());
    try std.testing.expectEqual(@as(usize, 1), config.backends().len);
}

test "full config reads every key" {
    var diag: Diagnostic = .{};
    const config = try parse(std.testing.allocator,
        \\[server]
        \\bind = "127.0.0.1:1000"
        \\motd = "Test"
        \\max_players = 10
        \\workers = 2
        \\
        \\[limits]
        \\connect_timeout_ms = 2000
        \\pending_packets = 8
        \\pending_bytes = 4096
        \\slow_plugin_callback_ms = 20
        \\plugin_task_threads = 2
        \\total_pending_bytes = 8388608
        \\login_timeout_ms = 10000
        \\resource_pack_timeout_ms = 900000
        \\join_timeout_ms = 60000
        \\slow_player_timeout_ms = 3000
        \\logins_per_second = 25
        \\player_bytes_per_second = 1048576
        \\player_packets_per_second = 0
        \\max_pending_logins = 6
        \\max_pending_logins_per_ip = 3
        \\
        \\[protection]
        \\mode = "enforce"
        \\block_ms = 5000
        \\recovery_ms = 7000
        \\new_addresses_per_second = 9
        \\
        \\[nethernet]
        \\identity_file = "id.der"
        \\threads = 2
        \\port_min = 50000
        \\port_max = 50100
        \\ice_bind = "127.0.0.1"
        \\ice_servers = ["stun:stun.example.com:3478"]
        \\advertise_addresses = ["203.0.113.7", "2001:db8::7"]
        \\udp_mux = true
        \\backend_ice = "private"
        \\sctp_recovery_profile = "balanced"
        \\max_negotiations = 16
        \\max_negotiations_per_ip = 2
        \\max_joins_per_second = 40
        \\max_joins_per_second_per_ip = 3
        \\
        \\[[backend]]
        \\name = "lobby"
        \\address = "127.0.0.1:2000"
        \\
        \\[[backend]]
        \\address = "[::1]:3000"
        \\
    , &diag);
    try std.testing.expectEqual(@as(u16, 1000), config.bind.getPort());
    try std.testing.expectEqualStrings("Test", config.motd());
    try std.testing.expectEqual(@as(u8, 2), config.workers);
    try std.testing.expectEqual(@as(u32, 10), config.max_players);
    try std.testing.expectEqualStrings("id.der", config.identityFile());
    try std.testing.expectEqual(@as(u8, 2), config.native_threads);
    try std.testing.expectEqual(@as(u16, 50000), config.port_min);
    try std.testing.expectEqual(@as(u16, 50100), config.port_max);
    try std.testing.expectEqualStrings("127.0.0.1", config.iceBind().?);
    try std.testing.expectEqualStrings("stun:stun.example.com:3478", config.iceServer(0));
    try std.testing.expectEqual(@as(usize, 2), config.advertise_count);
    try std.testing.expectEqualStrings("203.0.113.7", config.advertiseAddress(0));
    try std.testing.expect(config.udp_mux);
    try std.testing.expect(config.private_backend_ice);
    try std.testing.expectEqual(.balanced, config.sctp_recovery_profile);
    try std.testing.expectEqual(@as(u32, 16), config.max_negotiations);
    try std.testing.expectEqual(@as(u32, 2), config.max_negotiations_per_ip);
    try std.testing.expectEqual(@as(u32, 2000), config.connect_timeout_ms);
    try std.testing.expectEqual(@as(u32, 8), config.pending_packets);
    try std.testing.expectEqual(@as(u32, 4096), config.pending_bytes);
    try std.testing.expectEqual(@as(u32, 20), config.slow_plugin_callback_ms);
    try std.testing.expectEqual(@as(u8, 2), config.plugin_task_threads);
    try std.testing.expectEqual(@as(u64, 8 * 1024 * 1024), config.total_pending_bytes);
    try std.testing.expectEqual(@as(u32, 10_000), config.login_timeout_ms);
    try std.testing.expectEqual(@as(u32, 900_000), config.resource_pack_timeout_ms);
    try std.testing.expectEqual(@as(u32, 60_000), config.join_timeout_ms);
    try std.testing.expectEqual(@as(u32, 3_000), config.slow_player_timeout_ms);
    try std.testing.expectEqual(@as(u32, 25), config.logins_per_second);
    try std.testing.expectEqual(@as(u32, 1024 * 1024), config.player_bytes_per_second);
    try std.testing.expectEqual(@as(u32, 0), config.player_packets_per_second);
    try std.testing.expectEqual(@as(u32, 6), config.max_pending_logins);
    try std.testing.expectEqual(@as(u32, 3), config.max_pending_logins_per_ip);
    try std.testing.expectEqual(Config.Protection.enforce, config.protection);
    try std.testing.expectEqual(@as(u32, 5000), config.protection_block_ms);
    try std.testing.expectEqual(@as(u32, 7000), config.protection_recovery_ms);
    try std.testing.expectEqual(@as(u32, 9), config.new_addresses_per_second);
    try std.testing.expectEqual(@as(u32, 40), config.max_joins_per_second);
    try std.testing.expectEqual(@as(u32, 3), config.max_joins_per_second_per_ip);
    try std.testing.expectEqual(@as(u16, 2000), config.backends()[0].address.getPort());
    try std.testing.expectEqualStrings("lobby", config.backends()[0].name());
    try std.testing.expectEqual(@as(u16, 3000), config.backends()[1].address.getPort());
    try std.testing.expectEqualStrings("[::1]:3000", config.backends()[1].name());
}

test "backend hostname addresses are parsed without resolving them" {
    var diag: Diagnostic = .{};
    const config = try parse(std.testing.allocator,
        \\[[backend]]
        \\address = "factions.tunnel:19133"
        \\[[backend]]
        \\address = "[2001:db8::1]:19134"
    , &diag);
    try std.testing.expectEqualStrings("factions.tunnel:19133", config.backends()[0].name());
    try std.testing.expectEqualStrings("[2001:db8::1]:19134", config.backends()[1].name());
    try expectInvalid(
        "[[backend]]\naddress = \"factions.tunnel:19133\"\n[[backend]]\naddress = \"FACTIONS.TUNNEL:19133\"\n",
        "backend[1].address: duplicates an earlier backend",
    );
    try expectInvalid(
        "[[backend]]\naddress = \"factions.tunnel:65536\"\n",
        "backend[0].address: needs a non-zero port, got \"factions.tunnel:65536\"",
    );
    try expectInvalid(
        "[[backend]]\naddress = \"http://factions.tunnel:19133\"\n",
        "backend[0].address: expected \"host:port\" or \"[IPv6]:port\", got \"http://factions.tunnel:19133\"",
    );
}

test "metrics are off unless an address is given" {
    var diag: Diagnostic = .{};
    const backend = "[[backend]]\naddress = \"127.0.0.1:1\"\n";
    try std.testing.expectEqual(@as(?IpAddress, null), (try parse(std.testing.allocator, backend, &diag)).metrics_bind);
    const config = try parse(std.testing.allocator, "[server]\nmetrics = \"127.0.0.1:9100\"\n" ++ backend, &diag);
    try std.testing.expectEqual(@as(u16, 9100), config.metrics_bind.?.getPort());
    try std.testing.expect(config.metrics_timings);
    const lean = try parse(std.testing.allocator, "[server]\nmetrics_timings = false\n" ++ backend, &diag);
    try std.testing.expect(!lean.metrics_timings);
}

test "backend identity keys load as P-384 pins" {
    const gpa = std.testing.allocator;
    const pair = try bedwire.crypto.spki.Ecdsa.KeyPair.generateDeterministic(@splat(1));
    const key = bedwire.auth.login.encodedPublicKey(pair.public_key);
    const source = try std.fmt.allocPrint(gpa, "[[backend]]\naddress = \"127.0.0.1:1\"\nidentity_key = \"{s}\"\n", .{&key});
    defer gpa.free(source);
    var diag: Diagnostic = .{};
    const config = try parse(gpa, source, &diag);
    try std.testing.expectEqual(pair.public_key.toCompressedSec1(), config.backends()[0].identity_key.?.toCompressedSec1());
}

test "Iris requires managed sessions, backend identity and matching transport options" {
    const backend = "[[backend]]\naddress = \"127.0.0.1:1\"\n";
    try expectInvalid(backend ++ "transport = \"iris\"\n", "backend[0].transport: expected nethernet, raknet, iris_unix or iris_tls");
    try expectInvalid(backend ++ "iris_path = \"/tmp/test.sock\"\n", "backend[0].transport: iris_path requires iris_unix");
    try expectInvalid(backend ++ "iris_ca = \"ca.pem\"\n", "backend[0].transport: Iris TLS options require iris_tls");
    const unix = backend ++ "transport = \"iris_unix\"\niris_path = \"/run/quark.sock\"\n";
    if (@import("builtin").os.tag != .linux) {
        try expectInvalid(unix, "backend[0].transport: Iris requires Linux");
        return;
    }
    try expectInvalid(unix, "backend[0].transport: Iris requires identity_key");
    const pair = try bedwire.crypto.spki.Ecdsa.KeyPair.generateDeterministic(@splat(1));
    const key = bedwire.auth.login.encodedPublicKey(pair.public_key);
    const gpa = std.testing.allocator;
    const managed = "[auth]\nmode = \"verify\"\nkeys_file = \"keys.json\"\n[session]\nmode = \"managed\"\nproxy_key_file = \"proxy.key\"\n";
    const source = try std.fmt.allocPrint(gpa, managed ++ unix ++ "identity_key = \"{s}\"\n", .{&key});
    defer gpa.free(source);
    const mixed = try std.mem.concat(gpa, u8, &.{ source, "[[backend]]\naddress = \"127.0.0.1:19135\"\n" });
    defer gpa.free(mixed);
    try expectInvalid(mixed, "backend[1].identity_key: all backends must be pinned when using Iris");
    try expectInvalid(source[managed.len..], "backend[0].transport: Iris requires managed sessions");
    var diag: Diagnostic = .{};
    const config = try parse(gpa, source, &diag);
    try config.validate();
    try std.testing.expectEqualStrings("/run/quark.sock", config.backends()[0].irisPath());
    const tls = try std.fmt.allocPrint(gpa, managed ++ backend ++ "identity_key = \"{s}\"\ntransport = \"iris_tls\"\niris_ca = \"ca.pem\"\niris_cert = \"proxy.pem\"\niris_key = \"proxy.key\"\niris_pin = \"{s}\"\n", .{ &key, &@as([64]u8, @splat('a')) });
    defer gpa.free(tls);
    try expectInvalid(tls[0..std.mem.indexOf(u8, tls, "iris_pin").?], "backend[0].transport: iris_tls requires iris_ca, iris_cert, iris_key and iris_pin");
    const secure = try parse(gpa, tls, &diag);
    try secure.validate();
    const first = &secure.backends()[0];
    try std.testing.expectEqualStrings("ca.pem", first.irisCa());
    try std.testing.expectEqualStrings("proxy.pem", first.irisCert());
    try std.testing.expectEqualStrings("proxy.key", first.irisKey());
    try std.testing.expectEqual(@as([32]u8, @splat(0xaa)), first.iris_pin);
}

test "RakNet requires managed sessions and guards its backend options" {
    const managed = "[auth]\nmode = \"verify\"\nkeys_file = \"keys.json\"\n[session]\nmode = \"managed\"\nproxy_key_file = \"proxy.key\"\n";
    const listener = "[raknet]\nbind = \"0.0.0.0:19132\"\nmax_handshakes_per_second_per_ip = 5\n";
    const backend = "[[backend]]\naddress = \"127.0.0.1:1\"\n";
    const raknet = backend ++ "transport = \"raknet\"\n";
    try expectInvalid(listener ++ backend, "raknet.bind: RakNet players require managed sessions");
    try expectInvalid(raknet, "backend[0].transport: RakNet requires managed sessions");
    try expectInvalid(managed ++ "[raknet]\nport = 1\n" ++ backend, "raknet.port: unknown key");
    try expectInvalid(managed ++ "[raknet]\nmax_handshakes_per_second_per_ip = 0\n" ++ backend, "raknet.max_handshakes_per_second_per_ip: must be between 1 and 100000");
    try expectInvalid(managed ++ backend ++ "encryption = false\n", "backend[0].encryption: only RakNet backends have this setting");
    try expectInvalid(managed ++ raknet ++ "encryption = 1\n", "backend[0].encryption: expected true or false");

    const pair = try bedwire.crypto.spki.Ecdsa.KeyPair.generateDeterministic(@splat(1));
    const pinned = try std.fmt.allocPrint(std.testing.allocator, managed ++ raknet ++ "identity_key = \"{s}\"\nencryption = false\n", .{&bedwire.auth.login.encodedPublicKey(pair.public_key)});
    defer std.testing.allocator.free(pinned);
    try expectInvalid(pinned, "backend[0].encryption: a pinned identity_key can only be checked with encryption");

    var diag: Diagnostic = .{};
    const backends = raknet ++ "[[backend]]\naddress = \"127.0.0.1:2\"\ntransport = \"raknet\"\nencryption = false\n[[backend]]\naddress = \"127.0.0.1:3\"\n";
    const config = try parse(std.testing.allocator, managed ++ listener ++ backends, &diag);
    try config.validate();
    try std.testing.expectEqual(@as(u16, 19132), config.raknet_bind.?.getPort());
    try std.testing.expectEqual(@as(u32, 5), config.raknet_handshakes_per_second_per_ip);
    try std.testing.expect(config.usesRakNet());
    try std.testing.expect(config.backends()[0].transport == .raknet and config.backends()[0].encryption);
    try std.testing.expect(config.backends()[1].transport == .raknet and !config.backends()[1].encryption);
    try std.testing.expect(config.backends()[2].transport == .nethernet);
}

test "syntax errors report a position" {
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.InvalidSyntax, parse(std.testing.allocator, "[server]\nbind = \n", &diag));
    try std.testing.expectEqual(@as(usize, 2), diag.line);
    try std.testing.expect(diag.column != 0);
}

test "routing, operators and backend redirects are read and checked against the backends" {
    var diag: Diagnostic = .{};
    const config = try parse(std.testing.allocator,
        \\[routing]
        \\join = ["b", "a"]
        \\fallback = ["c"]
        \\balance = "least_players"
        \\[commands]
        \\operators = ["2535400000000001", "2535400000000001"]
        \\[transfer]
        \\external = true
        \\[[backend]]
        \\name = "a"
        \\address = "127.0.0.1:1"
        \\max_players = 5
        \\[[backend]]
        \\name = "b"
        \\address = "127.0.0.1:2"
        \\draining = true
        \\[[backend]]
        \\name = "c"
        \\address = "127.0.0.1:3"
    , &diag);
    try std.testing.expectEqualSlices(Backend.Id, &.{ .of(1), .of(0) }, config.joinBackends());
    try std.testing.expectEqualSlices(Backend.Id, &.{.of(2)}, config.fallbackBackends());
    try std.testing.expectEqual(Config.Balance.least_players, config.balance);
    try std.testing.expectEqualSlices(u64, &.{2535400000000001}, config.operators());
    try std.testing.expect(config.external_transfers);
    try std.testing.expectEqual(@as(u32, 5), config.backends()[0].max_players);
    try std.testing.expect(config.backends()[1].draining);

    const backends = "[[backend]]\nname = \"a\"\naddress = \"127.0.0.1:1\"\n";
    try expectInvalid("[routing]\njoin = [\"missing\"]\n" ++ backends, "routing.join: no [[backend]] is named \"missing\"");
    try expectInvalid("[routing]\njoin = [\"a\"]\nfallback = [\"a\"]\n" ++ backends, "routing.fallback: \"a\" is listed more than once in join and fallback");
    try expectInvalid("[routing]\njoin = []\n" ++ backends, "routing.join: needs at least one backend");
    try expectInvalid("[routing]\nbalance = \"random\"\n" ++ backends, "routing.balance: expected \"round_robin\", \"least_players\" or \"first\", got \"random\"");
    try expectInvalid("[commands]\noperators = [\"Steve\"]\n" ++ backends, "commands.operators: \"Steve\" isn't a XUID; operators are listed by XUID, not name");
    try std.testing.expectEqualSlices(Backend.Id, &.{.of(0)}, (try parse(std.testing.allocator, backends, &diag)).joinBackends());
}

test "invalid values name the offending key" {
    const backend = "[[backend]]\naddress = \"127.0.0.1:1\"\n";
    try expectInvalid("", "backend: at least one [[backend]] is required");
    try expectInvalid("[nope]\n" ++ backend, "nope: unknown section");
    try expectInvalid("[server]\nport = 1\n" ++ backend, "server.port: unknown key");
    try expectInvalid("[server]\nbind = \"localhost:1\"\n" ++ backend, "server.bind: expected \"ip:port\", got \"localhost:1\"");
    try expectInvalid("[server]\nbind = 19132\n" ++ backend, "server.bind: expected a string");
    try expectInvalid("[server]\nmetrics = \"127.0.0.1:0\"\n" ++ backend, "server.metrics: needs a non-zero port, got \"127.0.0.1:0\"");
    try expectInvalid("[server]\nworkers = 0\n" ++ backend, "server.workers: must be between 1 and 64");
    try expectInvalid("[limits]\nplugin_task_threads = 65\n" ++ backend, "limits.plugin_task_threads: must be between 1 and 64");
    try expectInvalid("[limits]\nhandshake_rate_per_ip = 1\n" ++ backend, "limits.handshake_rate_per_ip: unknown key");
    try expectInvalid("[nethernet]\nsctp_recovery_profile = \"Fast\"\n" ++ backend, "nethernet.sctp_recovery_profile: expected default, balanced or fast");
    try expectInvalid("[server]\nmotd = \"MCPE;Bifrost;2193\"\n" ++ backend, "server.motd: is now just the server name, the RakNet \"MCPE;...\" form is gone");
    try expectInvalid("[nethernet]\nport_min = 50000\n" ++ backend, "nethernet.port_max: set port_min and port_max together, with port_min <= port_max");
    try expectInvalid("[nethernet]\nport_min = 50001\nport_max = 50000\n" ++ backend, "nethernet.port_max: set port_min and port_max together, with port_min <= port_max");
    try expectInvalid("[nethernet]\nice_servers = [\"http://x\"]\n" ++ backend, "nethernet.ice_servers: expected stun:, turn: or turns: URLs up to 255 bytes");
    try expectInvalid("[nethernet]\nice_bind = \"0.0.0.0:1\"\n" ++ backend, "nethernet.ice_bind: expected an IP address without a port, got \"0.0.0.0:1\"");
    try expectInvalid("[nethernet]\nadvertise_addresses = [\"203.0.113.7:19132\"]\n" ++ backend, "nethernet.advertise_addresses: expected distinct public IP addresses without a port");
    try expectInvalid("[nethernet]\nadvertise_addresses = \"203.0.113.7\"\n" ++ backend, "nethernet.advertise_addresses: expected a list of public IP addresses");
    try expectInvalid("[nethernet]\nudp_mux = 1\n" ++ backend, "nethernet.udp_mux: expected true or false");
    try expectInvalid("[nethernet]\nbackend_ice = \"unknown\"\n" ++ backend, "nethernet.backend_ice: expected shared or private");
    try expectInvalid("[nethernet]\nmax_negotiations = 0\n" ++ backend, "nethernet.max_negotiations: must be between 1 and 1024");
    try expectInvalid("[protection]\nmode = \"on\"\n" ++ backend, "protection.mode: expected \"off\", \"monitor\" or \"enforce\", got \"on\"");
    try expectInvalid("[protection]\nblock_ms = 10\n" ++ backend, "protection.block_ms: must be between 1000 and 86400000");
    try expectInvalid("[limits]\nmax_pending_logins = 0\n" ++ backend, "limits.max_pending_logins: must be between 1 and 100000");
    try expectInvalid("[server]\nmax_players = 2\nmax_players_per_ip = 3\n" ++ backend, "server.max_players_per_ip: can't be more than max_players");
    try expectInvalid("[server]\nmax_players = 0\n" ++ backend, "server.max_players: must be between 1 and 100000");
    try expectInvalid("[server]\nmotd = \"\"\n" ++ backend, "server.motd: must be 1 to 256 bytes of UTF-8");
    try expectInvalid("[limits]\nconnect_timeout_ms = \"5s\"\n" ++ backend, "limits.connect_timeout_ms: expected an integer");
    try expectInvalid("[limits]\nconnect_timeout_ms = 100\n" ++ backend, "limits.connect_timeout_ms: must be between 500 and 60000");
    try expectInvalid("[limits]\npending_bytes = 1048576\ntotal_pending_bytes = 65536\n" ++ backend, "limits.total_pending_bytes: can't be less than pending_bytes");
    try expectInvalid("[limits]\nlogin_timeout_ms = 10\n" ++ backend, "limits.login_timeout_ms: must be between 1000 and 600000");
    try expectInvalid("[limits]\nlogins_per_second = 0\n" ++ backend, "limits.logins_per_second: must be between 1 and 100000");
    try expectInvalid("server = 1\n" ++ backend, "server: expected a table");
    try expectInvalid("[[backend]]\n", "backend[0].address: is required");
    try expectInvalid("[[backend]]\naddress = \"127.0.0.1:0\"\n", "backend[0].address: needs a non-zero port, got \"127.0.0.1:0\"");
    try expectInvalid("[[backend]]\naddress = \"127.0.0.1:1\"\nweight = 1\n", "backend[0].weight: unknown key");
    try expectInvalid("[[backend]]\naddress = \"127.0.0.1:1\"\nidentity_key = \"invalid\"\n", "backend[0].identity_key: expected a base64 DER P-384 public key");
    try expectInvalid(backend ++ backend, "backend[1].address: duplicates an earlier backend");
    try expectInvalid("[[backend]]\nname = \"a b\"\naddress = \"127.0.0.1:1\"\n", "backend[0].name: must be 1 to 48 of a-z A-Z 0-9 - _ . : [ ]");
    try expectInvalid("[[backend]]\nname = 1\naddress = \"127.0.0.1:1\"\n", "backend[0].name: expected a string");
    try expectInvalid("[[backend]]\nname = \"x\"\naddress = \"127.0.0.1:1\"\n[[backend]]\nname = \"x\"\naddress = \"127.0.0.1:2\"\n", "backend[1].name: duplicates an earlier backend");
    try expectInvalid("backend = \"127.0.0.1:1\"\n", "backend: expected [[backend]] tables");
    try expectInvalid("[auth]\nmode = \"strict\"\n" ++ backend, "auth.mode: expected \"off\" or \"verify\", got \"strict\"");
    try expectInvalid("[health]\ntimeout_ms = 50\n" ++ backend, "health.timeout_ms: must be between 100 and 10000");
    try expectInvalid("[health]\ninterval_ms = 1000\ntimeout_ms = 1000\n" ++ backend, "health.timeout_ms: must be shorter than interval_ms");
    try expectInvalid("[auth]\nmode = \"verify\"\n" ++ backend, "auth.keys_file: is required when mode = \"verify\"");
}

test "auth section reads mode and keys file" {
    var diag: Diagnostic = .{};
    const config = try parse(std.testing.allocator, "[auth]\nmode = \"verify\"\nkeys_file = \"keys.json\"\n[[backend]]\naddress = \"127.0.0.1:1\"\n", &diag);
    try std.testing.expectEqual(Config.Auth.verify, config.auth);
    try std.testing.expectEqualStrings("keys.json", config.keysFile().?);
    const defaults = try parse(std.testing.allocator, "[[backend]]\naddress = \"127.0.0.1:1\"\n", &diag);
    try std.testing.expectEqual(Config.Auth.off, defaults.auth);
}

test "session section selects managed mode" {
    var diag: Diagnostic = .{};
    const backend = "[[backend]]\naddress = \"127.0.0.1:1\"\n";
    const verify = "[auth]\nmode = \"verify\"\nkeys_file = \"keys.json\"\n";
    const config = try parse(std.testing.allocator, verify ++ "[session]\nmode = \"managed\"\nproxy_key_file = \"proxy.key\"\n" ++ backend, &diag);
    try std.testing.expectEqual(Config.SessionMode.managed, config.session_mode);
    try std.testing.expectEqualStrings("proxy.key", config.proxyKeyFile().?);
    try std.testing.expectEqual(Config.SessionMode.passthrough, (try parse(std.testing.allocator, backend, &diag)).session_mode);

    try expectInvalid("[session]\nmode = \"mixed\"\n" ++ backend, "session.mode: expected \"passthrough\" or \"managed\", got \"mixed\"");
    try expectInvalid("[session]\nmode = \"managed\"\nproxy_key_file = \"k\"\n" ++ backend, "session.mode: \"managed\" needs [auth] mode = \"verify\"");
    try expectInvalid(verify ++ "[session]\nmode = \"managed\"\n" ++ backend, "session.proxy_key_file: is required when mode = \"managed\"");

    const notified = try parse(std.testing.allocator, verify ++ "[session]\nmode = \"managed\"\nproxy_key_file = \"proxy.key\"\nshutdown_notice = \"suko:shutdown\"\n" ++ backend, &diag);
    try std.testing.expectEqualStrings("suko:shutdown", notified.shutdownNotice().?);
    try std.testing.expectEqual(@as(?[]const u8, null), config.shutdownNotice());
    try expectInvalid("[session]\nshutdown_notice = \"suko:shutdown\"\n" ++ backend, "session.shutdown_notice: needs mode = \"managed\"");
    try expectInvalid("[session]\nshutdown_notice = \"a b\"\n" ++ backend, "session.shutdown_notice: must be 1 to 64 printable ASCII bytes");
    try expectInvalid("[session]\nshutdown_notice = \"\"\n" ++ backend, "session.shutdown_notice: must be 1 to 64 printable ASCII bytes");
}

test "transfer section sets the timeouts" {
    var diag: Diagnostic = .{};
    const backend = "[[backend]]\naddress = \"127.0.0.1:1\"\n";
    const config = try parse(std.testing.allocator, "[transfer]\nphase_timeout_ms = 2000\ntimeout_ms = 9000\nmax_concurrent = 8\n" ++ backend, &diag);
    try std.testing.expectEqual(@as(u32, 2000), config.transfer_phase_timeout_ms);
    try std.testing.expectEqual(@as(u32, 9000), config.transfer_timeout_ms);
    try std.testing.expectEqual(@as(u32, 8), config.max_transfers);
    try expectInvalid("[transfer]\nmax_concurrent = 0\n" ++ backend, "transfer.max_concurrent: must be between 1 and 100000");
    try expectInvalid("[transfer]\nphase_timeout_ms = 50\n" ++ backend, "transfer.phase_timeout_ms: must be between 100 and 60000");
    try expectInvalid("[transfer]\nphase_timeout_ms = 6000\ntimeout_ms = 5000\n" ++ backend, "transfer.timeout_ms: can't be shorter than phase_timeout_ms");
    try expectInvalid("[transfer]\nretries = 1\n" ++ backend, "transfer.retries: unknown key");
    try expectInvalid("[transfer]\ncontent = \"latest\"\n" ++ backend, "transfer.content: expected \"initial\" or \"match\", got \"latest\"");
    const matching = try parse(std.testing.allocator, "[transfer]\ncontent = \"match\"\n" ++ backend, &diag);
    try std.testing.expectEqual(.match, matching.content_policy);
}

test "logging section sets levels, color and the file" {
    var diag: Diagnostic = .{};
    const backend = "[[backend]]\naddress = \"127.0.0.1:1\"\n";
    const defaults = (try parse(std.testing.allocator, backend, &diag)).logSettings();
    try std.testing.expectEqual(log.Level.info, defaults.level);
    try std.testing.expect(defaults.file == null);
    const config = try parse(std.testing.allocator,
        \\[logging]
        \\level = "debug"
        \\color = "never"
        \\timestamps = false
        \\file = "logs/bifrost.log"
        \\file_level = "trace"
        \\file_max_mb = 8
        \\
    ++ backend, &diag);
    const settings = config.logSettings();
    try std.testing.expectEqual(log.Level.debug, settings.level);
    try std.testing.expectEqual(log.Color.never, settings.color);
    try std.testing.expect(!settings.timestamps);
    try std.testing.expectEqualStrings("logs/bifrost.log", settings.file.?);
    try std.testing.expectEqual(log.Level.trace, settings.file_level);
    try std.testing.expectEqual(@as(u64, 8 * 1024 * 1024), settings.file_max_bytes);
    try std.testing.expect((try parse(std.testing.allocator, "[logging]\nfile = \"\"\n" ++ backend, &diag)).logSettings().file == null);
    try expectInvalid("[logging]\nlevel = \"loud\"\n" ++ backend, "logging.level: expected \"error\", \"warn\", \"info\", \"debug\" or \"trace\", got \"loud\"");
    try expectInvalid("[logging]\ncolor = \"yes\"\n" ++ backend, "logging.color: expected \"auto\", \"always\" or \"never\", got \"yes\"");
    try expectInvalid("[logging]\nfile_max_mb = 0\n" ++ backend, "logging.file_max_mb: must be between 1 and 4096");
}

test "plugins section picks the directory and disables filename stems" {
    var diag: Diagnostic = .{};
    const backend = "[[backend]]\naddress = \"127.0.0.1:1\"\n";
    const defaults = try parse(std.testing.allocator, backend, &diag);
    try std.testing.expectEqualStrings("plugins", defaults.pluginsDir());
    try std.testing.expectEqual(@as(usize, 0), defaults.disabled_count);
    const config = try parse(std.testing.allocator, "[plugins]\ndirectory = \"mods\"\ndisabled = [\"A\", \"B\"]\n" ++ backend, &diag);
    try std.testing.expectEqualStrings("mods", config.pluginsDir());
    try std.testing.expectEqual(@as(usize, 2), config.disabled_count);
    try std.testing.expectEqualStrings("B", config.disabledPlugin(1));
    try expectInvalid("[plugins]\ndisabled = \"A\"\n" ++ backend, "plugins.disabled: expected a list of plugin filename stems");
    try expectInvalid("[plugins]\ndisabled = [1]\n" ++ backend, "plugins.disabled: expected a string");
    try expectInvalid("[plugins]\ndirectory = \"\"\n" ++ backend, "plugins.directory: must be 1 to 1024 bytes");
    try expectInvalid("[plugins]\npath = \"a.so\"\n" ++ backend, "plugins.path: unknown key");
    try expectInvalid("[[plugin]]\npath = \"plugins/a.so\"\n" ++ backend, "plugin: [[plugin]] path is gone; put native libraries with embedded manifests directly in plugins/");
}

test "loadFile reports missing and oversized files" {
    const io = std.testing.io;
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.FileNotFound, loadFile(std.testing.allocator, io, "does-not-exist.toml", &diag));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try std.testing.allocator.alloc(u8, max_file_size + 1);
    defer std.testing.allocator.free(big);
    @memset(big, '#');
    try tmp.dir.writeFile(io, .{ .sub_path = "big.toml", .data = big });
    const path = try tmp.dir.realPathFileAlloc(io, "big.toml", std.testing.allocator);
    defer std.testing.allocator.free(path);
    try std.testing.expectError(error.InvalidConfig, loadFile(std.testing.allocator, io, path, &diag));
}

test "parse frees everything when allocation fails" {
    const source =
        \\[server]
        \\motd = "Test"
        \\[[backend]]
        \\address = "127.0.0.1:2000"
        \\
    ;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var diag: Diagnostic = .{};
            _ = try parse(gpa, source, &diag);
        }
    }.run, .{});
}

test "config loader fuzz" {
    const corpus = [_][]const u8{
        "[[backend]]\naddress = \"127.0.0.1:19133\"\n",
        "[server]\nmax_players = 10\n[protection]\nmode = \"enforce\"\nblock_ms = 5000\n[[backend]]\nname = \"a\"\naddress = \"[::1]:1\"\n",
        "[limits]\nmax_pending_logins = 0\n",
        "[[backend]]\naddress = \"host.example:19133\"\nidentity_key = \"x\"\n[routing]\njoin = [\"a\", \"b\"]\n",
        "a = [[[[[[[[[[1]]]]]]]]]]\n",
        "[x]\n[x]\nb = \"\\u0000\"\n",
    };
    try std.testing.fuzz({}, struct {
        fn check(_: void, smith: *std.testing.Smith) !void {
            var buffer: [2048]u8 = undefined;
            const source = buffer[0..smith.slice(&buffer)];
            var diag: Diagnostic = .{};
            // Whatever the loader accepts must also pass the limits validate checks, short of the parts it leaves to startup
            if (parse(std.testing.allocator, source, &diag)) |config| {
                config.validate() catch |err| if (err == error.InvalidLimit) return err;
            } else |err| switch (err) {
                error.InvalidSyntax, error.InvalidConfig => try std.testing.expect(diag.message().len != 0),
                else => return err,
            }
        }
    }.check, .{ .corpus = &corpus });
}
