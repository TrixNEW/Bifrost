const std = @import("std");
const bifrost = @import("bifrost");
const fixtures = @import("fixtures.zig");
const managed = @import("managed.zig");
const net = @import("net.zig");
const sample = @import("sample.zig");

const Running = fixtures.Running;
const Player = managed.Player;
const io = std.testing.io;
const IpAddress = std.Io.net.IpAddress;

pub const Rig = struct {
    keys: bifrost.Keys,
    a: managed.Backend,
    b: managed.Backend,
    running: Running,
    player: *Player,
    config: bifrost.Config,
    health: bifrost.Health,

    const Options = struct {
        b: managed.Backend.Mode = .normal,
        a: managed.Backend.Mode = .normal,
        player_over: net.Transport = .nethernet,
        a_over: managed.Backend.Over = .nethernet,
        b_over: managed.Backend.Over = .nethernet,
        a_content: sample.Content = .{},
        b_content: sample.Content = .{},
        deflate: bool = false,
        content_policy: @FieldType(bifrost.Config, "content_policy") = .initial,
        target: ?IpAddress = null,
        target_address: ?bifrost.Backend.Address = null,
        proxy_io: std.Io = io,
        connect_timeout_ms: u32 = fixtures.connect_timeout_ms,
        phase_timeout_ms: u32 = 5_000,
        timeout_ms: u32 = 15_000,
        cache: ?bool = null,
        allocator: std.mem.Allocator = std.testing.allocator,
        plugins: ?*bifrost.Plugins = null,
        b_name: ?[]const u8 = null,
        health: bool = false,
        max_transfers: u32 = 64,
        slow_player_timeout_ms: u32 = 5_000,
        shutdown_notice: ?[]const u8 = null,
    };

    pub fn start(self: *Rig, options: Options) !void {
        const proxy_key = try managed.proxyKey(1);
        self.keys = try managed.keySet();
        errdefer self.keys.deinit();
        try self.a.startOver(options.a_over, io, proxy_key.public_key, options.a, options.a_content);
        errdefer self.a.deinit();
        try self.b.startOver(options.b_over, io, proxy_key.public_key, options.b, options.b_content);
        errdefer self.b.deinit();
        self.a.deflate = options.deflate;
        self.b.deflate = options.deflate;
        var proxy_config = try managed.config(&.{ self.a.address(), options.target orelse self.b.address() });
        proxy_config.connect_timeout_ms = options.connect_timeout_ms;
        proxy_config.transfer_phase_timeout_ms = options.phase_timeout_ms;
        proxy_config.transfer_timeout_ms = options.timeout_ms;
        proxy_config.content_policy = options.content_policy;
        proxy_config.max_transfers = options.max_transfers;
        proxy_config.slow_player_timeout_ms = options.slow_player_timeout_ms;
        if (options.shutdown_notice) |id| try proxy_config.setShutdownNotice(id);
        if (options.b_name != null or options.target_address != null) {
            const address = options.target_address orelse proxy_config.backend_storage[1].address;
            proxy_config.backend_storage[1] = try .initAddress(options.b_name, address);
        }
        for (proxy_config.backend_storage[0..2], [_]managed.Backend.Over{ options.a_over, options.b_over }) |*backend, over| {
            if (over == .nethernet) continue;
            backend.transport = .raknet;
            backend.encryption = over == .raknet;
        }
        if (options.player_over == .raknet) proxy_config.raknet_bind = net.loopback;
        self.config = proxy_config;
        self.health = .init(self.config.backends(), 60_000, 100);
        try self.running.startWith(options.proxy_io, options.allocator, proxy_config, .{
            .auth = .{ .verify = &self.keys },
            .proxy_key = proxy_key,
            .plugins = options.plugins,
            .health = if (options.health) &self.health else null,
        });
        errdefer self.running.deinit();
        self.player = switch (options.player_over) {
            .nethernet => try Player.connect(io, self.running.address(), 2),
            .raknet => try Player.connectOver(.raknet, io, self.running.raknetAddress(), 2, managed.limits),
        };
        errdefer self.player.destroy();
        try self.player.login("Steve", "2535400000000001");
        if (options.cache) |supported| {
            var buffer: [8]u8 = undefined;
            try self.player.send(&.{try sample.typedPacket(&buffer, .{ .client_cache_status = .{ .is_cache_supported = supported } })});
        }
        try self.player.spawn();
        // Waits until the proxy has the player in game
        if (options.a != .chatter) try self.expectOn(&self.a);
    }

    pub fn deinit(self: *Rig) void {
        self.player.destroy();
        self.running.deinit();
        self.b.deinit();
        self.a.deinit();
        self.keys.deinit();
    }

    pub fn waitFor(self: *Rig, comptime field: std.meta.FieldEnum(bifrost.Stats), value: u64) !void {
        const saved = self.player.timeout_ms;
        defer self.player.timeout_ms = saved;
        self.player.timeout_ms = 20;
        for (0..500) |_| {
            if (@field(self.stats(), @tagName(field)) >= value) return;
            self.player.pump() catch |err| if (err != error.NoMessage) return err;
        }
        return error.WaitTimedOut;
    }

    pub fn pumpUntil(self: *Rig, context: anytype, comptime check: fn (@TypeOf(context)) bool) !void {
        const saved = self.player.timeout_ms;
        defer self.player.timeout_ms = saved;
        self.player.timeout_ms = 20;
        for (0..500) |_| {
            if (check(context)) return;
            self.player.pump() catch |err| if (err != error.NoMessage) return err;
        }
        return error.WaitTimedOut;
    }

    pub fn transfer(self: *Rig, target: usize) !void {
        try self.running.proxy.requestTransfer(1, .of(target));
    }

    pub fn stats(self: *Rig) bifrost.Stats {
        return self.running.proxy.stats.snapshot();
    }

    pub fn expectOn(self: *Rig, backend: *managed.Backend) !void {
        const before = backend.echoes.load(.acquire);
        try self.player.echo("still here");
        try std.testing.expectEqual(before + 1, backend.echoes.load(.acquire));
    }
};
