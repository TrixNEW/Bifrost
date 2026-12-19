const std = @import("std");
const Link = @import("Link.zig");
const Notify = @import("../net/Notify.zig");

const Scheduler = @This();

io: std.Io,
iris: ?*@import("../net/Iris.zig") = null,
wake: std.Io.Event = .unset,
queue_wait: if (@import("builtin").is_test) @import("Metrics.zig").Histogram else void = if (@import("builtin").is_test) .{} else {},
ready: std.atomic.Value(?*Link) = .init(null),

pub fn signal(self: *Scheduler) void {
    if (self.iris) |iris| iris.wake() else self.wake.set(self.io);
}

pub fn wait(self: *Scheduler, timeout_ms: u64) error{Canceled}!void {
    if (self.iris) |iris| {
        try iris.poll(if (self.hasReady()) 0 else timeout_ms);
        return std.Io.checkCancel(self.io);
    }
    self.wake.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(timeout_ms)), .clock = .awake } }) catch |err| switch (err) {
        error.Timeout => {},
        error.Canceled => return error.Canceled,
    };
    self.wake.reset();
}

pub fn schedule(self: *Scheduler, link: *Link) void {
    _ = self.push(link);
}

// False when the link was already queued, and whoever queued it has a service still to come.
// seq_cst pairs with the worker clearing `queued` before it looks for work, so one of the two sees the other.
fn push(self: *Scheduler, link: *Link) bool {
    if (link.queued.load(.seq_cst) or link.queued.swap(true, .seq_cst)) return false;
    if (@import("builtin").is_test) link.queued_ns = @import("../clock.zig").ns(self.io);
    var head = self.ready.load(.monotonic);
    while (true) {
        link.next_ready = head;
        head = self.ready.cmpxchgWeak(head, link, .release, .monotonic) orelse return true;
    }
}

pub fn takeReady(self: *Scheduler) ?*Link {
    return self.ready.swap(null, .acquire);
}

pub fn hasReady(self: *const Scheduler) bool {
    return self.ready.load(.monotonic) != null;
}

pub fn wakeNotify(self: *Scheduler) Notify {
    return .{ .context = self, .call = wakeOnly };
}

pub fn linkNotify(link: *Link) Notify {
    return .{ .context = link, .call = notifyLink };
}

// Iris delivers events on the worker, immediately before it services the ready list.
pub fn localNotify(link: *Link) Notify {
    return .{ .context = link, .call = scheduleLocal };
}

fn scheduleLocal(context: *anyopaque) void {
    const link: *Link = @ptrCast(@alignCast(context));
    link.env.scheduler.schedule(link);
}

fn wakeOnly(context: *anyopaque) void {
    const self: *Scheduler = @ptrCast(@alignCast(context));
    self.signal();
}

// Whoever queues the link wakes the worker, so a burst costs one wake
fn notifyLink(context: *anyopaque) void {
    const link: *Link = @ptrCast(@alignCast(context));
    const self = link.env.scheduler;
    if (self.push(link)) self.signal();
}

test "worker-local callbacks queue once without waking the worker" {
    var scheduler: Scheduler = .{ .io = std.testing.io };
    var env: Link.Env = undefined;
    env.scheduler = &scheduler;
    var link: Link = undefined;
    link.env = &env;
    link.queued = .init(false);
    localNotify(&link).send();
    localNotify(&link).send();
    try std.testing.expect(!scheduler.wake.isSet());
    try std.testing.expect(scheduler.takeReady() == &link);
    try std.testing.expect(link.next_ready == null);
    link.queued.store(false, .seq_cst);
    linkNotify(&link).send();
    try std.testing.expect(scheduler.wake.isSet());
    try std.testing.expect(scheduler.takeReady() == &link);
}
