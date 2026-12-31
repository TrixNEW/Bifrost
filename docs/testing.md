# Testing

| command | runs |
|---|---|
| `zig build test` | unit and integration tests, in-process players and backends over real NetherNet connections |
| `zig build bench-test` | benchmark accounting and cleanup |
| `zig build stress -Doptimize=ReleaseSafe` | the integration tests again, never from cache; `-Dsoak=N` repeats the churn tests |
| `zig build fuzz-test --fuzz=1M` | Linux only, native packet decoding and injection validation |
| `sh tools/tsan.sh` | Linux only, the suite under ThreadSanitizer (Zig code only, libdatachannel isn't instrumented) |
| `zig build bench -Doptimize=ReleaseFast` | throughput, latency, joins and memory, see `tests/bench/baseline.md` |

CI runs format, the suite in Debug, ReleaseSafe and ReleaseFast on Linux and Windows, and three stress passes. The
nightly job runs a 25-round soak and the benchmarks.

The default suite uses players and backends built with bedwire and nethernet-zig. Opt-in tests also use running
Quark v6 backends, managed through Bifrost's public entry point with fixture-signed logins and in passthrough with
self-signed ones.

## Quark integration

Start two disposable Quark instances on reachable loopback addresses with separate data directories, identical
resource packs, and `network.proxy-only = true`. Generate a disposable managed Bifrost key using the
[setup guide](setup.md) and add the public key to both Quark allowlists. Copy
[`tests/support/quark/BifrostInterop.php`](../tests/support/quark/BifrostInterop.php) into each instance's `plugins`
folder: it empties the player's inventory on join and then opens a virtual container holding a diamond.

```sh
zig build stress -Dtest-filter='Quark proxy-only' \
  -Dquark-backends=127.0.0.1:19133,127.0.0.1:19134 \
  -Dquark-proxy-key=/path/to/disposable/bifrost-proxy.key
```

The test checks direct admission, managed login, spawning, chunk-radius changes, taking the diamond with an item
stack request, six backend switches with a virtual container open each time, and reconnect. Each switch has the
proxy close the old container and answer for it while the next backend opens its own under the same session ID.

For Iris, configure two **disposable** Linux Quark servers with the same plugin and a managed
Bifrost configuration containing exactly two Iris backends. Use absolute paths for keys and sockets.
The test uses fixture Xbox keys and the proxy signing key from the configuration. It exercises the same
join, inventory, transfer and reconnect sequence. Run it separately with Unix and mTLS settings.
Add `-Dsoak=10` for 60 consecutive handoffs before reconnecting.

```sh
zig build stress -Dtest-filter='Quark Iris' -Dquark-iris-config=/path/to/test/bifrost.toml
```

### Movement and combat latency

Start disposable Quark backends with the interop plugin and `BIFROST_BENCHMARK=1`.
Use a flat world with no spawn protection or movement plugins. Reuse the same world,
worker count, proxy key, player count and build mode for each transport. Point the test at
one managed configuration per run. A fixture client connects over NetherNet for every mode.

```sh
zig build stress -Doptimize=ReleaseFast -Dtest-filter='Quark movement' \
  -Dquark-benchmark=/path/to/test/bifrost.toml -Dquark-players=8
```

The benchmark starts the configured worker pool, shared admission and backend health checks.
It verifies signaling and login against test keys. All clients dial from loopback, so the
configured per-IP limits apply to the whole run. Record those limits with the results.
For a private loopback fixture offering 25 joins/s, the following settings reproduce the
old fixture's 64 negotiation slots while making the join rate explicit. Keep these
settings out of deployed configurations.

```toml
[nethernet]
max_negotiations = 64
max_negotiations_per_ip = 64
max_joins_per_second = 128
max_joins_per_second_per_ip = 128
```

Set the proxy and backend player limits high enough for the requested load. The fixture
accepts 1 to 500 players. Set `BIFROST_PLAYERS` on the compiled test process to override
`-Dquark-players` without recompiling. `BIFROST_JOIN_MS` sets the interval between new
connections (40 ms by default). Each launch is scheduled relative to the start of the run.
Clients sign in with distinct keys and XUIDs, consume incoming traffic and answer stack
pings while waiting for the last spawn. Each then sends 200 ordered PlayerAuthInput and attack pairs, varying
the requested chunk radius and performing a checked virtual-container transaction.
A timeout, missing chunk traffic, failed stack request or missing inventory open fails the run.
The fixture places a dummy two blocks ahead and cancels its damage. Quark sends markers from PlayerMoveEvent and EntityDamageByEntityEvent. The
client waits for both before sending the next pair. Percentiles cover send to returned marker
including client transport, proxy processing, server scheduling and the return trip.
This is a closed-loop workload. Always report completed pairs per second and active time
with percentiles because a slow response delays the next input. Each completed player
also reports launch delay, connection time, login through StartGame, time to spawn,
time to the target marker and the first two response times in microseconds.
The elapsed total includes joining and shutdown. Active time starts at the shared barrier
and includes client teardown. A round trip exceeding five seconds fails the run. The p99.9
statistic uses nearest rank, so at one player it is the maximum of only 200 samples.
Each worker records the time from scheduling a link to servicing it in power-of-two microsecond
buckets. This includes join and shutdown work. Iris wakeups count eventfd notifications
consumed by the proxy. Context switches are reported separately by GNU time.

Allocation counts cover the proxy fixture's Zig allocator
after startup, excluding PHP and native library allocations. For CPU time and peak RSS, run the
compiled test binary under `/usr/bin/time -v` with the same build mode and player count for each
transport. These process figures include the synthetic clients and exclude the Quark processes.
Movement events can wait for a server tick. This test
does not measure sustained capacity, determine whether a hit should count, or exercise Lumos.
Run the [raw transport benchmark](../tests/bench/raw.md) for a tick-independent comparison.
The [measured results](results/iris.md) include failed runs and measurement limits.

### Optional combat timings

Set `BIFROST_COMBAT_TRACE=1` on the managed proxy or the Quark benchmark to print a summary
per worker at teardown. Each worker keeps the latest 4096 attack and feedback samples. Tracing
decodes otherwise opaque batches, so leave it off for baseline comparisons.

Ingress starts when the worker begins processing a frame. Attack timings cover the plugin chain,
ingress to backend enqueue, and enqueue to the first nonblocking Iris flush attempt. A flush
doesn't confirm delivery. Frames still in the fallback queue have no flush sample. Feedback
timings run from backend ingress to client enqueue for SetActorMotion, ActorEvent and UpdateAttributes.
Verdict counts include both directions. Cancelled packets have no send time. Samples carry
no identities or packet contents and don't establish which attack caused a response.

### Passthrough

For passthrough, start a third instance with `proxy-only` and `xbox-auth` off and the same plugin. The test logs in
with a self-signed token, as an offline client does, then checks the same container and stack request and a
reconnect:

```sh
zig build stress -Dtest-filter='Quark passthrough' -Dquark-passthrough=127.0.0.1:19135
```

## Real-client checks

These checks need a Bedrock 1.26.70 client signed in to Xbox and Microsoft's signing keys.

1. Start Quark with `xbox-auth = true` on a private address, say `10.0.0.2:19133`, and note its log.
2. Configure Bifrost as in the [setup guide](setup.md): managed sessions, `[auth] mode = "verify"`, Quark as the
   only `[[backend]]`. Start it once at debug level and copy the logged proxy key into Quark's `trusted-proxy-keys`. Restart Quark
   and check it logs `Trusting 1 proxy key(s)`.
3. Set `[logging] level = "debug"` in Bifrost so handshake stages and dial times show.
4. In the client, add Bifrost's address and port as a server. The server list should show Bifrost's MOTD and
   Quark's player count.
5. Join. Bifrost should log `<name> joined lobby from <ip>`, and Quark should show the same name, XUID and the
   player's real IP rather than Bifrost's.
6. Walk, fight, open a chest and a form, chat, and run `/` commands, plugin ones included.
7. With a second Quark as `[[backend]] survival`, run `send <name> survival` on Bifrost's console, both into the
   same dimension and into the nether. The player should arrive without a loading-screen hang, ghost entities, a
   form or title left over, or a disconnect; Bifrost should log `moved lobby -> survival in ...`.
8. `kick <name>` and `stop` should show the reason on the client.
9. Repeat 4 and 5 from behind a NAT (a phone on mobile data) and, for Docker or Pterodactyl, with
   `advertise_addresses` set and then with `udp_mux = true`.

For 1.26.70, also check:

10. With `BifrostInterop.php` on both backends, take the diamond into the hotbar, then `send` the player while the
    container is open. It should close on the client, the next backend's container should open and accept moves,
    and closing it by hand should work. Repeat five switches back and forth within a minute.
11. Move, split, drop and craft items on each backend and after a switch; Quark's debug log should show no
    `ItemStackRequest ... failed`.
12. On a backend or pack that defines a recipe with a molang ingredient, the recipe should show in the recipe book
    and craft. No capture has confirmed its `tags` encoding yet.
13. Have a backend plugin send PlayerVideoCapture start and then stop; the client should follow both without a
    disconnect. No capture has confirmed the twice-written action yet.
14. Join with each `sctp_recovery_profile` (`default`, `balanced`, `fast`) under about 5% packet loss; the client
    should stay connected.
15. Play with a controller and a mouse together; `/lumos ml collect` should record `gamepad_and_mouse`.
16. With `[session] mode = "passthrough"` and Quark's `proxy-only` off, join with Xbox sign-in on Quark.
17. Load Bifrost-AccountGuard in managed mode and join with accounts below and above its minimum age.

A failing join is easiest to read with `level = "trace"`, which adds NetherNet's signaling and ICE diagnostics:

| log | stage |
|---|---|
| nothing at all for the attempt | the client never reached signaling: wrong address, TCP port blocked |
| `Turning away a connection` | admission: full, per-address cap, no backend available |
| at trace, NetherNet answers the offer but no connection follows | ICE never found a UDP path: advertised addresses or the UDP port range |
| `Connection from ... closed before login` | the client left or broke off during Login, the reason follows |
| `Rejected a login` | Xbox verification: stale keys, clock skew, or a replayed login |
| `Can't reach <backend>` | Bifrost to backend: signaling, proxy key not trusted, or the backend's UDP ports |
| `Managed session ... failed` | protocol mismatch between the client, Bifrost and the backend |
