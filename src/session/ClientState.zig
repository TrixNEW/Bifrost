const std = @import("std");

const protocol = @import("bedrock_protocol");
const packets = protocol.packets;
const Current = protocol.Current;

const Outbox = @import("Outbox.zig");

const ClientState = @This();

const max_entities = 4096;
const max_players = 1024;
const max_bosses = 64;
const max_objectives = 64;
const max_objective_bytes = 4096;
const max_effects = 256;
// One per transfer that interrupted a screen, so only rapid repeated transfers ever fill it
const max_closing = 4;
const hud_elements = 13;
pub const stop_rain = 3003;
pub const stop_thunder = 3004;
pub const start_rain = 3001;
pub const start_thunder = 3002;

entities: std.ArrayList(i64) = .empty,
players: std.ArrayList([16]u8) = .empty,
bosses: std.ArrayList(i64) = .empty,
objective_bytes: std.ArrayList(u8) = .empty,
objective_lengths: std.ArrayList(u16) = .empty,
effects: std.StaticBitSet(max_effects) = .empty,
container: ?struct { id: i8, kind: i8 } = null,
virtual: ?struct { session: u64, state: enum { open, close_requested, closed } } = null,
// Sessions the proxy asked the client to close for a backend it has left: their answers end here
closing: [max_closing]u64 = undefined,
closing_len: u8 = 0,
own_runtime_id: u64 = 0,
fog: bool = false,
input_locked: bool = false,
raining: bool = false,
thundering: bool = false,
hud_changed: bool = false,
camera_changed: bool = false,
untracked: bool = false,

pub fn deinit(self: *ClientState, gpa: std.mem.Allocator) void {
    self.entities.deinit(gpa);
    self.players.deinit(gpa);
    self.bosses.deinit(gpa);
    self.objective_bytes.deinit(gpa);
    self.objective_lengths.deinit(gpa);
}

pub fn tracks(kind: ?protocol.PacketKind) bool {
    return switch (kind orelse return false) {
        .add_actor, .add_player, .add_item_actor, .add_painting, .remove_actor, .player_list, .mob_effect, .boss_event, .set_display_objective, .remove_objective, .container_open, .container_close, .virtual_container_open, .virtual_container_close, .player_fog, .update_client_input_locks, .level_event, .set_hud, .camera_instruction => true,
        else => false,
    };
}

pub fn observe(self: *ClientState, gpa: std.mem.Allocator, packet: protocol.BorrowedEnvelope) !void {
    if (packet.value != .typed) return;
    switch (packet.value.typed) {
        .add_actor => |p| try self.addEntity(gpa, p.target_actor_id),
        .add_player => |p| try self.addEntity(gpa, p.abilities_data.target_player_raw_id),
        .add_item_actor => |p| try self.addEntity(gpa, p.target_actor_id),
        .add_painting => |p| try self.addEntity(gpa, p.target_actor_id),
        .remove_actor => |p| remove(i64, &self.entities, p.target_actor_id),
        .player_list => |p| {
            var it = p.entries.iterator();
            while (try it.next()) |entry| switch (entry) {
                .add => |add| if (!contains([16]u8, self.players.items, add.uuid)) try self.append([16]u8, gpa, &self.players, add.uuid, max_players),
                .remove => |gone| remove([16]u8, &self.players, gone.uuid),
            };
        },
        .mob_effect => |p| if (p.target_runtime_id == self.own_runtime_id and p.effect_id >= 0 and p.effect_id < max_effects) {
            self.effects.setValue(@intCast(p.effect_id), p.event_id != .remove);
        },
        .boss_event => |p| switch (p.event_type) {
            .add => if (!contains(i64, self.bosses.items, p.target_actor_id)) try self.append(i64, gpa, &self.bosses, p.target_actor_id, max_bosses),
            .remove => remove(i64, &self.bosses, p.target_actor_id),
            else => {},
        },
        .set_display_objective => |p| try self.addObjective(gpa, p.objective_name),
        .remove_objective => |p| self.removeObjective(p.objective_name),
        .container_open => |p| self.container = .{ .id = p.container_id, .kind = p.container_type },
        .container_close => self.container = null,
        .virtual_container_open => |p| self.virtual = .{ .session = p.session_id, .state = .open },
        .virtual_container_close => |p| if (self.virtual) |*virtual| if (virtual.session == p.session_id) switch (p.kind) {
            .request => if (virtual.state == .open) {
                virtual.state = .close_requested;
            },
            .confirmed => self.virtual = null,
            else => {},
        },
        .player_fog => |p| self.fog = p.fog_stack.len != 0,
        .update_client_input_locks => |p| self.input_locked = p.input_lock_component_data != 0,
        .level_event => |p| switch (p.event_id) {
            start_rain => self.raining = true,
            stop_rain => self.raining = false,
            start_thunder => self.thundering = true,
            stop_thunder => self.thundering = false,
            else => {},
        },
        .set_hud => self.hud_changed = true,
        .camera_instruction => self.camera_changed = true,
        else => {},
    }
}

pub fn containerClosed(self: *ClientState) void {
    self.container = null;
}

/// The client closed a screen, which stays tracked until its backend confirms
pub fn virtualContainerClosed(self: *ClientState, session_id: u64) void {
    if (self.virtual) |*virtual| if (virtual.session == session_id) {
        virtual.state = .closed;
    };
}

/// Whether a client's close answers one the proxy asked for, so it belongs to no backend. Session ids repeat
/// across backends: a reused one is the current backend's unless the close could only answer the proxy.
pub fn closedForProxy(self: *ClientState, close: packets.virtual_container_close.Packet) bool {
    if (close.kind != .closed) return false;
    const index = std.mem.indexOfScalar(u64, self.closing[0..self.closing_len], close.session_id) orelse return false;
    if (self.virtual) |virtual| if (virtual.session == close.session_id and (close.cause != .server_requested or virtual.state == .close_requested)) return false;
    std.mem.copyForwards(u64, self.closing[index .. self.closing_len - 1], self.closing[index + 1 .. self.closing_len]);
    self.closing_len -= 1;
    return true;
}

/// Closes for any other session name a screen of a backend the player left. Untracked state can't tell.
pub fn ownsVirtual(self: *const ClientState, session_id: u64) bool {
    const virtual = self.virtual orelse return self.untracked;
    return self.untracked or virtual.session == session_id;
}

fn awaitClose(self: *ClientState, session_id: u64) void {
    if (self.closing_len == max_closing) {
        std.mem.copyForwards(u64, self.closing[0 .. max_closing - 1], self.closing[1..]);
        self.closing_len -= 1;
    }
    self.closing[self.closing_len] = session_id;
    self.closing_len += 1;
}

pub fn reset(self: *ClientState, emitter: *Outbox) !void {
    const gpa = emitter.gpa;
    if (self.container) |container| try emitter.emit(.{ .container_close = .{ .container_id = container.id, .container_type = container.kind, .server_initiated_close = true } });
    if (self.virtual) |virtual| switch (virtual.state) {
        .open => {
            try emitter.emit(.{ .virtual_container_close = .{ .session_id = virtual.session, .kind = .request, .cause = .server_requested } });
            self.awaitClose(virtual.session);
        },
        .close_requested => self.awaitClose(virtual.session),
        .closed => try emitter.emit(.{ .virtual_container_close = .{ .session_id = virtual.session, .kind = .confirmed, .cause = .unknown } }),
    };
    for (self.entities.items) |id| try emitter.emit(.{ .remove_actor = .{ .target_actor_id = id } });
    if (self.players.items.len != 0) {
        const entries = try gpa.alloc(packets.player_list.PlayerListEntriesItem, self.players.items.len);
        defer gpa.free(entries);
        for (entries, self.players.items) |*entry, uuid| entry.* = .{ .remove = .{ .action = .remove, .uuid = uuid } };
        try emitter.emit(.{ .player_list = .{ .entries = .init(entries) } });
    }
    var effects = self.effects.iterator(.{});
    while (effects.next()) |effect| try emitter.emit(.{ .mob_effect = .{
        .target_runtime_id = self.own_runtime_id,
        .event_id = .remove,
        .effect_id = @intCast(effect),
        .effect_amplifier = 0,
        .show_particles = false,
        .effect_duration_ticks = 0,
        .tick = 0,
        .ambient = false,
    } });
    for (self.bosses.items) |id| try emitter.emit(.{ .boss_event = .{
        .target_actor_id = id,
        .event_type = .remove,
        .name = "",
        .filtered_name = "",
        .health_percent = 0,
        .color = .pink,
        .overlay = .progress,
    } });
    var offset: usize = 0;
    for (self.objective_lengths.items) |len| {
        try emitter.emit(.{ .remove_objective = .{ .objective_name = self.objective_bytes.items[offset..][0..len] } });
        offset += len;
    }
    if (self.fog) try emitter.emit(.{ .player_fog = .{ .fog_stack = .empty } });
    if (self.input_locked) try emitter.emit(.{ .update_client_input_locks = .{ .input_lock_component_data = 0 } });
    if (self.raining) try emitter.emit(.{ .level_event = .{ .event_id = stop_rain, .position = .{ .x = 0, .y = 0, .z = 0 }, .data = 0 } });
    if (self.thundering) try emitter.emit(.{ .level_event = .{ .event_id = stop_thunder, .position = .{ .x = 0, .y = 0, .z = 0 }, .data = 0 } });
    if (self.hud_changed) {
        var elements: [hud_elements]packets.set_hud.HudElement = undefined;
        for (&elements, 0..) |*element, i| element.* = @fromBackingInt(@intCast(i));
        try emitter.emit(.{ .set_hud = .{ .hud_element = .init(&elements), .hud_visible = .reset } });
    }
    if (self.camera_changed) try emitter.emit(.{ .camera_instruction = .{ .camera_instruction = .{
        .set = null,
        .clear = true,
        .fade = null,
        .target = null,
        .remove_target = null,
        .field_of_view = null,
        .spline = null,
        .attach_to_entity = null,
        .detach_from_entity = true,
    } } });
    try emitter.emit(.{ .stop_sound = .{ .sound_name = "", .stop_all_sounds = true, .stop_music_legacy = true } });
    // Untracked, and harmless to send when nothing is showing
    try emitter.emit(.{ .client_bound_close_form = .{} });
    for ([_]packets.set_title.SetTitleTitleType{ .clear, .reset }) |kind| try emitter.emit(.{ .set_title = .{
        .title_type = kind,
        .title_text = "",
        .fade_in_time = 0,
        .stay_time = 0,
        .fade_out_time = 0,
        .xuid = "",
        .platform_online_id = "",
        .filtered_title_message = "",
    } });
    try emitter.emit(.{ .camera_shake = .{ .intensity = 0, .seconds = 0, .shake_type = .positional, .shake_action = .stop } });
    self.forget();
}

fn forget(self: *ClientState) void {
    self.entities.clearRetainingCapacity();
    self.players.clearRetainingCapacity();
    self.bosses.clearRetainingCapacity();
    self.objective_bytes.clearRetainingCapacity();
    self.objective_lengths.clearRetainingCapacity();
    self.effects = .empty;
    self.container = null;
    self.virtual = null;
    self.fog = false;
    self.input_locked = false;
    self.raining = false;
    self.thundering = false;
    self.hud_changed = false;
    self.camera_changed = false;
    self.untracked = false;
}

fn addEntity(self: *ClientState, gpa: std.mem.Allocator, id: i64) !void {
    if (contains(i64, self.entities.items, id)) return;
    try self.append(i64, gpa, &self.entities, id, max_entities);
}

fn append(self: *ClientState, comptime T: type, gpa: std.mem.Allocator, list: *std.ArrayList(T), value: T, max: usize) !void {
    if (list.items.len == max) {
        self.untracked = true;
        return;
    }
    try list.append(gpa, value);
}

fn addObjective(self: *ClientState, gpa: std.mem.Allocator, name: []const u8) !void {
    if (self.findObjective(name) != null) return;
    if (self.objective_lengths.items.len == max_objectives or name.len > max_objective_bytes - self.objective_bytes.items.len) {
        self.untracked = true;
        return;
    }
    try self.objective_lengths.ensureUnusedCapacity(gpa, 1);
    try self.objective_bytes.appendSlice(gpa, name);
    self.objective_lengths.appendAssumeCapacity(@intCast(name.len));
}

fn removeObjective(self: *ClientState, name: []const u8) void {
    const found = self.findObjective(name) orelse return;
    self.objective_bytes.replaceRangeAssumeCapacity(found.offset, name.len, &.{});
    _ = self.objective_lengths.orderedRemove(found.index);
}

fn findObjective(self: *const ClientState, name: []const u8) ?struct { index: usize, offset: usize } {
    var offset: usize = 0;
    for (self.objective_lengths.items, 0..) |len, index| {
        if (std.mem.eql(u8, self.objective_bytes.items[offset..][0..len], name)) return .{ .index = index, .offset = offset };
        offset += len;
    }
    return null;
}

fn contains(comptime T: type, items: []const T, value: T) bool {
    for (items) |item| if (std.meta.eql(item, value)) return true;
    return false;
}

fn remove(comptime T: type, list: *std.ArrayList(T), value: T) void {
    for (list.items, 0..) |item, i| if (std.meta.eql(item, value)) {
        _ = list.swapRemove(i);
        return;
    };
}

fn observed(state: *ClientState, value: protocol.typed.Packet) !void {
    try state.observe(std.testing.allocator, .{ .header = .{ .packet_id = 0 }, .kind = null, .payload = &.{}, .value = .{ .typed = value } });
}

const always_reset = [_]protocol.PacketKind{ .stop_sound, .client_bound_close_form, .set_title, .set_title, .camera_shake };

fn resetKinds(state: *ClientState, kinds: []protocol.PacketKind) ![]protocol.PacketKind {
    var outbox: Outbox = .init(std.testing.allocator);
    defer outbox.deinit();
    try state.reset(&outbox);
    var packets_out: [24][]const u8 = undefined;
    for (outbox.slices(0, &packets_out), 0..) |packet, i| kinds[i] = (try Current.decodeBorrowed(packet, .{})).kind.?;
    return kinds[0..outbox.count()];
}

test "everything a backend left behind is undone once" {
    var state: ClientState = .{ .own_runtime_id = 7 };
    defer state.deinit(std.testing.allocator);
    try observed(&state, .{ .remove_actor = .{ .target_actor_id = 99 } });
    try observed(&state, .{ .container_open = .{ .container_id = 3, .container_type = 0, .position = .{ .x = 0, .y = 0, .z = 0 }, .target_actor_id = -1 } });
    try observed(&state, .{ .mob_effect = .{ .target_runtime_id = 7, .event_id = .add, .effect_id = 1, .effect_amplifier = 0, .show_particles = true, .effect_duration_ticks = 100, .tick = 0, .ambient = false } });
    try observed(&state, .{ .mob_effect = .{ .target_runtime_id = 8, .event_id = .add, .effect_id = 2, .effect_amplifier = 0, .show_particles = true, .effect_duration_ticks = 100, .tick = 0, .ambient = false } });
    try observed(&state, .{ .boss_event = .{ .target_actor_id = 5, .event_type = .add, .name = "boss", .filtered_name = "", .health_percent = 1, .color = .red, .overlay = .progress } });
    try observed(&state, .{ .set_display_objective = .{ .display_slot_name = "sidebar", .objective_name = "kills", .objective_display_name = "Kills", .criteria_name = "dummy", .sort_order = 0 } });
    try observed(&state, .{ .set_display_objective = .{ .display_slot_name = "list", .objective_name = "deaths", .objective_display_name = "Deaths", .criteria_name = "dummy", .sort_order = 0 } });
    try observed(&state, .{ .remove_objective = .{ .objective_name = "kills" } });
    try observed(&state, .{ .level_event = .{ .event_id = start_rain, .position = .{ .x = 0, .y = 0, .z = 0 }, .data = 0 } });
    try observed(&state, .{ .update_client_input_locks = .{ .input_lock_component_data = 2 } });

    var kinds: [24]protocol.PacketKind = undefined;
    try std.testing.expectEqualSlices(protocol.PacketKind, &[_]protocol.PacketKind{
        .container_close, .mob_effect, .boss_event, .remove_objective, .update_client_input_locks, .level_event,
    } ++ always_reset, try resetKinds(&state, &kinds));
    try std.testing.expectEqualSlices(protocol.PacketKind, &always_reset, try resetKinds(&state, &kinds));
}

test "a closed container is not closed again" {
    var state: ClientState = .{};
    defer state.deinit(std.testing.allocator);
    try observed(&state, .{ .container_open = .{ .container_id = 3, .container_type = 0, .position = .{ .x = 0, .y = 0, .z = 0 }, .target_actor_id = -1 } });
    state.containerClosed();
    var kinds: [8]protocol.PacketKind = undefined;
    try std.testing.expectEqualSlices(protocol.PacketKind, &always_reset, try resetKinds(&state, &kinds));
}

fn openVirtual(state: *ClientState, session_id: u64) !void {
    const slot: protocol.types.NetworkItemStackDescriptor = .{ .id = 0, .stack_size = 0, .aux_value = 0, .net_id_variant = null, .block_runtime_id = 0, .user_data_buffer = "" };
    try observed(state, .{ .virtual_container_open = .{ .container_id = 9, .session_id = session_id, .title = "Shop", .slots = .init(&.{slot}) } });
}

fn virtualReset(state: *ClientState) !?packets.virtual_container_close.Packet {
    var outbox: Outbox = .init(std.testing.allocator);
    defer outbox.deinit();
    try state.reset(&outbox);
    var packets_out: [24][]const u8 = undefined;
    const first = (try Current.decodeBorrowed(outbox.slices(0, &packets_out)[0], .{})).value.typed;
    return if (first == .virtual_container_close) first.virtual_container_close else null;
}

fn clientClosed(session_id: u64, cause: packets.virtual_container_close.VirtualContainerCloseCause) packets.virtual_container_close.Packet {
    return .{ .session_id = session_id, .kind = .closed, .cause = cause };
}

test "a virtual container left open is closed by the proxy, which takes the one answer" {
    var state: ClientState = .{};
    defer state.deinit(std.testing.allocator);
    try openVirtual(&state, 5);
    try std.testing.expectEqual(packets.virtual_container_close.Packet{ .session_id = 5, .kind = .request, .cause = .server_requested }, (try virtualReset(&state)).?);
    var kinds: [8]protocol.PacketKind = undefined;
    try std.testing.expectEqualSlices(protocol.PacketKind, &always_reset, try resetKinds(&state, &kinds));

    try std.testing.expect(!state.closedForProxy(.{ .session_id = 5, .kind = .request, .cause = .server_requested }));
    try std.testing.expect(!state.closedForProxy(clientClosed(4, .server_requested)));
    try std.testing.expect(state.closedForProxy(clientClosed(5, .server_requested)));
    try std.testing.expect(!state.closedForProxy(clientClosed(5, .server_requested)));
    try std.testing.expect(!state.ownsVirtual(5));
    try openVirtual(&state, 6);
    try std.testing.expect(state.ownsVirtual(6));
    try std.testing.expect(!state.ownsVirtual(5));
    state.untracked = true;
    try std.testing.expect(state.ownsVirtual(5));
}

test "a close the client made but its backend never confirmed is confirmed on transfer" {
    var state: ClientState = .{};
    defer state.deinit(std.testing.allocator);
    try openVirtual(&state, 3);
    state.virtualContainerClosed(2);
    state.virtualContainerClosed(3);
    try std.testing.expectEqual(packets.virtual_container_close.Packet{ .session_id = 3, .kind = .confirmed, .cause = .unknown }, (try virtualReset(&state)).?);
    try std.testing.expect(!state.closedForProxy(clientClosed(3, .user_closed)));

    try openVirtual(&state, 3);
    try observed(&state, .{ .virtual_container_close = .{ .session_id = 3, .kind = .confirmed, .cause = .unknown } });
    try std.testing.expectEqual(null, try virtualReset(&state));
}

test "a close the old backend already requested is answered to the proxy without another request" {
    var state: ClientState = .{};
    defer state.deinit(std.testing.allocator);
    try openVirtual(&state, 8);
    try observed(&state, .{ .virtual_container_close = .{ .session_id = 7, .kind = .request, .cause = .server_requested } });
    try std.testing.expectEqual(.open, state.virtual.?.state);
    try observed(&state, .{ .virtual_container_close = .{ .session_id = 8, .kind = .request, .cause = .server_requested } });
    try std.testing.expectEqual(null, try virtualReset(&state));
    try std.testing.expect(state.closedForProxy(clientClosed(8, .server_requested)));
}

test "a session id the next backend reuses is told apart from the answer to the proxy" {
    var state: ClientState = .{};
    defer state.deinit(std.testing.allocator);
    try openVirtual(&state, 1);
    _ = try virtualReset(&state);
    try openVirtual(&state, 1);
    // The user closing the new screen, or failing to show it, is the new backend's
    try std.testing.expect(!state.closedForProxy(clientClosed(1, .user_closed)));
    try std.testing.expect(!state.closedForProxy(clientClosed(1, .ui_creation_failed)));
    // Only the proxy asked this client to close session 1
    try std.testing.expect(state.closedForProxy(clientClosed(1, .server_requested)));
    try std.testing.expectEqual(.open, state.virtual.?.state);

    _ = try virtualReset(&state);
    try openVirtual(&state, 1);
    try observed(&state, .{ .virtual_container_close = .{ .session_id = 1, .kind = .request, .cause = .server_requested } });
    // The first answer goes to the backend that asked, the second to the proxy
    try std.testing.expect(!state.closedForProxy(clientClosed(1, .server_requested)));
    state.virtualContainerClosed(1);
    try std.testing.expect(state.closedForProxy(clientClosed(1, .server_requested)));
    try std.testing.expect(!state.closedForProxy(clientClosed(1, .server_requested)));
}

test "repeated transfers before the client answers keep every answer, within a bound" {
    var state: ClientState = .{};
    defer state.deinit(std.testing.allocator);
    for (1..max_closing + 3) |session| {
        try openVirtual(&state, session);
        try std.testing.expectEqual(@as(u64, session), (try virtualReset(&state)).?.session_id);
        try std.testing.expect(state.closing_len <= max_closing);
    }
    try std.testing.expect(!state.closedForProxy(clientClosed(1, .server_requested)));
    try std.testing.expect(!state.closedForProxy(clientClosed(2, .server_requested)));
    for (3..max_closing + 3) |session| try std.testing.expect(state.closedForProxy(clientClosed(session, .server_requested)));
    try std.testing.expectEqual(0, state.closing_len);

    for (0..2) |_| {
        try openVirtual(&state, 4);
        _ = try virtualReset(&state);
    }
    try std.testing.expect(state.closedForProxy(clientClosed(4, .server_requested)));
    try std.testing.expect(state.closedForProxy(clientClosed(4, .server_requested)));
    try std.testing.expect(!state.closedForProxy(clientClosed(4, .server_requested)));
}

test "the player's own inventory closes with its signed container type" {
    var state: ClientState = .{};
    defer state.deinit(std.testing.allocator);
    try observed(&state, .{ .container_open = .{ .container_id = -1, .container_type = -1, .position = .{ .x = 0, .y = 0, .z = 0 }, .target_actor_id = -1 } });
    var outbox: Outbox = .init(std.testing.allocator);
    defer outbox.deinit();
    try state.reset(&outbox);
    var packets_out: [4][]const u8 = undefined;
    const close = try Current.decodeBorrowed(outbox.slices(0, &packets_out)[0], .{});
    const fields = close.value.typed.container_close;
    try std.testing.expectEqual(@as(i8, -1), fields.container_id);
    try std.testing.expectEqual(@as(i8, -1), fields.container_type);
}

test "tracking stops at its bounds and says so" {
    var state: ClientState = .{};
    defer state.deinit(std.testing.allocator);
    for (0..max_bosses + 1) |id| try observed(&state, .{ .boss_event = .{ .target_actor_id = @intCast(id), .event_type = .add, .name = "", .filtered_name = "", .health_percent = 1, .color = .red, .overlay = .progress } });
    try std.testing.expectEqual(@as(usize, max_bosses), state.bosses.items.len);
    try std.testing.expect(state.untracked);
}
