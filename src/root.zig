const builtin = @import("builtin");
const loader = @import("config/loader.zig");
const Observer = @import("protocol/Observer.zig");

// The privately linked TLS objects need Iris's entropy callback even for filtered tests.
comptime {
    if (builtin.os.tag == .linux) _ = @import("iris").tls;
}

pub const version = @import("build_options").version;
pub const Config = @import("config/Config.zig");
pub const log = @import("log.zig");
pub const Diagnostic = loader.Diagnostic;
pub const loadConfig = loader.loadFile;
pub const parseConfig = loader.parse;

pub const Proxy = @import("proxy/Proxy.zig");
pub const Workers = @import("proxy/Workers.zig");
pub const Admission = @import("proxy/Admission.zig");
pub const Budget = @import("proxy/Budget.zig");
pub const Stats = @import("proxy/Stats.zig");
pub const Backend = @import("backend/Backend.zig");
pub const Health = @import("backend/Health.zig");
pub const NetherNet = @import("net/NetherNet.zig");
pub const Listener = @import("net/Listener.zig");
pub const RakNet = @import("net/RakNet.zig");
pub const Peer = @import("net/Peer.zig");

pub const Auth = Observer.Auth;
pub const Keys = Observer.Keys;
pub const loadIdentity = @import("nethernet").identity_file.loadOrCreate;
pub const setNativeThreads = @import("nethernet").Peer.setNativeThreadPoolSize;
pub const enableNativeTrace = @import("nethernet").Peer.enableNativeTrace;
pub const Managed = @import("session/Managed.zig");
pub const Plugins = @import("plugin/Plugins.zig");
pub const plugin_abi = @import("plugin/abi.zig");
pub const loadProxyKey = @import("session/proxy_key.zig").load;
pub const exposedKeyMode = @import("session/proxy_key.zig").exposedMode;
pub const proxyKeyText = @import("session/proxy_key.zig").publicText;

// glibc gives the heap top back after every burst of frees and faults it in again on the next one,
// so keep a few MiB of slack
pub fn tuneAllocator() void {
    if (comptime builtin.os.tag != .linux or !builtin.abi.isGnu() or !builtin.link_libc) return;
    const top_pad = -2;
    _ = mallopt(top_pad, 4 * 1024 * 1024);
}

extern "c" fn mallopt(param: c_int, value: c_int) c_int;

test {
    _ = log;
    _ = Proxy;
    _ = Proxy.Link;
    _ = Workers;
    _ = Config;
    _ = loader;
    _ = Admission;
    _ = Backend;
    _ = Health;
    _ = @import("backend/Router.zig");
    _ = @import("proxy/Console.zig");
    _ = NetherNet;
    _ = Listener;
    _ = RakNet;
    _ = Peer;
    _ = @import("net/Iris.zig");
    _ = @import("proxy/Scheduler.zig");
    _ = @import("proxy/PacketQueue.zig");
    _ = Budget;
    _ = @import("proxy/Rate.zig");
    _ = @import("proxy/Guard.zig");
    _ = @import("proxy/Protection.zig");
    _ = @import("transfer/Queue.zig");
    _ = @import("session/proxy_key.zig");
    _ = @import("transfer/State.zig");
    _ = @import("content/nbt.zig");
    _ = @import("content/registries.zig");
    _ = @import("content/packs.zig");
    _ = @import("session/ClientState.zig");
    _ = @import("session/Gameplay.zig");
    _ = Managed;
    _ = @import("transfer/Handoff.zig");
    _ = @import("session/self_id.zig");
    _ = @import("session/commands.zig");
    _ = @import("plugin/Plugins.zig");
    _ = @import("plugin/Package.zig");
    _ = @import("plugin/Library.zig");
    _ = @import("plugin/abi.zig");
    _ = @import("plugin/Handles.zig");
    _ = @import("plugin/Packets.zig");
    _ = @import("plugin/Decoded.zig");
    _ = @import("plugin/injection.zig");
    _ = @import("plugin/Work.zig");
    _ = @import("plugin/sdk.zig");
    _ = @import("trace.zig");
    _ = @import("proxy/Metrics.zig");
}
