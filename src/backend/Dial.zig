const std = @import("std");
const NetherNet = @import("../net/NetherNet.zig");
const Iris = @import("../net/Iris.zig");
const RakNet = @import("../net/RakNet.zig");
const Peer = @import("../net/Peer.zig");
const clock = @import("../clock.zig");
const Notify = @import("../net/Notify.zig");
const Backend = @import("Backend.zig");

const Dial = @This();

pub const Result = anyerror!Peer;

pub const Group = struct {
    gpa: std.mem.Allocator,
    active: *std.atomic.Value(u32),
    limit: u32,
    iris: ?*Iris = null,
    cleanup: std.Io.Group = .init,

    pub fn drain(self: *Group, io: std.Io) void {
        self.cleanup.cancel(io);
    }
};

const State = enum(u8) { running, done, abandoned };

const Work = struct {
    state: std.atomic.Value(State) = .init(.running),
    result: Result = error.Canceled,
    task: std.Io.Future(void) = undefined,

    fn run(self: *Work, transport: *const NetherNet, backend: *const Backend, notify: Notify) void {
        self.result = switch (backend.transport) {
            .raknet => if (RakNet.dial(transport.gpa, transport.io, backend, transport.connect_timeout_ms)) |connection| .{ .connection = .{ .raknet = connection } } else |err| err,
            else => if (transport.dial(backend)) |connection| .init(connection) else |err| err,
        };
        if (self.state.cmpxchgStrong(.running, .done, .release, .monotonic) == null) notify.send();
    }

    fn discard(self: *Work, io: std.Io) void {
        self.task.cancel(io);
        if (self.result) |*peer| peer.destroy() else |_| {}
    }
};

const Hostname = struct {
    work: Work = .{},
    group: *Group,

    fn destroy(self: *Hostname) void {
        const group = self.group;
        group.gpa.destroy(self);
        _ = group.active.fetchSub(1, .monotonic);
    }

    fn discard(self: *Hostname, io: std.Io) void {
        self.work.discard(io);
        self.destroy();
    }
};

work: Work = .{},
hostname: ?*Hostname = null,
pending: bool = false,
iris: ?*Iris.Channel = null,

pub fn start(self: *Dial, io: std.Io, group: *Group, transport: *const NetherNet, id: Backend.Id, backend: *const Backend, notify: Notify) !void {
    std.debug.assert(!self.pending);
    if (backend.transport.isIris()) {
        self.iris = try (group.iris orelse return error.IrisUnavailable).connect(id, notify);
        self.pending = true;
        return;
    }
    if (backend.address == .hostname) {
        var active = group.active.load(.monotonic);
        while (true) {
            if (active >= group.limit) return error.TooManyHostnameDials;
            active = group.active.cmpxchgWeak(active, active + 1, .monotonic, .monotonic) orelse break;
        }
        errdefer _ = group.active.fetchSub(1, .monotonic);
        const hostname = try group.gpa.create(Hostname);
        errdefer group.gpa.destroy(hostname);
        hostname.* = .{ .group = group };
        hostname.work.task = try io.concurrent(Work.run, .{ &hostname.work, transport, backend, notify });
        self.hostname = hostname;
    } else {
        self.work = .{};
        self.work.task = try io.concurrent(Work.run, .{ &self.work, transport, backend, notify });
    }
    self.pending = true;
}

pub fn take(self: *Dial, io: std.Io) ?Result {
    if (!self.pending) return null;
    if (self.iris) |ch| {
        if (!ch.ready and ch.failure == null and clock.ms(io) < ch.deadline) return null;
        self.iris = null;
        self.pending = false;
        if (!ch.ready or ch.failure != null) {
            const err = ch.failure orelse error.Timeout;
            ch.destroy();
            return err;
        }
        return Peer{ .connection = .{ .iris = ch } };
    }
    const work = if (self.hostname) |hostname| &hostname.work else &self.work;
    if (work.state.load(.acquire) != .done) return null;
    work.task.await(io);
    const result = work.result;
    if (self.hostname) |hostname| hostname.destroy();
    self.hostname = null;
    self.pending = false;
    return result;
}

pub fn cancel(self: *Dial, io: std.Io) void {
    if (!self.pending) return;
    self.pending = false;
    if (self.iris) |ch| {
        self.iris = null;
        return ch.destroy();
    }
    if (self.hostname) |hostname| {
        self.hostname = null;
        // Once abandoned, the task can no longer notify the owning link. A task that already
        // published .done only has its notification left, so join it before releasing the link.
        if (hostname.work.state.swap(.abandoned, .acq_rel) == .running) {
            hostname.group.cleanup.concurrent(io, Hostname.discard, .{ hostname, io }) catch hostname.discard(io);
        } else {
            hostname.discard(io);
        }
    } else {
        self.work.discard(io);
    }
}
