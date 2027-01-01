const std = @import("std");
const builtin = @import("builtin");
const zio = @import("zio");
const bifrost = @import("bifrost");

const log = bifrost.log.scoped(.server);
const config_log = bifrost.log.scoped(.config);
const net_log = bifrost.log.scoped(.network);

pub const std_options_debug_io = zio.debug_io;
// Plugin calls keep their context per thread, so a task must never move to another executor mid-call
pub const zio_options: zio.Options = .{ .scheduling = .pinned };
pub const std_options: std.Options = .{
    .logFn = bifrost.log.logFn,
    // Everything reaches logFn, which filters by the [logging] levels at runtime
    .log_level = .debug,
    .log_scope_levels = &.{.{ .scope = .zio, .level = .info }},
};

const config_path = "config/bifrost.toml";

pub fn main(init: std.process.Init) !void {
    const console = stdinOpen();
    const started = std.Io.Clock.awake.now(init.io);
    bifrost.tuneAllocator();
    log.info("Starting Bifrost {s}", .{bifrost.version});
    const config = loadConfig(init);
    const log_settings = config.logSettings();
    bifrost.log.configure(log_settings) catch |err| {
        var console_only = log_settings;
        console_only.file = null;
        bifrost.log.configure(console_only) catch unreachable;
        config_log.err("Can't open log file {s}: {t}; logging to the console only", .{ log_settings.file.?, err });
    };
    defer bifrost.log.deinit();
    // Prints straight to the console, so only a console at trace turns it on
    if (log_settings.level == .trace) bifrost.enableNativeTrace();

    waitForEntropy(init.io);
    // Tundra aliases and other local names must follow the system's name service configuration.
    const rt = try zio.Runtime.init(init.gpa, .{ .executors = .exact(config.workers), .dns = .{ .custom_resolver = false } });
    defer rt.deinit();

    // Reloaded on the runtime's tasks, so they use its io
    var keys: ?bifrost.Keys = if (config.keysFile()) |keys_path| bifrost.Keys.load(init.gpa, rt.io(), keys_path) catch |err|
        fatal("Can't load auth keys {s}: {t}", .{ keys_path, err }) else null;
    defer if (keys) |*set| set.deinit();
    if (keys) |*set| set.refresh_s = @as(u64, config.keys_refresh_hours) * std.time.s_per_hour;
    const auth: bifrost.Auth = switch (config.auth) {
        .off => .off,
        .verify => .{ .verify = &keys.? },
    };

    const proxy_key = switch (config.session_mode) {
        .passthrough => null,
        .managed => bifrost.loadProxyKey(init.io, config.proxyKeyFile().?) catch |err|
            fatal("Can't load proxy key {s}: {t}", .{ config.proxyKeyFile().?, err }),
    };
    if (config.auth == .off) config_log.warn("Auth is off: logins aren't verified, and NetherNet has no Minecraft encryption, so a captured login can be replayed", .{});
    for (config.backends()) |*backend| {
        if (!backend.encryption)
            config_log.warn("Backend {s} runs without encryption, so keep the network to {f} private", .{ backend.name(), backend.address });
        const local = switch (backend.address) {
            .ip => |ip| bifrost.Admission.loopback(ip),
            .hostname => false,
        };
        if (backend.identity_key == null and backend.encryption and !local)
            config_log.warn("Backend {s} has no identity_key, so logins go to whoever answers at {f} without checking it is the backend", .{ backend.name(), backend.address });
    }

    // Players confirm this key once, so it has to survive restarts
    const identity = bifrost.loadIdentity(init.io, init.gpa, config.identityFile()) catch |err|
        fatal("Can't load NetherNet identity {s}: {t}", .{ config.identityFile(), err });
    for ([_]?[]const u8{ config.proxyKeyFile(), config.identityFile() }) |key_file| {
        const path = key_file orelse continue;
        if (bifrost.exposedKeyMode(init.io, path)) |mode|
            config_log.warn("{s} has mode {o:0>3}, so other accounts can read this private key; run chmod 600 {s}", .{ path, mode, path });
    }
    if (config.auth == .verify) {
        const key = bifrost.proxyKeyText(proxy_key orelse identity);
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&key, &digest, .{});
        config_log.info("Proxy key fingerprint {x}; backends must trust it (full key at debug level)", .{digest[0..8]});
        config_log.debug("Proxy key {s}", .{&key});
    } else config_log.debug("Backends see a throwaway proxy key while auth is off", .{});
    if (config.native_threads != 0) bifrost.setNativeThreads(config.native_threads) catch |err|
        fatal("Can't use {d} NetherNet threads: {t}", .{ config.native_threads, err });

    var plugins: bifrost.Plugins = try .init(init.gpa, config.backends(), .{
        .workers = config.workers,
        .packets = config.session_mode == .managed,
        .slow_callback_ns = @as(u64, config.slow_plugin_callback_ms) * std.time.ns_per_ms,
        .task_threads = config.plugin_task_threads,
        .operators = config.operators(),
    });
    defer plugins.deinit();
    var disabled: [bifrost.Config.max_disabled_plugins][]const u8 = undefined;
    for (disabled[0..config.disabled_count], 0..) |*name, i| name.* = config.disabledPlugin(i);
    bifrost.Plugins.Package.discover(&plugins, init.io, config.pluginsDir(), disabled[0..config.disabled_count]) catch |err| {
        log.err("Can't load plugins from {s}: {t}", .{ config.pluginsDir(), err });
        plugins.unload();
        std.process.exit(1);
    };

    const workers = bifrost.Workers.create(init.gpa, rt.io(), config, .{
        .auth = auth,
        .proxy_key = proxy_key,
        // Without plugins there are no handles to keep, events to queue or packet tables to check
        .plugins = if (plugins.loaded.items.len != 0) &plugins else null,
        .identity = identity,
        .verify_signaling = true,
        .console = console,
    }) catch |err| {
        if (config.raknet_bind) |raknet_bind|
            net_log.err("Can't listen on {f} (TCP) and {f} (UDP, RakNet): {t}{s}", .{ config.bind, raknet_bind, err, if (err == error.AddressInUse) " (is another server using a port?)" else "" })
        else
            net_log.err("Can't listen on {f}: {t}{s}", .{ config.bind, err, if (err == error.AddressInUse) " (is another server using the port?)" else "" });
        plugins.unload();
        std.process.exit(1);
    };
    defer workers.destroy();
    defer plugins.unload();

    var signals = try rt.spawn(stopOnSignal, .{workers});
    defer signals.cancel();

    net_log.info("NetherNet listening on {f}", .{workers.localAddress()});
    if (workers.raknetAddress()) |address| net_log.info("RakNet listening on {f}", .{address});
    log.info("Bifrost ready in {f} ({d} worker{s}, {d} backend{s})", .{
        bifrost.log.elapsed(sinceMs(init.io, started)),
        config.workers,
        plural(config.workers),
        config.backends().len,
        plural(config.backends().len),
    });
    try workers.run();
    const totals = workers.totals();
    log.info("Stopped after {f}, {d} connection{s} served", .{ bifrost.log.elapsed(sinceMs(init.io, started)), totals.sessions_accepted, plural(totals.sessions_accepted) });
}

// Started with stdin closed, the next file or socket opened takes fd 0, and the console would read it
fn stdinOpen() bool {
    if (builtin.os.tag == .windows) return true;
    return std.c.fcntl(0, std.c.F.GETFD) != -1;
}

fn loadConfig(init: std.process.Init) bifrost.Config {
    var diag: bifrost.Diagnostic = .{};
    const config = bifrost.loadConfig(init.gpa, init.io, config_path, &diag) catch |err| switch (err) {
        error.FileNotFound => {
            config_log.info("No {s}, using the built-in defaults", .{config_path});
            return bifrost.parseConfig(init.gpa, @embedFile("default_config"), &diag) catch |default_err|
                fatal("Built-in config is invalid: {t}", .{default_err});
        },
        error.InvalidSyntax, error.InvalidConfig => fatal("{s} is invalid: {f}", .{ config_path, diag }),
        else => fatal("Can't read {s}: {t}", .{ config_path, err }),
    };
    config_log.info("Loaded {s} ({d} backend{s}, {t} sessions, auth {t})", .{ config_path, config.backends().len, plural(config.backends().len), config.session_mode, config.auth });
    return config;
}

// zio seeds every executor with a blocking getrandom, which waits until the kernel has seeded its pool. A VM
// without a hardware RNG on a kernel older than 5.4 can take hours to get there after boot
fn waitForEntropy(io: std.Io) void {
    if (builtin.os.tag != .linux) return;
    const linux = std.os.linux;
    const nonblock = 1;
    var byte: [1]u8 = undefined;
    if (linux.errno(linux.getrandom(&byte, 1, nonblock)) != .AGAIN) return;
    log.warn("Waiting for the kernel's random number generator to be seeded; give the VM a hardware RNG (virtio-rng) or run haveged or rng-tools on the host", .{});
    const waiting = std.Io.Clock.awake.now(io);
    while (linux.errno(linux.getrandom(&byte, 1, 0)) == .INTR) {}
    log.info("Random number generator seeded after {f}", .{bifrost.log.elapsed(sinceMs(io, waiting))});
}

fn sinceMs(io: std.Io, started: std.Io.Timestamp) u64 {
    return @intCast(@max(0, started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds()));
}

fn plural(count: anytype) []const u8 {
    return if (count == 1) "" else "s";
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    config_log.err(format, args);
    std.process.exit(1);
}

fn stopOnSignal(workers: *bifrost.Workers) void {
    var interrupt = zio.Signal.init(.interrupt) catch |err| return log.warn("Signal handling unavailable, Ctrl+C won't stop cleanly: {t}", .{err});
    defer interrupt.deinit();
    var terminate = zio.Signal.init(.terminate) catch |err| return log.warn("Signal handling unavailable, SIGTERM won't stop cleanly: {t}", .{err});
    defer terminate.deinit();
    const signal = zio.select(.{ .interrupt = &interrupt, .terminate = &terminate }) catch return;
    log.info("Shutting down ({t})", .{signal});
    workers.stop();
}
