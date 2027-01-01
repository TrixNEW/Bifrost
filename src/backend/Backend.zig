const std = @import("std");
const nethernet = @import("nethernet");
const IpAddress = std.Io.net.IpAddress;
const HostName = std.Io.net.HostName;

const Backend = @This();

// Room for a bracketed IPv6 address with its port, the default name
pub const max_name_len = 48;

pub const Id = enum(u8) {
    _,

    pub fn of(position: usize) Id {
        return @fromBackingInt(@intCast(position));
    }

    pub fn index(self: Id) usize {
        return @backingInt(self);
    }
};

pub const Address = union(enum) {
    ip: IpAddress,
    hostname: struct {
        port: u16,
        len: u8,
        bytes: [HostName.max_len]u8,

        fn host(self: *const @This()) HostName {
            return .{ .bytes = self.bytes[0..self.len] };
        }
    },

    pub const max_text_len = HostName.max_len + 6;

    pub fn parse(text: []const u8) IpAddress.ParseLiteralError!Address {
        if (IpAddress.parseLiteral(text)) |ip| {
            if (ip.getPort() == 0) return error.InvalidPort;
            return .{ .ip = ip };
        } else |err| if (err == error.InvalidPort) return err;

        const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return error.InvalidAddress;
        const host = text[0..colon];
        HostName.validate(host) catch return error.InvalidAddress;
        const port_text = text[colon + 1 ..];
        for (port_text) |c| if (!std.ascii.isDigit(c)) return error.InvalidPort;
        const port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidPort;
        if (port == 0) return error.InvalidPort;
        var result: Address = .{ .hostname = .{ .port = port, .len = @intCast(host.len), .bytes = undefined } };
        @memcpy(result.hostname.bytes[0..host.len], host);
        return result;
    }

    pub fn getPort(self: *const Address) u16 {
        return switch (self.*) {
            .ip => |ip| ip.getPort(),
            .hostname => |host| host.port,
        };
    }

    pub fn eql(self: *const Address, other: *const Address) bool {
        return switch (self.*) {
            .ip => |*ip| other.* == .ip and ip.eql(&other.ip),
            .hostname => |*host| other.* == .hostname and host.port == other.hostname.port and
                std.ascii.eqlIgnoreCase(host.host().bytes, other.hostname.host().bytes),
        };
    }

    pub fn matches(self: *const Address, host: []const u8, ip: ?IpAddress, port: u16) bool {
        return switch (self.*) {
            .ip => |*configured| if (ip) |literal| configured.eql(&literal) else false,
            .hostname => |*configured| configured.port == port and std.ascii.eqlIgnoreCase(configured.host().bytes, host),
        };
    }

    pub fn connect(self: *const Address, io: std.Io) HostName.ConnectError!std.Io.net.Stream {
        return switch (self.*) {
            .ip => |ip| ip.connect(io, .{ .mode = .stream }),
            .hostname => |*host| host.host().connect(io, host.port, .{ .mode = .stream }),
        };
    }

    /// For transports that connect without a stream. The first address wins, IPv4 before IPv6.
    pub fn resolve(self: *const Address, io: std.Io) HostName.LookupError!IpAddress {
        const host = switch (self.*) {
            .ip => |ip| return ip,
            .hostname => |*hostname| hostname,
        };
        var storage: [32]HostName.LookupResult = undefined;
        var results: std.Io.Queue(HostName.LookupResult) = .init(&storage);
        var name_buffer: [HostName.max_len]u8 = undefined;
        // Can't block, the queue has room for everything one lookup returns
        try host.host().lookup(io, &results, .{ .port = host.port, .canonical_name_buffer = &name_buffer });
        var found: ?IpAddress = null;
        while (results.getOneUncancelable(io)) |result| switch (result) {
            .address => |address| if (found == null or (found.? == .ip6 and address == .ip4)) {
                found = address;
            },
            .canonical_name => {},
        } else |_| {}
        return found orelse error.UnknownHostName;
    }

    pub fn format(self: Address, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .ip => |ip| try ip.format(w),
            .hostname => |*host| try w.print("{s}:{d}", .{ host.host().bytes, host.port }),
        }
    }
};

pub const Transport = enum {
    nethernet,
    iris_unix,
    iris_tls,
    raknet,

    pub fn isIris(self: Transport) bool {
        return self == .iris_unix or self == .iris_tls;
    }
};

pub const max_iris_paths = 384;

address: Address,
name_len: u8,
name_storage: [max_name_len]u8,
max_players: u32 = 0,
draining: bool = false,
identity_key: ?nethernet.sdp_identity.Key = null,
transport: Transport = .nethernet,
// Bedrock's own encryption, for RakNet backends only
encryption: bool = true,
iris_pin: [32]u8 = @splat(0),
iris_paths: [max_iris_paths]u8 = undefined,
iris_ends: [3]u16 = @splat(0),

pub fn setIrisPaths(self: *Backend, paths: [3][]const u8) error{InvalidPath}!void {
    var storage: [max_iris_paths]u8 = undefined;
    var ends: [3]u16 = undefined;
    var offset: usize = 0;
    for (paths, &ends) |path, *end| {
        if (path.len > storage.len - offset or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        @memcpy(storage[offset..][0..path.len], path);
        offset += path.len;
        end.* = @intCast(offset);
    }
    @memcpy(self.iris_paths[0..offset], storage[0..offset]);
    self.iris_ends = ends;
}

pub fn irisPath(self: *const Backend) []const u8 {
    return self.iris_paths[0..self.iris_ends[0]];
}

pub const irisCa = irisPath;

pub fn irisCert(self: *const Backend) []const u8 {
    return self.iris_paths[self.iris_ends[0]..self.iris_ends[1]];
}

pub fn irisKey(self: *const Backend) []const u8 {
    return self.iris_paths[self.iris_ends[1]..self.iris_ends[2]];
}

pub const InitError = error{ InvalidPort, InvalidName };

pub fn init(name_text: ?[]const u8, address: IpAddress) InitError!Backend {
    return initAddress(name_text, .{ .ip = address });
}

pub fn initAddress(name_text: ?[]const u8, address: Address) InitError!Backend {
    if (address.getPort() == 0) return error.InvalidPort;
    var self: Backend = .{ .address = address, .name_len = 0, .name_storage = undefined };
    const text = name_text orelse std.fmt.bufPrint(&self.name_storage, "{f}", .{address}) catch return error.InvalidName;
    if (!validName(text)) return error.InvalidName;
    std.mem.copyForwards(u8, &self.name_storage, text);
    self.name_len = @intCast(text.len);
    return self;
}

pub fn name(self: *const Backend) []const u8 {
    return self.name_storage[0..self.name_len];
}

pub fn validName(text: []const u8) bool {
    if (text.len == 0 or text.len > max_name_len) return false;
    for (text) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', ':', '[', ']' => {},
        else => return false,
    };
    return true;
}

pub fn format(self: Backend, w: *std.Io.Writer) std.Io.Writer.Error!void {
    var buffer: [max_name_len]u8 = undefined;
    const address_text = std.fmt.bufPrint(&buffer, "{f}", .{self.address}) catch "";
    if (std.mem.eql(u8, address_text, self.name())) return w.writeAll(self.name());
    try w.print("{s} ({f})", .{ self.name(), self.address });
}

test "Iris path updates are atomic and can reuse existing paths" {
    var backend = try init(null, .{ .ip4 = .loopback(1) });
    try backend.setIrisPaths(.{ "ca", "cert", "key" });
    try std.testing.expectError(error.InvalidPath, backend.setIrisPaths(.{ "other-ca", "bad\x00path", "key" }));
    try std.testing.expectEqualStrings("ca", backend.irisCa());
    try backend.setIrisPaths(.{ "other-ca", backend.irisCert(), backend.irisKey() });
    try std.testing.expectEqualStrings("cert", backend.irisCert());
    try std.testing.expectEqualStrings("key", backend.irisKey());
}

test "unnamed backends are named after their address" {
    const v4 = try init(null, .{ .ip4 = .loopback(19133) });
    try std.testing.expectEqualStrings("127.0.0.1:19133", v4.name());
    const v6 = try init(null, try IpAddress.parseLiteral("[ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff]:65535"));
    try std.testing.expectEqualStrings("[ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff]:65535", v6.name());
}

test "format shows the address only when it isn't the name" {
    var buffer: [96]u8 = undefined;
    try std.testing.expectEqualStrings("127.0.0.1:1", try std.fmt.bufPrint(&buffer, "{f}", .{try init(null, .{ .ip4 = .loopback(1) })}));
    try std.testing.expectEqualStrings("lobby (127.0.0.1:1)", try std.fmt.bufPrint(&buffer, "{f}", .{try init("lobby", .{ .ip4 = .loopback(1) })}));
}

test "names are bounded and plain" {
    const address: IpAddress = .{ .ip4 = .loopback(1) };
    try std.testing.expectEqualStrings("lobby-1", (try init("lobby-1", address)).name());
    try std.testing.expectError(error.InvalidName, init("", address));
    try std.testing.expectError(error.InvalidName, init("has space", address));
    try std.testing.expectError(error.InvalidName, init(&@as([max_name_len + 1]u8, @splat('a')), address));
    try std.testing.expectError(error.InvalidPort, init("lobby", .{ .ip4 = .loopback(0) }));
}
