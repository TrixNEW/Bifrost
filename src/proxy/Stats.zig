const std = @import("std");

const Stats = @This();

sessions_accepted: u64 = 0,
sessions_rejected: u64 = 0,
backends_connected: u64 = 0,
backend_failures: u64 = 0,
links_closed: u64 = 0,
bytes_to_backend: u64 = 0,
bytes_to_player: u64 = 0,
messages_to_backend: u64 = 0,
messages_to_player: u64 = 0,
logins_observed: u64 = 0,
observer_gave_up: u64 = 0,
logins_verified: u64 = 0,
logins_rejected: u64 = 0,
auth_unavailable: u64 = 0,
proxy_logins: u64 = 0,
transfers_started: u64 = 0,
transfers_committed: u64 = 0,
transfers_failed_before_commit: u64 = 0,
transfers_failed_after_commit: u64 = 0,
transfers_timed_out: u64 = 0,
transfers_rejected: u64 = 0,
backend_redirects: u64 = 0,
redirects_blocked: u64 = 0,
incompatible_packs: u64 = 0,
incompatible_start_game: u64 = 0,
incompatible_blocks: u64 = 0,
incompatible_items: u64 = 0,
incompatible_biomes: u64 = 0,
incompatible_dimensions: u64 = 0,
incompatible_actors: u64 = 0,
managed_relayed_batches: u64 = 0,
managed_relayed_bytes: u64 = 0,
managed_decoded_batches: u64 = 0,
managed_decoded_bytes: u64 = 0,
managed_reused_batches: u64 = 0,
managed_relay_incompatible: u64 = 0,
login_timeouts: u64 = 0,
resource_pack_timeouts: u64 = 0,
join_timeouts: u64 = 0,
logins_throttled: u64 = 0,
player_floods: u64 = 0,
backlog_pauses: u64 = 0,
hold_pauses: u64 = 0,
slow_players: u64 = 0,
unreliable_dropped: u64 = 0,
packet_floods: u64 = 0,
// Time each worker spent in its turns, for the protection level's saturation signal
busy_us: u64 = 0,
// Gauges the worker refreshes once a second
links_active: u64 = 0,
player_buffered_bytes: u64 = 0,
iris_send_queue_bytes: u64 = 0,
iris_send_would_block: u64 = 0,
iris_protocol_errors: u64 = 0,
iris_timeouts: u64 = 0,
iris_handshake_failures: u64 = 0,
iris_auth_failures: u64 = 0,

// Only the worker writes these, so a plain atomic store is enough
pub fn bump(self: *Stats, comptime field: std.meta.FieldEnum(Stats), amount: u64) void {
    const counter = &@field(self, @tagName(field));
    @atomicStore(u64, counter, counter.* +% amount, .monotonic);
}

pub fn set(self: *Stats, comptime field: std.meta.FieldEnum(Stats), amount: u64) void {
    @atomicStore(u64, &@field(self, @tagName(field)), amount, .monotonic);
}

pub fn snapshot(self: *const Stats) Stats {
    var copy: Stats = .{};
    inline for (@typeInfo(Stats).@"struct".field_names) |name| {
        @field(copy, name) = @atomicLoad(u64, &@field(self, name), .monotonic);
    }
    return copy;
}

pub fn add(self: *Stats, other: Stats) void {
    inline for (@typeInfo(Stats).@"struct".field_names) |name| @field(self, name) += @field(other, name);
}
