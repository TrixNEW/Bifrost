const std = @import("std");
const Peer = @import("../net/Peer.zig");
const RakNet = @import("../net/RakNet.zig");
const abi = @import("abi.zig");

// libdatachannel's C API has no SCTP round trip or loss counters, so only queues and rates are reported
pub fn snapshot(peer: *Peer, now_ms: u64) abi.NetworkStats {
    if (peer.connection == .raknet) return raknet(peer.connection.raknet, now_ms);
    const native = peer.connection == .nethernet;
    return .{
        .mtu = if (native) 1200 else 0,
        .available = abi.NetworkMetric.queues,
        .sampled_at_ms = now_ms,
        .queued_bytes = peer.buffered(),
        .queued_packets_high_water = if (native) peer.connection.nethernet.callbackStats().queue_high_water_entries else 0,
    };
}

fn raknet(connection: *RakNet.Connection, now_ms: u64) abi.NetworkStats {
    const stats = connection.networkStatistics() orelse return .{ .available = 0, .sampled_at_ms = now_ms };
    const Metric = abi.NetworkMetric;
    const sent = stats.acknowledged_datagrams +| stats.lost_datagrams;
    return .{
        .mtu = stats.mtu,
        .available = Metric.reliability | Metric.queues | Metric.loss_estimate | if (stats.smoothed_rtt_ms != null) Metric.rtt else 0,
        .sampled_at_ms = now_ms,
        .rtt_ms = stats.smoothed_rtt_ms orelse 0,
        .loss_estimate_ppm = if (sent == 0) 0 else @intCast(@as(u128, stats.lost_datagrams) * 1_000_000 / sent),
        .retransmission_timeout_ms = stats.retransmission_timeout_ms,
        .acknowledged_datagrams = stats.acknowledged_datagrams,
        .lost_datagrams = stats.lost_datagrams,
        .retransmitted_datagrams = stats.retransmitted_datagrams,
        .ack_records_received = stats.ack_records_received,
        .nack_records_received = stats.nack_records_received,
        .ack_records_sent = stats.ack_records_sent,
        .nack_records_sent = stats.nack_records_sent,
        .queued_packets = stats.queued_packets,
        .queued_bytes = stats.queued_payload_bytes,
        .queued_packets_high_water = stats.queued_packets_high_water,
        .recovery_packets = stats.recovery_packets,
        .recovery_bytes = stats.recovery_payload_bytes,
        .ordered_packets = stats.ordered_packets,
        .ordered_bytes = stats.ordered_payload_bytes,
        .in_flight_bytes = stats.in_flight_bytes,
        .congestion_window_bytes = stats.congestion_window_bytes,
    };
}

pub const Traffic = struct {
    messages_received: u64 = 0,
    messages_sent: u64 = 0,
    bytes_received: u64 = 0,
    bytes_sent: u64 = 0,

    pub fn of(connection: anytype) Traffic {
        return .{
            .messages_received = connection.received_messages,
            .messages_sent = connection.sent_messages,
            .bytes_received = connection.received_bytes,
            .bytes_sent = connection.sent_bytes,
        };
    }
};

pub const Rates = struct {
    previous: ?Traffic = null,
    since_ms: u64 = 0,

    pub fn sample(self: *Rates, traffic: Traffic, out: *abi.NetworkStats) void {
        const previous = self.previous orelse {
            self.previous = traffic;
            self.since_ms = out.sampled_at_ms;
            return;
        };
        const elapsed = out.sampled_at_ms -| self.since_ms;
        if (elapsed < 250) return;
        self.previous = traffic;
        self.since_ms = out.sampled_at_ms;
        out.available |= abi.NetworkMetric.rates;
        out.rate_interval_ms = elapsed;
        out.incoming_packets_per_second = perSecond(traffic.messages_received -| previous.messages_received, elapsed);
        out.outgoing_packets_per_second = perSecond(traffic.messages_sent -| previous.messages_sent, elapsed);
        out.incoming_bytes_per_second = perSecond(traffic.bytes_received -| previous.bytes_received, elapsed);
        out.outgoing_bytes_per_second = perSecond(traffic.bytes_sent -| previous.bytes_sent, elapsed);
    }
};

fn perSecond(delta: u64, elapsed_ms: u64) u64 {
    return @intCast(@min(std.math.maxInt(u64), @as(u128, delta) * 1000 / elapsed_ms));
}

test "rates need two samples a quarter second apart" {
    var rates: Rates = .{};
    var out: abi.NetworkStats = .{ .sampled_at_ms = 1000 };
    rates.sample(.{}, &out);
    try std.testing.expectEqual(@as(u64, 0), out.available & abi.NetworkMetric.rates);
    out.sampled_at_ms = 1100;
    rates.sample(.{ .bytes_received = 100 }, &out);
    try std.testing.expectEqual(@as(u64, 0), out.available & abi.NetworkMetric.rates);
    out.sampled_at_ms = 1500;
    rates.sample(.{ .bytes_received = 1000, .messages_received = 10 }, &out);
    try std.testing.expectEqual(@as(u64, 2000), out.incoming_bytes_per_second);
    try std.testing.expectEqual(@as(u64, 20), out.incoming_packets_per_second);
    try std.testing.expectEqual(@as(u64, 500), out.rate_interval_ms);
    out.sampled_at_ms = 2000;
    rates.sample(.{ .bytes_received = std.math.maxInt(u64) }, &out);
    try std.testing.expect(out.incoming_bytes_per_second > 0);
}
