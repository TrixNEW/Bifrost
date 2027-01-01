# Backend support

Bifrost reaches a backend over NetherNet unless its `transport` says otherwise, the same way a player does. A
NetherNet backend needs:

1. **HTTP signaling.** `POST /v1/join/<id>` with an `application/sdp` offer on the address in `[[backend]]`,
   answered with the SDP answer, as vanilla servers do. Bifrost uses a random decimal `<id>`. `GET /v1/join`
   should answer HTTP 200 with the server-list JSON. Its `players` field feeds the player count Bifrost shows.
2. **A `ReliableDataChannel`** carrying Bedrock batches without the `0xfe` header and without Minecraft's
   ServerToClientHandshake, since DTLS already encrypts the connection. The backend answers the Login with
   PlayStatus straight away. Bifrost sends nothing on the unreliable channel in managed mode and forwards it
   untouched in passthrough.
3. **A way to trust the proxy.** Bifrost proves its own key when it dials (`[nethernet] identity_file`, a
   self-signed ES384 identity in the SDP). It can't prove the player's key, because that needs the player's private
   key. So:
   - in **managed** mode Bifrost dials with the proxy key (`[session] proxy_key_file`, whose fingerprint is logged at startup) and
     re-signs the Login with it, and the backend must accept that key as an issuer;
   - in **passthrough** mode the backend gets the player's own Login and must skip comparing its key with the
     NetherNet identity for connections from Bifrost's key. Bifrost has already made that comparison itself.

Without the third point, a backend that checks the Login against the transport identity (gophertunnel and
Quark v6 both do for Xbox logins) turns every proxied player away. That is deliberate: the check is what stops a
replayed Login, and Bifrost doesn't try to work around it.

## RakNet backends

`transport = "raknet"` is for servers that only speak RakNet, such as PocketMine-MP. It needs managed sessions,
which run Bedrock's encryption that RakNet itself lacks. The backend has to:

- speak RakNet protocol 11 and Bifrost's Minecraft version on the UDP port in `address`. Its server list answer is
  the health check and supplies the player count;
- accept a Login signed by the proxy key. A server without proxy trust only takes it with its Xbox check off
  (`xbox-auth=off` in PocketMine-MP), and then **anyone who can reach that port joins as anyone**, so only Bifrost
  may be able to reach it;
- either answer the Login with the usual encryption handshake, or have encryption off and `encryption = false` set
  here. A backend that doesn't match the setting refuses every login.

`identity_key` pins the key the backend signs that handshake with. PocketMine-MP makes a new one every start, so it
can't be pinned. Without a pin the connection is encrypted but not authenticated: use a private network.

With ext-bedwire, point the backend at the server's UDP `raknet_port` and leave `raknet_encryption` enabled.
The PHP handler must verify the proxy-signed Login against Bifrost's public key before calling `acceptLogin()`.
The signaling allowlist applies only to NetherNet. Match Bifrost's protocol version in both the server options
and the PHP packet codec. Protocol 2259 adds a recovery profile byte to NetworkSettings.

## Backend addresses

Use `127.0.0.1:19133`, `[::1]:19133` or a hostname such as `factions.tunnel:19133` in
`[[backend]] address`. Give the backend an explicit `name` if the address exceeds the 48-byte name limit.
The Bifrost executable uses the system resolver, including `/etc/hosts` on Linux, outside the proxy worker
threads. Each new dial and health probe resolves the configured hostname again, subject to system caching.
Resolution failures follow the normal backend failover and health recovery rules. Existing connections keep
their negotiated ICE path. Keep `identity_key` set to the backend's public key when its address can change.

### Calagopus Tundra

Use the `.tunnel` hostname visible **inside the Bifrost container**. Tundra maps it to a loopback forwarder
in that container and opens one socket per offered port and protocol. Offer the backend's signaling port
as TCP. A successful `GET /v1/join` only verifies signaling.
[Tundra frontend plan](https://github.com/calagopus/tundra/blob/5265b2f1df83b3566ddf92075cdfa26539d1323f/tundra-node/src/node/plan.rs#L12-L47).

To carry ICE through Tundra, the backend must listen on a fixed UDP port or a bounded set of UDP ports that
it offers through Tundra. The SDP answer must advertise a candidate with the tunnel's numeric loopback
IP and an offered UDP port that reaches the corresponding ICE socket. Check the actual SDP and verify a
full join with gameplay traffic from the Bifrost container. The backend's container IP and arbitrary UDP
ports are usually unreachable over this tunnel. Bifrost uses the signaling address for HTTP and negotiates
UDP using ICE candidates from the SDP. See [Calagopus Offered Ports](https://calagopus.com/docs/panel/features/server/network/connections#offered-ports).

If the backend cannot advertise a usable tunnel candidate, use a routed private network for ICE or a
reachable TURN relay with `backend_ice = "shared"`. Private ICE mode gathers local candidates and disables
Bifrost's STUN/TURN servers for backend dials.

## Routing and Transfer packets

New players join the `[routing] join` backends and fall back to the `fallback` ones; without `[routing]` the
first `[[backend]]` takes them and the others are fallbacks in order. In managed mode, a backend's Transfer
packet first looks for a configured host and port, then for a configured backend name. Hostnames are
matched case-insensitively. Other destinations require `[transfer] external = true`.
See [Running Bifrost](operations.md#routing).

During a transfer the target sees the player's Login before the old backend sees them leave, so backends that
share inventories or other player data need to hand it over themselves. See
[Known issues](known-issues.md#limits-of-the-design).

## Quark v6

Quark v6 serves NetherNet through ext-bedwire, with HTTP signaling on `network.port`. The tested pins
use Bedrock protocol 2225 (1.26.60) and Bedwire 0.8.0 on both sides. Bifrost uses NetherNet 1.11.2
and Quark's ext-bedwire 0.5.6 uses 1.11.1. The patch difference is a Linux listener mode fix for I/O
runtimes such as Bifrost's, while ext-bedwire uses threaded I/O.

Since Quark `acad4380b` (branch `v6.0.0`) it can trust Bifrost. Startup logs the key's fingerprint at info and
the full key at debug ("Proxy key MHYw..."), so run once with `[logging] level = "debug"` and copy the key into
`server.toml`:

```toml
[network]
trusted-proxy-keys = ["MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAE..."]
```

- **managed** dials with the proxy key and signs the Login with it, so one key covers both. Quark takes the
  name, UUID and XUID from the verified Login. Enable `network.proxy-only` to require managed forwarding
  and restrict admission to the configured proxies.
- **passthrough** dials with `[nethernet] identity_file`, and that is the key logged. Quark verifies the forwarded
  Xbox Login as usual and only skips comparing it with the NetherNet identity. This requires `network.proxy-only = false`.

Managed Logins also carry a signed `PlayerAddress` claim, which Quark `a2cf1f81e` and newer use as the session
IP. Passthrough has nowhere signed to put it, so Quark sees Bifrost's address there. With `[auth] mode = "off"`
Bifrost dials with a throwaway key, so no backend can be set up to trust Logins nobody verified. See the
[setup guide](setup.md) for the recommended configuration.

Quark honours a proxy-signed Login only on a NetherNet connection whose identity is a trusted key, and the
identity assertion proves the dialer holds that key. A trusted proxy can log in as anyone, so list only proxies
you run. Older Quark builds have none of this: there, managed works only with `xbox-auth = false` and without
XUIDs, and passthrough doesn't work at all.

The [Quark integration test](testing.md#quark-integration) uses Quark's native transport and a synthetic
Bedrock client with fixture-signed logins.

## Other backends

gophertunnel-based servers (`minecraft.NetherNet`) behave like older Quark builds: they check the Login key against the
NetherNet identity whenever the Login is authenticated, and have no proxy trust either. How vanilla BDS treats a
proxied connection wasn't checked. Bifrost was tested against its own in-process backends built on bedwire and
nethernet-zig, not against any of these servers.
