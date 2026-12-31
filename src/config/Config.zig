const std = @import("std");
const nethernet = @import("nethernet");
const SctpRecoveryProfile = @import("bedrock_protocol").packets.network_settings.SctpRecoveryProfile;
const Backend = @import("../backend/Backend.zig");
const content = @import("../content/policy.zig");
const log = @import("../log.zig");
const IpAddress = std.Io.net.IpAddress;

const Config = @This();

pub const max_backends = 64;
pub const max_workers = 64;
pub const max_motd_len = 256;
pub const max_notice_len = 64;
pub const max_ice_servers = 4;
pub const max_ice_url_len = 255;
pub const max_advertise_addresses = nethernet.advertise.maximum_addresses;
pub const max_advertise_address_len = 45;
pub const max_path_len = 1024;
pub const max_disabled_plugins = 16;
pub const max_operators = 64;
pub const max_plugin_dir_name = 255;
pub const default_plugins_dir = "plugins";
pub const min_connect_timeout_ms = 500;
pub const default_motd = "Bifrost";
pub const default_identity_file = "bifrost-identity.der";

bind: IpAddress = .{ .ip4 = .unspecified(19132) },
raknet_bind: ?IpAddress = null,
raknet_handshakes_per_second_per_ip: u32 = 20,
metrics_bind: ?IpAddress = null,
metrics_timings: bool = true,
workers: u8 = 1,
max_players: u32 = 4096,
max_players_per_ip: u32 = 0,
connect_timeout_ms: u32 = 5_000,
pending_packets: u32 = 64,
pending_bytes: u32 = 1024 * 1024,
total_pending_bytes: u64 = 256 * 1024 * 1024,
login_timeout_ms: u32 = 30_000,
resource_pack_timeout_ms: u32 = 600_000,
join_timeout_ms: u32 = 120_000,
slow_player_timeout_ms: u32 = 5_000,
logins_per_second: u32 = 100,
player_bytes_per_second: u32 = 8 * 1024 * 1024,
player_packets_per_second: u32 = 4096,
max_pending_logins: u32 = 512,
max_pending_logins_per_ip: u32 = 32,
protection: Protection = .monitor,
protection_block_ms: u32 = 60_000,
protection_recovery_ms: u32 = 30_000,
new_addresses_per_second: u32 = 8,
slow_plugin_callback_ms: u32 = 5,
plugin_task_threads: u8 = 4,
health_interval_ms: u32 = 5_000,
health_timeout_ms: u32 = 1_000,
transfer_phase_timeout_ms: u32 = 5_000,
transfer_timeout_ms: u32 = 15_000,
max_transfers: u32 = 64,
content_policy: content.Policy = .initial,
external_transfers: bool = false,
operator_storage: [max_operators]u64 = undefined,
operator_count: usize = 0,
auth: Auth = .off,
keys_refresh_hours: u32 = 12,
keys_file_storage: [max_path_len]u8 = undefined,
keys_file_len: usize = 0,
session_mode: SessionMode = .passthrough,
proxy_key_file_storage: [max_path_len]u8 = undefined,
proxy_key_file_len: usize = 0,
motd_storage: [max_motd_len]u8 = undefined,
motd_len: usize = 0,
shutdown_notice_storage: [max_notice_len]u8 = undefined,
shutdown_notice_len: usize = 0,
backend_storage: [max_backends]Backend = undefined,
backend_count: usize = 0,
join_storage: [max_backends]Backend.Id = undefined,
join_count: usize = 0,
fallback_storage: [max_backends]Backend.Id = undefined,
fallback_count: usize = 0,
balance: Balance = .round_robin,
plugins_dir_storage: [max_path_len]u8 = undefined,
plugins_dir_len: usize = 0,
disabled_storage: [max_disabled_plugins][max_plugin_dir_name]u8 = undefined,
disabled_lens: [max_disabled_plugins]u8 = undefined,
disabled_count: usize = 0,
identity_file_storage: [max_path_len]u8 = undefined,
identity_file_len: usize = 0,
// 0 lets libdatachannel use one thread per core, up to four
native_threads: u8 = 0,
port_min: u16 = 0,
port_max: u16 = 0,
ice_bind_storage: [64]u8 = undefined,
ice_bind_len: usize = 0,
ice_server_storage: [max_ice_servers][max_ice_url_len]u8 = undefined,
ice_server_lens: [max_ice_servers]u8 = undefined,
ice_server_count: usize = 0,
advertise_storage: [max_advertise_addresses][max_advertise_address_len]u8 = undefined,
advertise_lens: [max_advertise_addresses]u8 = undefined,
advertise_count: usize = 0,
udp_mux: bool = false,
private_backend_ice: bool = false,
sctp_recovery_profile: SctpRecoveryProfile = .default,
max_negotiations: u32 = 32,
max_negotiations_per_ip: u32 = 4,
max_joins_per_second: u32 = 128,
max_joins_per_second_per_ip: u32 = 4,
log_level: log.Level = .info,
log_color: log.Color = .auto,
log_timestamps: bool = true,
log_file_storage: [max_path_len]u8 = undefined,
log_file_len: usize = 0,
log_file_level: log.Level = .info,
log_file_max_mb: u32 = 16,

pub const Auth = enum {
    off,
    verify,
};

pub const Protection = enum {
    off,
    monitor,
    enforce,
};

pub const SessionMode = enum {
    passthrough,
    managed,
};

pub const Balance = enum {
    round_robin,
    least_players,
    first,
};

pub fn logSettings(self: *const Config) log.Settings {
    return .{
        .level = self.log_level,
        .color = self.log_color,
        .timestamps = self.log_timestamps,
        .file = if (self.log_file_len == 0) null else self.log_file_storage[0..self.log_file_len],
        .file_level = self.log_file_level,
        .file_max_bytes = @as(u64, self.log_file_max_mb) * 1024 * 1024,
    };
}

pub fn setLogFile(self: *Config, path: []const u8) error{InvalidPath}!void {
    if (path.len > max_path_len) return error.InvalidPath;
    @memcpy(self.log_file_storage[0..path.len], path);
    self.log_file_len = path.len;
}

pub fn keysFile(self: *const Config) ?[]const u8 {
    return if (self.keys_file_len == 0) null else self.keys_file_storage[0..self.keys_file_len];
}

pub fn setKeysFile(self: *Config, path: []const u8) error{InvalidPath}!void {
    if (path.len == 0 or path.len > max_path_len) return error.InvalidPath;
    @memcpy(self.keys_file_storage[0..path.len], path);
    self.keys_file_len = path.len;
}

pub fn proxyKeyFile(self: *const Config) ?[]const u8 {
    return if (self.proxy_key_file_len == 0) null else self.proxy_key_file_storage[0..self.proxy_key_file_len];
}

pub fn setProxyKeyFile(self: *Config, path: []const u8) error{InvalidPath}!void {
    if (path.len == 0 or path.len > max_path_len) return error.InvalidPath;
    @memcpy(self.proxy_key_file_storage[0..path.len], path);
    self.proxy_key_file_len = path.len;
}

pub fn identityFile(self: *const Config) []const u8 {
    return if (self.identity_file_len == 0) default_identity_file else self.identity_file_storage[0..self.identity_file_len];
}

pub fn setIdentityFile(self: *Config, path: []const u8) error{InvalidPath}!void {
    if (path.len == 0 or path.len > max_path_len) return error.InvalidPath;
    @memcpy(self.identity_file_storage[0..path.len], path);
    self.identity_file_len = path.len;
}

pub fn iceBind(self: *const Config) ?[]const u8 {
    return if (self.ice_bind_len == 0) null else self.ice_bind_storage[0..self.ice_bind_len];
}

pub fn setIceBind(self: *Config, address: []const u8) error{InvalidAddress}!void {
    _ = std.Io.net.IpAddress.parse(address, 0) catch return error.InvalidAddress;
    // NetherNet keeps it null-terminated
    if (address.len >= self.ice_bind_storage.len) return error.InvalidAddress;
    @memcpy(self.ice_bind_storage[0..address.len], address);
    self.ice_bind_len = address.len;
}

pub fn iceServer(self: *const Config, index: usize) []const u8 {
    return self.ice_server_storage[index][0..self.ice_server_lens[index]];
}

pub fn addIceServer(self: *Config, url: []const u8) error{ InvalidUrl, TooManyServers }!void {
    const known = std.mem.startsWith(u8, url, "stun:") or std.mem.startsWith(u8, url, "turn:") or std.mem.startsWith(u8, url, "turns:");
    if (!known or url.len > max_ice_url_len or std.mem.indexOfScalar(u8, url, 0) != null) return error.InvalidUrl;
    if (self.ice_server_count == max_ice_servers) return error.TooManyServers;
    @memcpy(self.ice_server_storage[self.ice_server_count][0..url.len], url);
    self.ice_server_lens[self.ice_server_count] = @intCast(url.len);
    self.ice_server_count += 1;
}

pub fn advertiseAddress(self: *const Config, index: usize) []const u8 {
    return self.advertise_storage[index][0..self.advertise_lens[index]];
}

pub fn addAdvertiseAddress(self: *Config, address: []const u8) error{ InvalidAddress, TooManyAddresses }!void {
    if (self.advertise_count == max_advertise_addresses) return error.TooManyAddresses;
    if (address.len > max_advertise_address_len) return error.InvalidAddress;
    var all: [max_advertise_addresses][]const u8 = undefined;
    for (all[0..self.advertise_count], 0..) |*known, i| known.* = self.advertiseAddress(i);
    all[self.advertise_count] = address;
    // NetherNet checks the list as a whole, duplicates included
    _ = nethernet.advertise.Addresses.parse(all[0 .. self.advertise_count + 1]) catch return error.InvalidAddress;
    @memcpy(self.advertise_storage[self.advertise_count][0..address.len], address);
    self.advertise_lens[self.advertise_count] = @intCast(address.len);
    self.advertise_count += 1;
}

pub fn motd(self: *const Config) []const u8 {
    return if (self.motd_len == 0) default_motd else self.motd_storage[0..self.motd_len];
}

pub fn setMotd(self: *Config, value: []const u8) error{InvalidMotd}!void {
    if (value.len == 0 or value.len > max_motd_len or !std.unicode.utf8ValidateSlice(value)) return error.InvalidMotd;
    @memcpy(self.motd_storage[0..value.len], value);
    self.motd_len = value.len;
}

/// The script message id sent to each managed player's backend right before a proxy shutdown disconnects them.
pub fn shutdownNotice(self: *const Config) ?[]const u8 {
    return if (self.shutdown_notice_len == 0) null else self.shutdown_notice_storage[0..self.shutdown_notice_len];
}

pub fn setShutdownNotice(self: *Config, value: []const u8) error{InvalidNotice}!void {
    if (value.len == 0 or value.len > max_notice_len) return error.InvalidNotice;
    for (value) |byte| if (byte <= ' ' or byte >= 0x7f) return error.InvalidNotice;
    @memcpy(self.shutdown_notice_storage[0..value.len], value);
    self.shutdown_notice_len = value.len;
}

pub fn pluginsDir(self: *const Config) []const u8 {
    return if (self.plugins_dir_len == 0) default_plugins_dir else self.plugins_dir_storage[0..self.plugins_dir_len];
}

pub fn setPluginsDir(self: *Config, path: []const u8) error{InvalidPath}!void {
    if (path.len == 0 or path.len > max_path_len) return error.InvalidPath;
    @memcpy(self.plugins_dir_storage[0..path.len], path);
    self.plugins_dir_len = path.len;
}

pub fn disabledPlugin(self: *const Config, index: usize) []const u8 {
    return self.disabled_storage[index][0..self.disabled_lens[index]];
}

pub fn disablePlugin(self: *Config, name: []const u8) error{ InvalidName, TooManyPlugins }!void {
    if (name.len == 0 or name.len > max_plugin_dir_name) return error.InvalidName;
    if (self.disabled_count == max_disabled_plugins) return error.TooManyPlugins;
    @memcpy(self.disabled_storage[self.disabled_count][0..name.len], name);
    self.disabled_lens[self.disabled_count] = @intCast(name.len);
    self.disabled_count += 1;
}

pub fn operators(self: *const Config) []const u64 {
    return self.operator_storage[0..self.operator_count];
}

/// XUIDs are the only identity Xbox verifies, so operators are listed by XUID, never by name.
pub fn addOperator(self: *Config, xuid: []const u8) error{ InvalidXuid, TooManyOperators }!void {
    if (xuid.len == 0 or xuid.len > 20) return error.InvalidXuid;
    for (xuid) |c| if (!std.ascii.isDigit(c)) return error.InvalidXuid;
    const value = std.fmt.parseInt(u64, xuid, 10) catch return error.InvalidXuid;
    if (value == 0) return error.InvalidXuid;
    if (std.mem.indexOfScalar(u64, self.operators(), value) != null) return;
    if (self.operator_count == max_operators) return error.TooManyOperators;
    self.operator_storage[self.operator_count] = value;
    self.operator_count += 1;
}

pub fn backends(self: *const Config) []const Backend {
    return self.backend_storage[0..self.backend_count];
}

pub fn findBackend(self: *const Config, name: []const u8) ?Backend.Id {
    for (self.backends(), 0..) |*backend, i| {
        if (std.mem.eql(u8, backend.name(), name)) return .of(i);
    }
    return null;
}

const every_backend = ids: {
    var ids: [max_backends]Backend.Id = undefined;
    for (&ids, 0..) |*id, i| id.* = .of(i);
    break :ids ids;
};

/// Where new players go. The first backend unless [routing] join says otherwise.
pub fn joinBackends(self: *const Config) []const Backend.Id {
    if (self.join_count == 0) return every_backend[0..@min(self.backend_count, 1)];
    return self.join_storage[0..self.join_count];
}

/// Tried in order once every join backend is down, draining or full. Without [routing], the backends after the first.
pub fn fallbackBackends(self: *const Config) []const Backend.Id {
    if (self.join_count == 0 and self.fallback_count == 0) return every_backend[@min(self.backend_count, 1)..self.backend_count];
    return self.fallback_storage[0..self.fallback_count];
}

pub const RouteError = error{ UnknownBackend, DuplicateRoute };

pub fn addJoin(self: *Config, name: []const u8) RouteError!void {
    const id = try self.routable(name);
    self.join_storage[self.join_count] = id;
    self.join_count += 1;
}

pub fn addFallback(self: *Config, name: []const u8) RouteError!void {
    const id = try self.routable(name);
    self.fallback_storage[self.fallback_count] = id;
    self.fallback_count += 1;
}

fn routable(self: *const Config, name: []const u8) RouteError!Backend.Id {
    const id = self.findBackend(name) orelse return error.UnknownBackend;
    const listed = std.mem.indexOfScalar(Backend.Id, self.join_storage[0..self.join_count], id) != null or
        std.mem.indexOfScalar(Backend.Id, self.fallback_storage[0..self.fallback_count], id) != null;
    if (listed) return error.DuplicateRoute;
    return id;
}

/// Sends new players to every backend in turn, as tests with several interchangeable backends want.
pub fn joinAll(self: *Config) void {
    for (0..self.backend_count) |i| self.join_storage[i] = .of(i);
    self.join_count = self.backend_count;
    self.fallback_count = 0;
}

pub const AddBackendError = Backend.InitError || error{ TooManyBackends, DuplicateBackend, DuplicateName };

pub fn addBackend(self: *Config, name: ?[]const u8, address: IpAddress) AddBackendError!void {
    return self.addBackendAddress(name, .{ .ip = address });
}

pub fn addBackendAddress(self: *Config, name: ?[]const u8, address: Backend.Address) AddBackendError!void {
    const backend: Backend = try .initAddress(name, address);
    for (self.backends()) |*existing| {
        if (existing.address.eql(&address)) return error.DuplicateBackend;
    }
    if (self.findBackend(backend.name()) != null) return error.DuplicateName;
    if (self.backend_count == max_backends) return error.TooManyBackends;
    self.backend_storage[self.backend_count] = backend;
    self.backend_count += 1;
}

pub fn usesIris(self: *const Config) bool {
    for (self.backends()) |*backend| if (backend.transport.isIris()) return true;
    return false;
}

/// For players or for backends. Either needs managed sessions, since only they run Bedrock's encryption.
pub fn usesRakNet(self: *const Config) bool {
    if (self.raknet_bind != null) return true;
    for (self.backends()) |*backend| if (backend.transport == .raknet) return true;
    return false;
}

pub fn validate(self: *const Config) error{ NoBackends, InvalidLimit, MissingKeysFile, InvalidTransport }!void {
    if (self.usesIris()) for (self.backends()) |*backend| {
        if (backend.identity_key == null) return error.InvalidTransport;
        if (!backend.transport.isIris()) continue;
        if (@import("builtin").os.tag != .linux or self.session_mode != .managed or self.auth != .verify)
            return error.InvalidTransport;
        if (backend.transport == .iris_unix) {
            if (!std.mem.startsWith(u8, backend.irisPath(), "/") or backend.irisPath().len > 107) return error.InvalidTransport;
        } else if (backend.address != .ip or backend.irisCa().len == 0 or backend.irisCert().len == 0 or backend.irisKey().len == 0) return error.InvalidTransport;
    };
    if (self.usesRakNet() and self.session_mode != .managed) return error.InvalidTransport;
    for (self.backends()) |*backend| if (!backend.encryption and (backend.transport != .raknet or backend.identity_key != null)) return error.InvalidTransport;
    if (self.raknet_handshakes_per_second_per_ip == 0) return error.InvalidLimit;
    if (self.backend_count == 0) return error.NoBackends;
    if (self.auth == .verify and self.keys_file_len == 0) return error.MissingKeysFile;
    if (self.workers == 0 or self.workers > max_workers) return error.InvalidLimit;
    if ((self.port_min == 0) != (self.port_max == 0) or self.port_min > self.port_max) return error.InvalidLimit;
    if (self.max_negotiations == 0 or self.max_negotiations > 1024 or self.max_negotiations_per_ip == 0) return error.InvalidLimit;
    if (self.max_players == 0 or self.connect_timeout_ms < min_connect_timeout_ms) return error.InvalidLimit;
    if (self.max_players_per_ip > self.max_players) return error.InvalidLimit;
    if (self.pending_packets == 0 or self.pending_bytes == 0 or self.total_pending_bytes < self.pending_bytes) return error.InvalidLimit;
    if (self.login_timeout_ms == 0 or self.resource_pack_timeout_ms == 0 or self.join_timeout_ms == 0 or self.slow_player_timeout_ms == 0) return error.InvalidLimit;
    if (self.logins_per_second == 0 or self.player_bytes_per_second == 0 or self.max_transfers == 0) return error.InvalidLimit;
    if (self.max_pending_logins == 0 or self.max_joins_per_second == 0 or self.max_joins_per_second_per_ip == 0) return error.InvalidLimit;
    if (self.protection_block_ms == 0 or self.protection_recovery_ms == 0 or self.new_addresses_per_second == 0) return error.InvalidLimit;
    if (self.health_timeout_ms == 0 or self.health_timeout_ms >= self.health_interval_ms) return error.InvalidLimit;
    if (self.transfer_phase_timeout_ms == 0 or self.transfer_timeout_ms < self.transfer_phase_timeout_ms) return error.InvalidLimit;
}

test "setMotd copies and bounds the value" {
    var config: Config = .{};
    try std.testing.expectEqualStrings(default_motd, config.motd());
    var source = "Lobby".*;
    try config.setMotd(&source);
    source[0] = 'X';
    try std.testing.expectEqualStrings("Lobby", config.motd());
    try std.testing.expectError(error.InvalidMotd, config.setMotd(""));
    try std.testing.expectError(error.InvalidMotd, config.setMotd(&@as([max_motd_len + 1]u8, @splat('a'))));
}

test "addBackend rejects port 0, duplicates and overflow" {
    var config: Config = .{};
    try std.testing.expectError(error.InvalidPort, config.addBackend(null, .{ .ip4 = .loopback(0) }));
    try config.addBackend(null, .{ .ip4 = .loopback(1) });
    try std.testing.expectError(error.DuplicateBackend, config.addBackend("other", .{ .ip4 = .loopback(1) }));
    for (2..max_backends + 1) |port| try config.addBackend(null, .{ .ip4 = .loopback(@intCast(port)) });
    try std.testing.expectError(error.TooManyBackends, config.addBackend(null, .{ .ip4 = .loopback(9999) }));
}

test "backends are found by name" {
    var config: Config = .{};
    try config.addBackend("lobby", .{ .ip4 = .loopback(1) });
    try config.addBackend(null, .{ .ip4 = .loopback(2) });
    try std.testing.expectError(error.DuplicateName, config.addBackend("lobby", .{ .ip4 = .loopback(3) }));
    try std.testing.expectEqual(Backend.Id.of(0), config.findBackend("lobby").?);
    try std.testing.expectEqual(Backend.Id.of(1), config.findBackend("127.0.0.1:2").?);
    try std.testing.expectEqual(@as(?Backend.Id, null), config.findBackend("missing"));
}

test "ICE settings are checked as they are set" {
    var config: Config = .{};
    try config.addIceServer("stun:stun.example.com:3478");
    try std.testing.expectEqualStrings("stun:stun.example.com:3478", config.iceServer(0));
    try std.testing.expectError(error.InvalidUrl, config.addIceServer("http://example.com"));
    for (1..max_ice_servers) |_| try config.addIceServer("turn:relay.example.com");
    try std.testing.expectError(error.TooManyServers, config.addIceServer("stun:one.more"));
    try config.setIceBind("10.0.0.2");
    try std.testing.expectError(error.InvalidAddress, config.setIceBind("not an address"));
    try config.addAdvertiseAddress("203.0.113.7");
    try config.addAdvertiseAddress("2001:db8::7");
    try std.testing.expectEqualStrings("2001:db8::7", config.advertiseAddress(1));
    for ([_][]const u8{ "203.0.113.7", "203.0.113.7:19132", "[2001:db8::8]", "0.0.0.0", "224.0.0.1", "example.com" }) |bad| {
        try std.testing.expectError(error.InvalidAddress, config.addAdvertiseAddress(bad));
    }
    try std.testing.expectEqual(@as(usize, 2), config.advertise_count);
    config.port_min = 50000;
    try std.testing.expectError(error.NoBackends, config.validate());
    try config.addBackend(null, .{ .ip4 = .loopback(1) });
    try std.testing.expectError(error.InvalidLimit, config.validate());
    config.port_max = 50100;
    try config.validate();
}
