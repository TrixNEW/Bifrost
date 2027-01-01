const std = @import("std");
const bifrost = @import("bifrost");

comptime {
    // Filtered suites still link the native objects that use Bifrost's Iris entropy callback.
    _ = bifrost;
}

test {
    _ = @import("integration/relay.zig");
    _ = @import("integration/lifecycle.zig");
    _ = @import("integration/handshake.zig");
    _ = @import("integration/backends.zig");
    _ = @import("integration/workers.zig");
    _ = @import("integration/managed.zig");
    _ = @import("integration/transfer.zig");
    _ = @import("integration/content.zig");
    _ = @import("integration/handoff.zig");
    _ = @import("integration/plugins.zig");
    _ = @import("integration/chaos.zig");
    _ = @import("integration/runtime_ids.zig");
    _ = @import("integration/gameplay.zig");
    _ = @import("integration/limits.zig");
    _ = @import("integration/keys.zig");
    _ = @import("integration/quark.zig");
    _ = @import("integration/raknet.zig");
    _ = @import("integration/adapter.zig");
}

test "the shipped config parses" {
    var diag: bifrost.Diagnostic = .{};
    const config = bifrost.parseConfig(std.testing.allocator, @embedFile("default_config"), &diag) catch |err| {
        std.debug.print("{f}\n", .{diag});
        return err;
    };
    try std.testing.expectEqual(@as(usize, 2), config.backends().len);
}
