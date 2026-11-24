# Backend support

Bifrost reaches every backend over NetherNet, the same way a player does. A backend needs:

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

## Routing and Transfer packets

New players join the `[routing] join` backends and fall back to the `fallback` ones; without `[routing]` the
first `[[backend]]` takes them and the others are fallbacks in order. A backend's own Transfer packet to an address or name listed in `[[backend]]` moves
the player inside the proxy in managed mode, and is dropped when it points anywhere else unless `[transfer]
external = true`. See [Running Bifrost](operations.md#routing).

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
