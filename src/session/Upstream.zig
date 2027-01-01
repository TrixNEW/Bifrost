const std = @import("std");
const bedwire = @import("bedwire");
const protocol = @import("bedrock_protocol");
const Peer = @import("../net/Peer.zig");
const Managed = @import("Managed.zig");
const Stats = @import("../proxy/Stats.zig");

const Upstream = @This();

pub const Phase = enum { connecting, settings, waiting_for_login, logging_in, ready };
pub const Progress = enum { wants_login, encrypted, logged_in };

pub const Context = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    stats: *Stats,
    shared: *Managed.Shared,
    backend: *Peer,
};

session: bedwire.Session,
phase: Phase = .connecting,

pub fn init(shared: *Managed.Shared) !Upstream {
    return .{ .session = try open(shared, .transport) };
}

fn open(shared: *Managed.Shared, security: Peer.Security) !bedwire.Session {
    return .init(.client, .{
        .pool = &shared.pool,
        .policy = Managed.sessionPolicy(security),
        .features = Managed.backend_features,
        .protocol_version = protocol.protocol_version,
    });
}

pub fn deinit(self: *Upstream) void {
    self.session.deinit();
}

pub fn connected(self: *Upstream, ctx: Context) !void {
    std.debug.assert(self.phase == .connecting);
    // Which transport the backend uses is only known now, and nothing went through the session yet
    const security = ctx.backend.security();
    if (security != .transport) {
        const session = try open(ctx.shared, security);
        self.session.deinit();
        self.session = session;
    }
    var buffer: [16]u8 = undefined;
    try self.send(ctx, &.{try Managed.encodeTyped(&buffer, .{ .request_network_settings = .{
        .client_network_version = @intCast(protocol.protocol_version),
    } })});
    self.phase = .settings;
}

pub fn login(self: *Upstream, ctx: Context, identity: *const bedwire.Identity, client_data: []const u8, player_address: ?std.Io.net.IpAddress) !void {
    std.debug.assert(self.phase == .waiting_for_login);
    const expires = std.Io.Clock.real.now(ctx.io).toSeconds() + Managed.login_lifetime_s;
    const request = try bedwire.auth.login.buildProxyConnectionRequest(Managed.backend_features, ctx.gpa, ctx.shared.key, identity, client_data, player_address, expires, .envelope, Managed.limits);
    defer ctx.gpa.free(request);
    const storage = try ctx.gpa.alloc(u8, request.len + 32);
    defer ctx.gpa.free(storage);
    try self.send(ctx, &.{try bedwire.auth.login.encodeLoginPacket(protocol.protocol_version, storage, request, Managed.limits)});
    ctx.stats.bump(.proxy_logins, 1);
    self.phase = .logging_in;
}

/// The backend answers the Login with PlayStatus, straight away over NetherNet and after a handshake over RakNet.
pub fn receive(self: *Upstream, ctx: Context, packet: bedwire.Packet) !Progress {
    if (packet.kind == .disconnect) return error.BackendRefused;
    switch (self.phase) {
        .settings => {
            try self.session.negotiateFromSettings(packet);
            self.phase = .waiting_for_login;
            return .wants_login;
        },
        .logging_in => {
            if (packet.kind == .server_to_client_handshake) {
                try self.encrypt(ctx, packet);
                return .encrypted;
            }
            if (packet.kind != .play_status) return error.UnexpectedPacket;
            const status = (try self.session.decodeControl(bedwire.control.PlayStatus, packet)).status;
            if (status != bedwire.control.PlayStatus.login_success or self.session.state != .resource_packs) return error.BackendRefused;
            self.phase = .ready;
            return .logged_in;
        },
        .connecting, .waiting_for_login, .ready => return error.UnexpectedPacket,
    }
}

fn encrypt(self: *Upstream, ctx: Context, packet: bedwire.Packet) !void {
    try self.session.acceptServerHandshakePacket(ctx.gpa, packet, ctx.shared.key.secret_key);
    if (ctx.backend.pinnedKey()) |pinned| {
        const proven = self.session.peer_key orelse return error.Unauthenticated;
        if (!std.mem.eql(u8, &pinned.toUncompressedSec1(), &proven.toUncompressedSec1())) return error.BackendIdentityMismatch;
    }
    var buffer: [8]u8 = undefined;
    try self.send(ctx, &.{try Managed.encodeTyped(&buffer, .{ .client_to_server_handshake = .{} })});
    try self.session.advance(.resource_packs);
}

pub fn send(self: *Upstream, ctx: Context, packets: []const []const u8) !void {
    try Managed.send(&self.session, ctx.backend, ctx.stats, .bytes_to_backend, packets);
}
