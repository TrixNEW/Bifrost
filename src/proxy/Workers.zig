const std = @import("std");
const protocol = @import("bedrock_protocol");
const Config = @import("../config/Config.zig");
const Health = @import("../backend/Health.zig");
const NetherNet = @import("../net/NetherNet.zig");
const Listener = @import("../net/Listener.zig");
const Peer = @import("../net/Peer.zig");
const RakNet = @import("../net/RakNet.zig");
const Observer = @import("../protocol/Observer.zig");
const proxy_key = @import("../session/proxy_key.zig");
const Admission = @import("Admission.zig");
const Protection = @import("Protection.zig");
const Budget = @import("Budget.zig");
const Proxy = @import("Proxy.zig");
const Stats = @import("Stats.zig");
const Metrics = @import("Metrics.zig");
const Plugins = @import("../plugin/Plugins.zig");
const Console = @import("Console.zig");
const clock = @import("../clock.zig");

const Workers = @This();
const Log = @import("../log.zig");
const log = Log.scoped(.stats);
const console_log = Log.scoped(.console);

const report_interval_s = 60;
const protect_interval_ms = 1_000;

gpa: std.mem.Allocator,
io: std.Io,
config: Config,
admission: Admission,
budget: Budget,
health: Health,
transport: NetherNet,
listener: ?*Listener = null,
raknet: ?*RakNet.Listener = null,
proxies: []*Proxy,
next_proxy: std.atomic.Value(usize) = .init(0),
// Connections no worker had room for
dropped: std.atomic.Value(u64) = .init(0),
plugins: ?*Plugins,
auth: Observer.Auth,
metrics: ?std.Io.net.Server = null,
console: bool = false,
console_reply: Console.Reply = .{},

pub const Options = struct {
    auth: Observer.Auth = .off,
    proxy_key: ?proxy_key.Ecdsa.KeyPair = null,
    plugins: ?*Plugins = null,
    identity: NetherNet.KeyPair,
    // Checked at signaling too, so clients prove at the transport the key their Login uses
    verify_signaling: bool = false,
    console: bool = false,
};

/// The key backends see Bifrost dial with, null for the listener's own identity.
pub fn dialIdentity(io: std.Io, auth: Observer.Auth, proxy_key_pair: ?proxy_key.Ecdsa.KeyPair) ?NetherNet.KeyPair {
    if (proxy_key_pair) |key| return key;
    // Without auth nothing ties a Login to its player, so a backend must have no key to trust
    return if (auth == .off) .generate(io) else null;
}

pub fn create(gpa: std.mem.Allocator, io: std.Io, config: Config, options: Options) !*Workers {
    try config.validate();
    const self = try gpa.create(Workers);
    errdefer gpa.destroy(self);
    self.* = .{
        .gpa = gpa,
        .io = io,
        .config = config,
        .admission = try .init(gpa, io, Proxy.admissionOptions(config)),
        .budget = .init(std.math.cast(usize, config.total_pending_bytes) orelse std.math.maxInt(usize)),
        .health = undefined,
        .transport = undefined,
        .proxies = &.{},
        .plugins = options.plugins,
        .auth = options.auth,
        .console = options.console,
    };
    errdefer self.admission.deinit();
    self.admission.evictor = .{ .context = self, .evict = evict };
    if (options.plugins) |plugins| plugins.security = self.admission.security();
    var ice_servers: [Config.max_ice_servers][]const u8 = undefined;
    for (ice_servers[0..config.ice_server_count], 0..) |*url, i| url.* = config.iceServer(i);
    try self.transport.init(gpa, io, .{
        .identity = options.identity,
        .dial_identity = dialIdentity(io, options.auth, options.proxy_key),
        .issuer_keys = if (options.verify_signaling) switch (options.auth) {
            .verify => |keys| keys,
            .off => null,
        } else null,
        .connect_timeout_ms = config.connect_timeout_ms,
        .port_min = config.port_min,
        .port_max = config.port_max,
        .ice_bind = config.iceBind(),
        .ice_servers = ice_servers[0..config.ice_server_count],
        .udp_mux = config.udp_mux,
        .private_backend_ice = config.private_backend_ice,
    });
    errdefer self.transport.deinit();
    self.health = .init(self.config.backends(), config.health_interval_ms, config.health_timeout_ms);
    self.proxies = try gpa.alloc(*Proxy, config.workers);
    errdefer gpa.free(self.proxies);

    var created: usize = 0;
    errdefer for (self.proxies[0..created]) |proxy| proxy.destroy();
    for (self.proxies, 0..) |*proxy, worker| {
        proxy.* = try Proxy.create(gpa, io, config, .{
            .transport = &self.transport,
            .auth = options.auth,
            .admission = &self.admission,
            .budget = &self.budget,
            .health = &self.health,
            .proxy_key = options.proxy_key,
            .plugins = options.plugins,
            .worker = @intCast(worker),
        });
        created += 1;
    }
    self.health.iris = self.proxies[0].scheduler.iris;
    var advertised: [Config.max_advertise_addresses][]const u8 = undefined;
    for (advertised[0..config.advertise_count], 0..) |*address, i| address.* = config.advertiseAddress(i);
    self.listener = try Listener.start(gpa, io, &self.transport, config.bind, .{ .context = self, .accept = dispatch }, .{
        .max_negotiations = config.max_negotiations,
        .max_negotiations_per_ip = config.max_negotiations_per_ip,
        .max_joins_per_second = config.max_joins_per_second,
        .max_joins_per_second_per_ip = config.max_joins_per_second_per_ip,
        .advertise_addresses = advertised[0..config.advertise_count],
        .status = .{ .context = self, .get = serverStatus },
        // It only reaches the console, so only a console at trace wants it
        .trace = config.log_level == .trace,
    });
    errdefer {
        self.listener.?.destroy(gpa);
        self.listener = null;
    }
    var raknet_versions: [7]u8 = undefined;
    const adapted_versions = if (options.plugins) |plugins| plugins.raknetVersions(&raknet_versions) else raknet_versions[0..0];
    if (config.raknet_bind) |address| self.raknet = try RakNet.Listener.start(gpa, io, address, .{ .context = self, .accept = dispatch }, .{
        .max_players = config.max_players,
        .additional_versions = adapted_versions,
        .status = .{ .context = self, .get = raknetStatus },
        .handshakes_per_second_per_ip = config.raknet_handshakes_per_second_per_ip,
    });
    if (config.metrics_bind) |address| {
        self.metrics = address.listen(io, .{ .reuse_address = true }) catch |err| failed: {
            log.warn("Metrics disabled, can't serve on {f}: {t}", .{ address, err });
            break :failed null;
        };
        if (self.metrics != null and config.metrics_timings) {
            for (self.proxies) |proxy| proxy.env.timings = &proxy.timings;
        }
    }
    return self;
}

fn closeMetrics(self: *Workers) void {
    if (self.metrics) |*server| {
        server.deinit(self.io);
        self.metrics = null;
    }
}

pub fn destroy(self: *Workers) void {
    self.closeMetrics();
    if (self.listener) |listener| listener.destroy(self.gpa);
    // Links hold connections that point into the listener, so it goes last
    if (self.raknet) |raknet| raknet.stop();
    for (self.proxies) |proxy| proxy.destroy();
    if (self.raknet) |raknet| raknet.destroy();
    self.transport.deinit();
    self.admission.deinit();
    self.gpa.free(self.proxies);
    self.gpa.destroy(self);
}

pub fn localAddress(self: *const Workers) std.Io.net.IpAddress {
    return self.listener.?.localAddress();
}

// The worker with the fewest players takes the next one; a full inbox passes them on
fn dispatch(context: *anyopaque, arrival: Peer) void {
    const self: *Workers = @ptrCast(@alignCast(context));
    const first = lightest(self.proxies, self.next_proxy.fetchAdd(1, .monotonic));
    for (0..self.proxies.len) |offset| {
        self.proxies[(first + offset) % self.proxies.len].adopt(arrival) catch continue;
        return;
    }
    var peer = arrival;
    peer.destroy();
    _ = self.dropped.fetchAdd(1, .monotonic);
}

fn evict(context: *anyopaque, owner: Admission.Owner) void {
    const self: *Workers = @ptrCast(@alignCast(context));
    self.proxies[owner.worker].evict(owner.link);
}

// Ties go round robin, so equally loaded workers still take turns
fn lightest(proxies: []const *Proxy, turn: usize) usize {
    var best = turn % proxies.len;
    for (1..proxies.len) |offset| {
        const index = (turn + offset) % proxies.len;
        if (proxies[index].players.load(.monotonic) < proxies[best].players.load(.monotonic)) best = index;
    }
    return best;
}

// The server list asks for this on every refresh, from the HTTP tasks
fn serverStatus(context: ?*anyopaque) anyerror!Listener.ServerStatus {
    return status(@ptrCast(@alignCast(context.?)));
}

fn raknetStatus(context: *anyopaque) Listener.ServerStatus {
    return status(@ptrCast(@alignCast(context)));
}

// Any thread, so only atomics and what create set
fn status(self: *const Workers) Listener.ServerStatus {
    return .{
        .name = self.config.motd(),
        .protocol = protocol.protocol_version,
        .version = protocol.minecraft_version,
        .level = "Bifrost",
        .players = @min(self.health.onlinePlayers(), self.config.max_players),
        .max_players = self.config.max_players,
        .game_type = 0,
    };
}

pub fn raknetAddress(self: *const Workers) ?std.Io.net.IpAddress {
    return if (self.raknet) |raknet| raknet.localAddress() else null;
}

pub fn metricsAddress(self: *const Workers) ?std.Io.net.IpAddress {
    return if (self.metrics) |server| server.socket.address else null;
}

pub fn stop(self: *Workers) void {
    for (self.proxies) |proxy| proxy.stop();
}

pub fn run(self: *Workers) !void {
    defer self.closeMetrics();
    const tasks = try self.gpa.alloc(std.Io.Future(void), self.proxies.len);
    defer self.gpa.free(tasks);
    var started: usize = 0;
    defer for (tasks[0..started]) |*task| task.await(self.io);
    errdefer self.stop();

    // Workers start back to back, before anything else spawns, so a runtime that deals tasks out in turn
    // gives each its own executor
    for (self.proxies, tasks) |proxy, *task| {
        task.* = try self.io.concurrent(runWorker, .{ self, proxy });
        started += 1;
    }

    var health_task = try self.io.concurrent(Health.run, .{ &self.health, self.io });
    defer health_task.cancel(self.io);
    var report_task = try self.io.concurrent(report, .{self});
    defer report_task.cancel(self.io);
    var protect_task: ?std.Io.Future(void) = if (self.admission.mode != .off) try self.io.concurrent(protect, .{self}) else null;
    defer if (protect_task) |*task| task.cancel(self.io);
    var keys_task: ?std.Io.Future(void) = switch (self.auth) {
        .verify => |keys| if (keys.path != null or keys.refresh_s != 0) try self.io.concurrent(Observer.Keys.watch, .{keys}) else null,
        .off => null,
    };
    defer if (keys_task) |*task| task.cancel(self.io);
    var console_task: ?std.Io.Future(void) = if (self.console) try self.io.concurrent(readConsole, .{self}) else null;
    defer if (console_task) |*task| task.cancel(self.io);

    // Scrapes read plugin-owned counters. Join the reader before the caller unloads plugins.
    var metrics_task: ?std.Io.Future(void) = if (self.metrics != null) self.io.concurrent(serveMetrics, .{self}) catch |err| failed: {
        log.warn("Metrics disabled, can't start listener: {t}", .{err});
        self.closeMetrics();
        break :failed null;
    } else null;
    defer if (metrics_task) |*task| task.cancel(self.io);

    for (tasks) |*task| task.await(self.io);
    started = 0;
}

pub fn totals(self: *const Workers) Stats {
    var sum: Stats = .{};
    for (self.proxies) |proxy| sum.add(proxy.stats.snapshot());
    sum.sessions_rejected += self.dropped.load(.monotonic);
    return sum;
}

pub fn writeMetrics(self: *const Workers, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const totals_now = self.totals();
    try Metrics.value(w, "players_online", "gauge", "Players admitted and not yet gone.", self.admission.active.load(.monotonic));
    try Metrics.value(w, "links_active", "gauge", "Player links the workers hold.", totals_now.links_active);
    try Metrics.value(w, "sessions_accepted_total", "counter", "Players accepted.", totals_now.sessions_accepted);
    try Metrics.value(w, "sessions_rejected_total", "counter", "Players turned away.", totals_now.sessions_rejected);
    try Metrics.header(w, "messages_total", "counter", "Messages forwarded.");
    try w.print("bifrost_messages_total{{direction=\"to_backend\"}} {d}\nbifrost_messages_total{{direction=\"to_player\"}} {d}\n", .{ totals_now.messages_to_backend, totals_now.messages_to_player });
    try Metrics.header(w, "bytes_total", "counter", "Bytes forwarded.");
    try w.print("bifrost_bytes_total{{direction=\"to_backend\"}} {d}\nbifrost_bytes_total{{direction=\"to_player\"}} {d}\n", .{ totals_now.bytes_to_backend, totals_now.bytes_to_player });
    try Metrics.value(w, "managed_relayed_batches_total", "counter", "Managed batches relayed without decoding.", totals_now.managed_relayed_batches);
    try Metrics.value(w, "managed_decoded_batches_total", "counter", "Managed batches decoded.", totals_now.managed_decoded_batches);
    try Metrics.value(w, "managed_reused_batches_total", "counter", "Decoded batches forwarded without encoding them again.", totals_now.managed_reused_batches);
    try Metrics.value(w, "player_buffered_bytes", "gauge", "Bytes waiting in the data channels to players.", totals_now.player_buffered_bytes);
    try Metrics.value(w, "unreliable_dropped_total", "counter", "Unreliable messages managed sessions dropped.", totals_now.unreliable_dropped);
    try Metrics.value(w, "queued_bytes", "gauge", "Bytes held in the shared pending budget.", self.budget.used.load(.monotonic));
    try Metrics.value(w, "queued_bytes_limit", "gauge", "Size of the shared pending budget.", self.budget.limit);
    try Metrics.value(w, "queue_refusals_total", "counter", "Packets refused because the budget was full.", self.budget.refusals.load(.monotonic));
    try Metrics.value(w, "backlog_pauses_total", "counter", "Times a backend was paused for a slow player.", totals_now.backlog_pauses);
    try Metrics.value(w, "slow_players_total", "counter", "Players closed for not keeping up.", totals_now.slow_players);
    try Metrics.value(w, "player_floods_total", "counter", "Players closed for sending too much.", totals_now.player_floods);
    try Metrics.value(w, "packet_floods_total", "counter", "Players closed for sending too many packets.", totals_now.packet_floods);
    try Metrics.value(w, "adapted_sessions_total", "counter", "Sessions of another protocol that a plugin adapts.", totals_now.adapted_sessions);
    try Metrics.value(w, "adapter_failures_total", "counter", "Sessions closed because an adapter could not translate a packet.", totals_now.adapter_failures);
    try self.writeProtection(w);
    try Metrics.header(w, "login_failures_total", "counter", "Players who didn't get through login, by cause.");
    inline for (.{ "rejected", "unverifiable", "throttled", "login_timeout", "pack_timeout", "join_timeout" }, .{
        totals_now.logins_rejected, totals_now.auth_unavailable,       totals_now.logins_throttled,
        totals_now.login_timeouts,  totals_now.resource_pack_timeouts, totals_now.join_timeouts,
    }) |cause, amount| try w.print("bifrost_login_failures_total{{cause=\"" ++ cause ++ "\"}} {d}\n", .{amount});
    try Metrics.header(w, "backend_redirects_total", "counter", "Transfer packets from backends, by what Bifrost did with them.");
    try w.print("bifrost_backend_redirects_total{{result=\"proxied\"}} {d}\nbifrost_backend_redirects_total{{result=\"blocked\"}} {d}\n", .{ totals_now.backend_redirects, totals_now.redirects_blocked });
    try Metrics.value(w, "backends_connected_total", "counter", "Backend connections made.", totals_now.backends_connected);
    try Metrics.value(w, "backend_failures_total", "counter", "Backend connections that failed.", totals_now.backend_failures);
    if (self.raknet) |raknet| {
        const stats = raknet.statistics();
        try Metrics.value(w, "raknet_sessions", "gauge", "RakNet sessions open, handshakes included.", stats.active_sessions);
        try Metrics.value(w, "raknet_memory_bytes", "gauge", "Memory the RakNet sessions hold.", stats.session_memory_bytes);
        try Metrics.value(w, "raknet_handshakes_total", "counter", "RakNet connections made.", stats.handshakes_completed);
        try Metrics.value(w, "raknet_handshakes_rejected_total", "counter", "RakNet connection attempts refused.", stats.handshakes_rejected);
        try Metrics.value(w, "raknet_retransmitted_datagrams_total", "counter", "RakNet datagrams sent again.", stats.retransmitted_datagrams);
        try Metrics.value(w, "raknet_malformed_datagrams_total", "counter", "RakNet datagrams that made no sense.", stats.malformed_datagrams);
        try Metrics.value(w, "raknet_dropped_datagrams_total", "counter", "RakNet datagrams dropped by a limit.", stats.dropped_datagrams);
    }
    try Metrics.header(w, "backend_up", "gauge", "1 if the last health check passed.");
    for (self.health.backends, 0..) |*backend, i| {
        try w.writeAll("bifrost_backend_up{backend=\"");
        try Metrics.label(w, backend.name());
        try w.print("\"}} {d}\n", .{@intFromBool(self.health.status(.of(i)) == .healthy)});
    }
    try Metrics.header(w, "backend_players", "gauge", "Players this proxy has on each backend, transfers in progress included.");
    for (self.health.backends, 0..) |*backend, i| {
        try w.writeAll("bifrost_backend_players{backend=\"");
        try Metrics.label(w, backend.name());
        try w.print("\"}} {d}\n", .{self.health.proxied(.of(i))});
    }
    try Metrics.header(w, "backend_draining", "gauge", "1 while a backend takes no new players or transfers.");
    for (self.health.backends, 0..) |*backend, i| {
        try w.writeAll("bifrost_backend_draining{backend=\"");
        try Metrics.label(w, backend.name());
        try w.print("\"}} {d}\n", .{@intFromBool(self.health.isDraining(.of(i)))});
    }
    try Metrics.value(w, "transfers_started_total", "counter", "Transfers started.", totals_now.transfers_started);
    try Metrics.value(w, "transfers_committed_total", "counter", "Transfers that finished.", totals_now.transfers_committed);
    try Metrics.value(w, "transfers_failed_total", "counter", "Transfers that failed or timed out.", totals_now.transfers_failed_before_commit + totals_now.transfers_failed_after_commit + totals_now.transfers_timed_out);
    if (self.metrics != null and self.config.metrics_timings) {
        var timings: Metrics.Timings = .{};
        for (self.proxies) |proxy| timings.add(&proxy.timings);
        try Metrics.histogram(w, "turn_seconds", "Time each worker turn spends working.", &timings.turn);
        try Metrics.histogram(w, "backend_dial_seconds", "Time to connect a player to a backend.", &timings.dial);
        try Metrics.histogram(w, "transfer_seconds", "Time from transfer start to commit.", &timings.transfer);
    }
    const plugins = self.plugins orelse return;
    try Metrics.header(w, "plugin_calls_total", "counter", "Plugin callbacks run.");
    for (plugins.loaded.items, 0..) |loaded, i| try pluginLine(w, "plugin_calls_total", loaded.label(), plugins.totals(i).calls);
    try Metrics.header(w, "plugin_errors_total", "counter", "Plugin callbacks that failed.");
    for (plugins.loaded.items, 0..) |loaded, i| try pluginLine(w, "plugin_errors_total", loaded.label(), plugins.totals(i).errors);
    try Metrics.header(w, "plugin_seconds_total", "counter", "Time spent in plugin callbacks.");
    for (plugins.loaded.items, 0..) |loaded, i| try pluginLine(w, "plugin_seconds_total", loaded.label(), @as(f64, @floatFromInt(plugins.totals(i).total_ns)) / std.time.ns_per_s);
    try Metrics.header(w, "plugin_max_seconds", "gauge", "Slowest plugin callback so far.");
    for (plugins.loaded.items, 0..) |loaded, i| try pluginLine(w, "plugin_max_seconds", loaded.label(), @as(f64, @floatFromInt(plugins.totals(i).max_ns)) / std.time.ns_per_s);
}

fn writeProtection(self: *const Workers, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const admission = &self.admission;
    const counters = &admission.counters;
    try Metrics.value(w, "protection_level", "gauge", "0 normal, 1 elevated, 2 severe.", @backingInt(admission.level.load(.monotonic)));
    try Metrics.value(w, "pending_logins", "gauge", "Sessions not yet through login.", admission.pending.load(.monotonic));
    try Metrics.value(w, "pending_logins_limit", "gauge", "Sessions that may be logging in at once.", admission.pending_limit);
    try Metrics.value(w, "blocked_addresses", "gauge", "Addresses refused for repeated failed logins.", admission.census.blocked.load(.monotonic));
    try Metrics.value(w, "tracked_addresses", "gauge", "Addresses with an abuse score.", admission.census.tracked.load(.monotonic));
    try Metrics.header(w, "admission_refusals_total", "counter", "Connections refused before a session was set up, by reason.");
    for (std.enums.values(Admission.Reason)) |reason| try w.print("bifrost_admission_refusals_total{{reason=\"{t}\"}} {d}\n", .{ reason, counters.refused.getPtrConst(reason).load(.monotonic) });
    try Metrics.value(w, "protection_would_refuse_total", "counter", "Connections monitor mode let through that enforce mode would refuse.", counters.would_refuse.load(.monotonic));
    try Metrics.header(w, "unverified_sessions_total", "counter", "Sessions that ended before login, by how.");
    try w.print("bifrost_unverified_sessions_total{{outcome=\"incomplete\"}} {d}\nbifrost_unverified_sessions_total{{outcome=\"failed\"}} {d}\n", .{ counters.incomplete.load(.monotonic), counters.failed.load(.monotonic) });
    try Metrics.value(w, "displaced_sessions_total", "counter", "Sessions ended because their account logged in again.", counters.displaced.load(.monotonic));
    const listener = self.listener orelse return;
    const signaling = listener.metrics();
    try Metrics.header(w, "signaling_rejections_total", "counter", "NetherNet join requests turned away, by reason.");
    for (std.enums.values(Listener.Rejection), signaling.rejections.values) |reason, amount| try w.print("bifrost_signaling_rejections_total{{reason=\"{t}\"}} {d}\n", .{ reason, amount });
}

fn pluginLine(w: *std.Io.Writer, name: []const u8, plugin: []const u8, amount: anytype) !void {
    try w.print("bifrost_{s}{{plugin=\"", .{name});
    try Metrics.label(w, plugin);
    try w.print("\"}} {d}\n", .{amount});
}

// An idle proxy only reports at debug, so a quiet server's log stays quiet
fn report(self: *Workers) void {
    var last_accepted: u64 = 0;
    while (true) {
        self.io.sleep(.fromSeconds(report_interval_s), .awake) catch return;
        const totals_now = self.totals();
        const online = self.admission.active.load(.monotonic);
        const level: Log.Level = if (online != 0 or totals_now.sessions_accepted != last_accepted) .info else .debug;
        last_accepted = totals_now.sessions_accepted;
        if (!Log.enabled(level)) continue;
        const format = "{d} online, {d} joined, {d}/{d} backends up, {d} backend failures, {Bi:.1} to backends, {Bi:.1} to players";
        const args = .{
            online,
            totals_now.sessions_accepted,
            self.health.healthyCount(),
            self.health.backends.len,
            totals_now.backend_failures,
            totals_now.bytes_to_backend,
            totals_now.bytes_to_player,
        };
        if (level == .info) log.info(format, args) else log.debug(format, args);
        const timeouts = totals_now.login_timeouts + totals_now.resource_pack_timeouts + totals_now.join_timeouts;
        const refusals = self.budget.refusals.load(.monotonic);
        if (timeouts + totals_now.logins_throttled + totals_now.player_floods + totals_now.slow_players + refusals + totals_now.sessions_rejected == 0) continue;
        const problems = "{d} rejected, {d} timed out, {d} logins throttled, {d} floods, {d} too slow, {d} queue refusals, {Bi:.1} queued";
        const counts = .{
            totals_now.sessions_rejected,
            timeouts,
            totals_now.logins_throttled,
            totals_now.player_floods,
            totals_now.slow_players,
            refusals,
            self.budget.used.load(.monotonic),
        };
        if (level == .info) log.info(problems, counts) else log.debug(problems, counts);
    }
}

const Signals = struct {
    at_us: u64,
    attempts: u64,
    passed: u64,
    failures: u64,
    rejections: u64,
    busy_us: [Config.max_workers]u64 = @splat(0),
};

fn signals(self: *Workers) Signals {
    const counters = &self.admission.counters;
    var refused: u64 = 0;
    for (std.enums.values(Admission.Reason)) |reason| refused += counters.refused.getPtrConst(reason).load(.monotonic);
    var rejections: u64 = 0;
    if (self.listener) |listener| {
        const signaling = listener.metrics();
        // Players closing the game mid-join are common and harmless
        for (std.enums.values(Listener.Rejection), signaling.rejections.values) |reason, amount| {
            if (reason != .closed) rejections += amount;
        }
    }
    var result: Signals = .{
        .at_us = clock.ns(self.io) / std.time.ns_per_us,
        .attempts = counters.admitted.load(.monotonic) + refused,
        .passed = counters.passed.load(.monotonic),
        .failures = counters.incomplete.load(.monotonic) + counters.failed.load(.monotonic),
        .rejections = rejections,
    };
    for (self.proxies, 0..) |proxy, i| result.busy_us[i] = @atomicLoad(u64, &proxy.stats.busy_us, .monotonic);
    return result;
}

fn permille(part: u64, whole: u64) u32 {
    return @intCast(@min(1000, part * 1000 / @max(whole, 1)));
}

fn protect(self: *Workers) void {
    var protection: Protection = .{ .recovery_ms = self.config.protection_recovery_ms };
    var last = self.signals();
    while (true) {
        self.io.sleep(.fromMilliseconds(protect_interval_ms), .awake) catch return;
        const now = self.signals();
        const elapsed_us = @max(1, now.at_us -| last.at_us);
        const per_second = struct {
            fn of(delta: u64, us: u64) u64 {
                return delta * std.time.us_per_s / us;
            }
        }.of;
        var busy: u32 = 0;
        for (0..self.proxies.len) |i| busy = @max(busy, permille(now.busy_us[i] -| last.busy_us[i], elapsed_us));
        const sample: Protection.Sample = .{
            .attempts = per_second(now.attempts -| last.attempts, elapsed_us),
            .passed = per_second(now.passed -| last.passed, elapsed_us),
            .failures = per_second(now.failures -| last.failures, elapsed_us),
            .signaling_rejections = per_second(now.rejections -| last.rejections, elapsed_us),
            .pending = permille(self.admission.pending.load(.monotonic), self.admission.pending_limit),
            .busy = busy,
            .queued = permille(self.budget.used.load(.monotonic), self.budget.limit),
        };
        last = now;
        const now_ms = now.at_us / std.time.us_per_ms;
        self.admission.refresh(self.io, now_ms);
        const change = protection.update(sample, now_ms) orelse continue;
        self.admission.cause.store(change.cause, .monotonic);
        self.admission.level.store(change.level, .monotonic);
        const monitor = if (self.admission.mode == .monitor) ", monitoring only" else "";
        if (@backingInt(change.level) > @backingInt(change.previous)) {
            log.warn("Protection {t} ({t}{s}): {d}/{d} logging in, {d} joins, {d} failed and {d} passed logins a second, busiest worker {d}%", .{
                change.level, change.cause, monitor, self.admission.pending.load(.monotonic), self.admission.pending_limit, sample.attempts, sample.failures, sample.passed, sample.busy / 10,
            });
        } else log.info("Protection eased to {t}{s}", .{ change.level, monitor });
    }
}

fn serveMetrics(self: *Workers) void {
    Metrics.serve(self.io, self.gpa, &self.metrics.?, self);
}

fn readConsole(self: *Workers) void {
    Console.read(self.io, self, command);
}

fn command(self: *Workers, line: []const u8) error{Canceled}!void {
    const result = Console.parse(line) catch |err| return console_log.warn("\"{s}\": {s}, type help for the commands", .{
        line,
        if (err == error.UnknownCommand) "unknown command" else "wrong arguments",
    });
    const parsed = result orelse return;
    switch (parsed) {
        .help => {
            var lines = std.mem.splitScalar(u8, Console.help, '\n');
            while (lines.next()) |text| console_log.info("{s}", .{text});
        },
        .status => self.logStatus(),
        .players => {
            const found = try self.ask(.init(.list, "", "", &self.console_reply));
            console_log.info("{d} online", .{found});
        },
        .find => |player| if (try self.ask(.init(.find, player, "", &self.console_reply)) == 0) console_log.info("Nobody named {s} is online", .{player}),
        .kick => |args| if (try self.ask(.init(.kick, args.player, args.reason, &self.console_reply)) == 0) console_log.info("Nobody named {s} is online", .{args.player}),
        .send => |args| {
            const target = self.config.findBackend(args.backend) orelse return console_log.warn("No backend is named {s}", .{args.backend});
            var request: Console.Request = .init(.send, args.player, "", &self.console_reply);
            request.backend = @intCast(target.index());
            if (try self.ask(request) == 0) console_log.info("Nobody named {s} is online", .{args.player});
        },
        .drain, .undrain => |name| {
            const target = self.config.findBackend(name) orelse return console_log.warn("No backend is named {s}", .{name});
            const draining = parsed == .drain;
            if (!self.health.setDraining(target, draining)) return console_log.info("{s} already {s}", .{ name, if (draining) "drains" else "takes players" });
            if (draining)
                console_log.info("{s} takes no new players or transfers; its {d} stay", .{ name, self.health.proxied(target) })
            else
                console_log.info("{s} takes players again", .{name});
        },
        .log => |level| {
            Log.setConsoleLevel(level);
            console_log.info("Console logs at {t} and above", .{level});
        },
        .stop => {
            console_log.info("Stopping", .{});
            self.stop();
            return error.Canceled;
        },
    }
}

fn ask(self: *Workers, request: Console.Request) error{Canceled}!u32 {
    self.console_reply.reset(@intCast(self.proxies.len));
    for (self.proxies) |proxy| if (!proxy.ask(request)) self.console_reply.finish(self.io, 0);
    try self.console_reply.done.wait(self.io);
    return self.console_reply.found.load(.monotonic);
}

fn logStatus(self: *Workers) void {
    console_log.info("{d} online, {d}/{d} backends up", .{ self.admission.active.load(.monotonic), self.health.healthyCount(), self.health.backends.len });
    for (self.health.backends, 0..) |*backend, i| {
        const id: @import("../backend/Backend.zig").Id = .of(i);
        console_log.info("{f}: {s}{s}, {d} from this proxy, {d} reported", .{
            backend.*,
            switch (self.health.status(id)) {
                .unknown => "not checked yet",
                .healthy => "up",
                .unhealthy => "down",
            },
            if (self.health.isDraining(id)) ", draining" else "",
            self.health.proxied(id),
            self.health.entries[i].players.load(.monotonic),
        });
    }
}

fn runWorker(self: *Workers, proxy: *Proxy) void {
    proxy.run();
    self.stop();
}

test "new players go to the lightest worker, in turn when workers are level" {
    var config: Config = .{ .bind = .{ .ip4 = .loopback(0) }, .max_players = 8 };
    try config.addBackend(null, .{ .ip4 = .loopback(9) });
    var transport: NetherNet = undefined;
    var proxies: [3]*Proxy = undefined;
    var created: usize = 0;
    defer for (proxies[0..created]) |proxy| proxy.destroy();
    for (&proxies) |*proxy| {
        proxy.* = try Proxy.create(std.testing.allocator, std.testing.io, config, .{ .transport = &transport });
        created += 1;
    }
    for (0..6) |turn| try std.testing.expectEqual(turn % 3, lightest(&proxies, turn));
    for (proxies, [_]u32{ 5, 2, 2 }) |proxy, players| proxy.players.store(players, .monotonic);
    try std.testing.expectEqual(@as(usize, 1), lightest(&proxies, 0));
    try std.testing.expectEqual(@as(usize, 1), lightest(&proxies, 1));
    try std.testing.expectEqual(@as(usize, 2), lightest(&proxies, 2));
    proxies[2].players.store(1, .monotonic);
    for (0..3) |turn| try std.testing.expectEqual(@as(usize, 2), lightest(&proxies, turn));
}
