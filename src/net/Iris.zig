const std = @import("std");
const zio = @import("zio");
const builtin = @import("builtin");
const iris = if (supported) @import("iris") else struct {};
const Backend = @import("../backend/Backend.zig");
const Config = @import("../config/Config.zig");
const clock = @import("../clock.zig");
const Notify = @import("Notify.zig");
const Queue = @import("../proxy/PacketQueue.zig");
const Budget = @import("../proxy/Budget.zig");
const NetherNet = @import("NetherNet.zig");
const Ecdsa = @import("../session/proxy_key.zig").Ecdsa;

pub const supported = builtin.os.tag == .linux;
const Iris = @This();
const Loop = if (supported) iris.Loop else opaque {};
const Conn = if (supported) iris.Conn else u64;
const Tls = if (supported) iris.tls.Context else opaque {};

gpa: std.mem.Allocator,
io: std.Io,
loop: *Loop,
budget: *Budget,
key: *const Ecdsa.KeyPair,
backends: []const Backend,
tls: [Config.max_backends]?*Tls = @splat(null),
timeout: u32,
channels: std.AutoHashMapUnmanaged(Conn, *Channel) = .empty,
dirty: bool = false,
combat: ?*@import("../proxy/CombatTrace.zig") = null,

pub fn create(gpa: std.mem.Allocator, io: std.Io, config: *const Config, budget: *Budget, key: ?*const Ecdsa.KeyPair) !?*Iris {
    if (!config.usesIris()) return null;
    if (!supported) return error.IrisUnsupported;
    const identity = key orelse return error.MissingProxyKey;
    const self = try gpa.create(Iris);
    errdefer gpa.destroy(self);
    self.* = .{
        .gpa = gpa,
        .io = io,
        .budget = budget,
        .key = identity,
        .backends = config.backends(),
        .timeout = config.connect_timeout_ms,
        .loop = try .init(gpa, .{
            .max_connections = config.max_players +| config.max_transfers,
            .max_events_per_poll = 256,
            .handshakes_per_poll = 4,
        }),
    };
    errdefer self.release();
    for (self.backends, 0..) |*backend, i| {
        if (backend.transport == .iris_tls) self.tls[i] = try loadTls(gpa, io, backend);
    }
    return self;
}

fn loadTls(gpa: std.mem.Allocator, io: std.Io, backend: *const Backend) !*Tls {
    const dir = std.Io.Dir.cwd();
    const ca = try dir.readFileAlloc(io, backend.irisCa(), gpa, .limited(1 << 20));
    defer gpa.free(ca);
    const cert = try dir.readFileAlloc(io, backend.irisCert(), gpa, .limited(1 << 20));
    defer gpa.free(cert);
    const key = try dir.readFileAlloc(io, backend.irisKey(), gpa, .limited(1 << 20));
    defer {
        std.crypto.secureZero(u8, key);
        gpa.free(key);
    }
    return .create(gpa, .{
        .role = .client,
        .ca_pem = ca,
        .cert_pem = cert,
        .key_pem = key,
        .authorization = .{ .spki_sha256 = &.{backend.iris_pin} },
    });
}

fn release(self: *Iris) void {
    std.debug.assert(self.channels.count() == 0);
    self.channels.deinit(self.gpa);
    self.loop.deinit();
    for (self.tls) |ctx| if (ctx) |tls| tls.release();
}

pub fn destroy(self: *Iris) void {
    if (!supported) return;
    self.release();
    self.gpa.destroy(self);
}

pub fn wake(self: *Iris) void {
    if (supported) self.loop.wake();
}

// Loop.flush reads the clock even on an empty dirty list. Skip idle links.
pub fn flush(self: *Iris) void {
    if (!supported or !self.dirty) return;
    self.loop.flush();
    self.dirty = false;
    if (self.combat) |combat| combat.flushed(clock.ns(self.io));
}

fn pollLoop(loop: *Loop, timeout: i32) error{Canceled}!void {
    // A blocking epoll_wait on a pinned executor starves console, signal and network tasks.
    if (timeout == 0 or loop.timeoutMs() == 0) {
        try zio.maybeYield();
        loop.poll(0);
    } else {
        zio.blockInPlaceReserved(Loop.poll, .{ loop, timeout });
    }
}

pub fn poll(self: *Iris, timeout: u64) error{Canceled}!void {
    if (!supported) return;
    try pollLoop(self.loop, @intCast(timeout));
    while (self.loop.next()) |event| switch (event) {
        inline else => |e, tag| {
            // An abandoned transfer may still have events in this poll. Handles include the generation.
            const ch = self.channels.get(e.conn) orelse continue;
            switch (tag) {
                .opened => continue,
                .message => ch.receive(e.data) catch |err| ch.fail(err),
                .writable => ch.flush() catch |err| ch.fail(err),
                .closed => if (ch.failure == null) {
                    ch.failure = error.BackendClosed;
                },
            }
            ch.notify.send();
        },
    };
}

fn options(self: *const Iris, index: usize) iris.ConnectOptions {
    const backend = &self.backends[index];
    const conn: iris.ConnOptions = .{
        .max_message = NetherNet.max_message_bytes,
        .send_high_watermark = NetherNet.backlog_bytes,
        .handshake_timeout_ms = self.timeout,
        .drain_timeout_ms = 2000,
    };
    return if (backend.transport == .iris_unix)
        .{ .endpoint = .{ .unix = backend.irisPath() }, .security = .{ .unix = .{} }, .conn = conn }
    else
        .{ .endpoint = .{ .tcp = backend.address.ip }, .security = .{ .tls = self.tls[index].? }, .conn = conn };
}

pub fn connect(self: *Iris, id: Backend.Id, notify: Notify) !*Channel {
    if (!supported) return error.IrisUnsupported;
    const index = id.index();
    const ch = try self.gpa.create(Channel);
    errdefer self.gpa.destroy(ch);
    const handle = try self.loop.connect(self.options(index));
    errdefer self.loop.close(handle, .abort);
    ch.* = .{
        .owner = self,
        .handle = handle,
        .notify = notify,
        .backend = &self.backends[index],
        .deadline = clock.ms(self.io) + self.timeout,
        .storage = .init(self.gpa),
        .rx = .init(64, 3 << 20, self.budget),
        .tx = .init(64, 3 << 20, self.budget),
    };
    try self.channels.putNoClobber(self.gpa, handle, ch);
    return ch;
}

// Health tasks share only immutable credentials with the worker.
pub fn probe(self: *const Iris, index: usize, timeout: u32) !u32 {
    if (!supported) return error.IrisUnsupported;
    // Probes only receive a 32-byte challenge and a signed player count.
    const loop = try Loop.init(self.gpa, .{ .max_connections = 1, .pooled_buffers = 2, .buffer_size = 512 });
    defer loop.deinit();
    var probe_options = self.options(index);
    probe_options.conn.max_message = 4 + Ecdsa.Signature.der_encoded_length_max;
    const conn = try loop.connect(probe_options);
    var auth: Auth = .{};
    const end = clock.ms(self.io) + timeout;
    while (true) {
        const left = end -| clock.ms(self.io);
        if (left == 0) return error.Timeout;
        try pollLoop(loop, @intCast(@min(left, 100)));
        while (loop.next()) |event| switch (event) {
            .message => |m| {
                if (auth.sent) return auth.verify(self.backends[index].identity_key.?, m.data, true);
                try auth.respond(self.io, loop, conn, self.key, m.data, true);
            },
            .closed => return error.BackendClosed,
            else => {},
        };
        try std.Io.checkCancel(self.io);
    }
}

const Auth = struct {
    nonces: [64]u8 = undefined,
    sent: bool = false,

    fn respond(self: *Auth, io: std.Io, loop: *Loop, conn: Conn, key: *const Ecdsa.KeyPair, q: []const u8, comptime probe_mode: bool) !void {
        if (q.len != 32) return error.InvalidChallenge;
        @memcpy(self.nonces[0..32], q);
        try io.randomSecure(self.nonces[32..]);
        const label = if (probe_mode) "Bifrost-Probe-v1" else "Bifrost-Iris-v1";
        const sig = try key.sign(&(label.* ++ self.nonces), null);
        var buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
        const der = sig.toDer(&buf);
        const prefix = self.nonces[32..].* ++ (if (probe_mode) "\x00".* else "".*) ++ key.public_key.toUncompressedSec1();
        var reply: [prefix.len + buf.len]u8 = undefined;
        @memcpy(reply[0..prefix.len], &prefix);
        @memcpy(reply[prefix.len..][0..der.len], der);
        _ = try loop.send(conn, reply[0 .. prefix.len + der.len]);
        self.sent = true;
    }

    fn verify(self: *const Auth, key: Ecdsa.PublicKey, data: []const u8, comptime probe_mode: bool) !u32 {
        const n = if (probe_mode) 4 else 0;
        if (data.len <= n or data.len > n + Ecdsa.Signature.der_encoded_length_max) return error.InvalidProof;
        const sig = try Ecdsa.Signature.fromDer(data[n..]);
        const label = if (probe_mode) "Quark-Probe-v1" else "Quark-Iris-v1";
        try sig.verify(&(label.* ++ self.nonces ++ data[0..n].*), key);
        return if (probe_mode) std.mem.readInt(u32, data[0..4], .big) else 0;
    }
};

pub const Channel = struct {
    owner: *Iris,
    handle: Conn,
    notify: Notify,
    backend: *const Backend,
    deadline: u64,
    auth: Auth = .{},
    ready: bool = false,
    failure: ?anyerror = null,
    storage: std.heap.ArenaAllocator,
    rx: Queue,
    tx: Queue,
    read: usize = 0,

    pub fn destroy(self: *Channel) void {
        if (!supported) return;
        const owner = self.owner;
        std.debug.assert(owner.channels.remove(self.handle));
        owner.loop.close(self.handle, .abort);
        self.releaseReceived();
        self.storage.deinit();
        self.tx.deinit(owner.gpa);
        owner.gpa.destroy(self);
    }

    fn releaseReceived(self: *Channel) void {
        // The packet list and all payloads share the receive arena.
        if (self.rx.budget) |budget| budget.release(self.rx.bytes);
        self.rx.packets = .empty;
        self.rx.bytes = 0;
        self.read = 0;
    }

    fn fail(self: *Channel, err: anyerror) void {
        self.failure = err;
        self.owner.loop.close(self.handle, .abort);
    }

    fn receive(self: *Channel, data: []const u8) !void {
        if (self.failure != null) return;
        if (!self.ready and clock.ms(self.owner.io) >= self.deadline) return error.Timeout;
        if (!self.auth.sent) {
            try self.auth.respond(self.owner.io, self.owner.loop, self.handle, self.owner.key, data, false);
            self.owner.dirty = true;
            return;
        }
        if (!self.ready) {
            _ = try self.auth.verify(self.backend.identity_key.?, data, false);
            self.ready = true;
            return;
        }
        try self.rx.push(self.storage.allocator(), data);
        if (self.receiveFull())
            self.owner.loop.setPaused(self.handle, true);
    }

    fn receiveFull(self: *const Channel) bool {
        return self.rx.items().len == self.rx.max_packets or self.rx.bytes >= NetherNet.backlog_bytes;
    }

    pub fn next(self: *Channel) !?NetherNet.Message {
        if (!supported) return error.IrisUnsupported;
        if (self.read < self.rx.items().len) {
            defer self.read += 1;
            return .{ .data = self.rx.items()[self.read], .reliability = .reliable };
        }
        if (self.read != 0) {
            // Iris lends each frame only until next(). Avoid retaining chunk-sized
            // allocations after the last borrowed message has been consumed.
            if (self.receiveFull()) self.owner.loop.setPaused(self.handle, false);
            self.releaseReceived();
            _ = self.storage.reset(.{ .retain_with_limit = 16 << 10 });
        }
        if (self.failure) |err| return err;
        return null;
    }

    pub fn send(self: *Channel, data: []const u8) !void {
        if (!supported) return error.IrisUnsupported;
        if (self.failure != null) return error.BackendClosed;
        errdefer self.fail(error.BackendClosed);
        if (self.tx.items().len == 0) {
            if (self.owner.loop.send(self.handle, data)) |_| {
                self.owner.dirty = true;
                return;
            } else |err| if (err != error.WouldBlock) return err;
        }
        try self.tx.push(self.owner.gpa, data);
    }

    fn flush(self: *Channel) !void {
        var sent: usize = 0;
        defer self.tx.discardPrefix(self.owner.gpa, sent);
        for (self.tx.items()) |packet| {
            _ = self.owner.loop.send(self.handle, packet) catch |err| switch (err) {
                error.WouldBlock => return,
                else => return err,
            };
            self.owner.dirty = true;
            sent += 1;
        }
    }

    pub fn buffered(self: *Channel) usize {
        if (!supported) return 0;
        return self.tx.bytes + (self.owner.loop.queued(self.handle) orelse 0);
    }

    pub fn drain(self: *Channel) bool {
        if (!supported or self.failure != null) return true;
        if (self.tx.items().len == 0) self.owner.loop.close(self.handle, .graceful);
        return false;
    }
};

test "Iris releases receive budget after the last borrowed packet and on teardown" {
    if (!supported) return error.SkipZigTest;
    var budget: Budget = .init(6);
    var ch: Channel = undefined;
    ch.storage = .init(std.testing.allocator);
    defer ch.storage.deinit();
    ch.rx = .init(64, 3 << 20, &budget);
    ch.read = 0;
    ch.ready = true;
    ch.auth.sent = true;
    ch.failure = null;
    for (0..2) |_| {
        try ch.receive("one");
        try ch.receive("two");
        try std.testing.expectEqualStrings("one", (try ch.next()).?.data);
        try std.testing.expectEqualStrings("two", (try ch.next()).?.data);
        try std.testing.expectEqual(6, budget.used.load(.monotonic));
        try std.testing.expect(try ch.next() == null);
        try std.testing.expectEqual(0, budget.used.load(.monotonic));
    }
    try ch.receive("unread");
    ch.releaseReceived();
    try std.testing.expectEqual(0, budget.used.load(.monotonic));
}

test "idle Iris polling leaves a single executor available for shutdown" {
    if (!supported) return error.SkipZigTest;
    const rt = try zio.Runtime.init(std.testing.allocator, .{ .executors = .exact(1) });
    defer rt.deinit();
    const loop = try Loop.init(std.testing.allocator, .{ .max_connections = 1, .pooled_buffers = 2 });
    defer loop.deinit();
    const Check = struct {
        fn stop(l: *Loop, stopped: *std.atomic.Value(bool)) void {
            stopped.store(true, .release);
            l.wake();
        }

        fn run(l: *Loop) !void {
            var stopped = std.atomic.Value(bool).init(false);
            var task = try zio.spawn(stop, .{ l, &stopped });
            defer task.join();
            try pollLoop(l, 1000);
            try std.testing.expect(stopped.load(.acquire));
        }
    };
    var task = try rt.spawn(Check.run, .{loop});
    try task.join();
}

test "Iris TLS and NetherNet load separate credentials in one process" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const ca = try iris.tls.devcert.Authority.init(gpa, "iris test ca");
    defer ca.deinit(gpa);
    const client = try ca.issue(gpa, .{ .subject = "CN=client" });
    defer client.deinit(gpa);
    const tls = try iris.tls.Context.create(gpa, .{
        .role = .client,
        .ca_pem = ca.pem.cert,
        .cert_pem = client.cert,
        .key_pem = client.key,
        .authorization = .{ .any_verified = true },
    });
    defer tls.release();
    const peer = try @import("nethernet").Peer.create(gpa, std.testing.io, .{});
    defer peer.destroy();
    try peer.offer();
}

test "Iris backend proofs bind both nonces, the pinned key and probe status" {
    const key = Ecdsa.KeyPair.generate(std.testing.io);
    const other = Ecdsa.KeyPair.generate(std.testing.io);
    var auth: Auth = .{ .nonces = @splat(7), .sent = true };
    const proof = try key.sign(&("Quark-Iris-v1".* ++ auth.nonces), null);
    var buffer: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    const der = proof.toDer(&buffer);
    _ = try auth.verify(key.public_key, der, false);
    try std.testing.expectError(error.SignatureVerificationFailed, auth.verify(other.public_key, der, false));
    for ([_]usize{ 0, 32 }) |i| {
        auth.nonces[i] ^= 1;
        try std.testing.expectError(error.SignatureVerificationFailed, auth.verify(key.public_key, der, false));
        auth.nonces[i] ^= 1;
    }
    var reply: [4 + buffer.len]u8 = undefined;
    std.mem.writeInt(u32, reply[0..4], 123, .big);
    const status = try key.sign(&("Quark-Probe-v1".* ++ auth.nonces ++ reply[0..4].*), null);
    const sig = status.toDer(reply[4..]);
    try std.testing.expectEqual(123, try auth.verify(key.public_key, reply[0 .. 4 + sig.len], true));
    reply[3] ^= 1;
    try std.testing.expectError(error.SignatureVerificationFailed, auth.verify(key.public_key, reply[0 .. 4 + sig.len], true));
    try std.testing.expectError(error.InvalidProof, auth.verify(key.public_key, "", false));
}
