# Resource limits

Bifrost enforces these itself, before and independently of plugins. Everything here is in `[limits]` of
`config/bifrost.toml` unless noted. "Per worker" limits multiply by `[server] workers`.

## Connection stages

A player's stage is checked about once a second. Entering a new stage restarts its clock.

| stage | ends when | limit | default |
|---|---|---|---|
| login | the player's Login is through and the backend accepted the proxy's (passthrough: the Login was seen) | `login_timeout_ms` | 30 s |
| resource packs | the client finishes the pack stack | `resource_pack_timeout_ms` | 10 min |
| joining | the client is in game | `join_timeout_ms` | 2 min |

Login includes backend dialing and the backend's own login, so a slow or retried dial counts against it.
`connect_timeout_ms` applies separately to gathering an offer, receiving a signaling answer, and establishing
the connection. Transfers keep their own `[transfer]` phase and total timeouts.
A player that runs out of time gets a "Timed out" disconnect (managed mode) and its link, backend connection and
queues are freed. Passthrough stops reading the Bedrock session after the Login, so from then on only the
transport notices a dead peer.

## Admission

Every session takes a slot in one admission shared by all workers before Bifrost reads anything from it, and
keeps a pending slot until its login is through.

| what | scope | limit | default |
|---|---|---|---|
| players | whole proxy | `[server] max_players` | 4096 |
| players from one IP | whole proxy | `[server] max_players_per_ip` | off |
| sessions still logging in | whole proxy | `max_pending_logins`, at most `max_players` | 512 |
| the same, from one IP | whole proxy | `max_pending_logins_per_ip`, tightened under protection | 32 |
| verified accounts | whole proxy | one session each | |

A login is through once it is verified (managed) or the observer stopped watching it (passthrough). Managed mode
claims a backend and dials it only after that, so a client that never proves an Xbox identity costs no backend
connection. Passthrough has to dial at once, since the backend answers the client's first packet.

An account that logs in again ends its older session with "Logged in from another location". Transfers stay on
their link, so they never take a new slot or count as a new connection.

## Protection

`[protection]` scores addresses and tracks how hard the proxy is pressed. Every connection adds a point to its
address, an abandoned login 3 and a failed one 7, and a point decays each second. An address that reaches 32
points is blocked for `block_ms`. An address someone verified a login from in the last 30 minutes is trusted:
its score halves with each verified login and always uses the normal bar, so one bad client behind a shared NAT
or CGNAT has to fail far more often before it locks out the rest. The table holds 4096 addresses and gives up the stalest unblocked, untrusted
one when full, so a flood of spoofed or rotating addresses can't grow it. Loopback is never scored.
A blocked address is refused once its connection is up, before anything is read from it, so it still costs a
NetherNet handshake; the signaling limits below bound that.

Once a second Bifrost samples the pending logins, the busiest worker's busy time, queued bytes, login failures
against passed logins and signaling rejections, and picks a level:

| level | when (any one) | effect in `enforce` |
|---|---|---|
| normal | | |
| elevated | 60% of pending slots in use, a worker 70% busy, 70% of `total_pending_bytes` queued, 10+ failed logins a second outnumbering passed ones 2:1, 50+ signaling rejections a second | blocking at 16 points, half the per-IP pending share, logins time out after 20 s |
| severe | 90% pending, 90% busy, 90% queued, 50+ failed logins a second outnumbering passed ones 9:1, 200+ signaling rejections a second | blocking at 8 points, a quarter of the per-IP pending share (half for trusted addresses), logins time out after 10 s, and while half the pending slots are taken, untrusted addresses get in only at `new_addresses_per_second` |

The connection rate alone never raises the level, so a wave of real players reconnecting after a restart stays
normal as long as their logins go through. The level rises after two samples in a row and steps down one level
per `recovery_ms` of quiet. Established players are never touched, and a trusted address keeps its share.

`monitor`, the default, does everything except refuse: it logs level changes and counts what enforce would have
refused in `bifrost_protection_would_refuse_total`. The hard caps in the table above apply in every mode.

## Signaling

| what | scope | limit | default |
|---|---|---|---|
| NetherNet handshakes in flight | whole proxy | `[nethernet] max_negotiations` | 32 |
| the same, from one IP | whole proxy | `[nethernet] max_negotiations_per_ip` | 4 |
| one HTTP signaling request | per request | fixed | 13 s, 3 s to send it, 64 KiB offer |
| open HTTP signaling connections from one IP | whole proxy | 4, or `max_negotiations_per_ip` if higher | 4 |
| join requests a second | whole proxy | `[nethernet] max_joins_per_second` | 128 |
| the same, from one IP | whole proxy | `[nethernet] max_joins_per_second_per_ip` | 4 |
| HTTP signaling workers | whole proxy | 4 × `max_negotiations`, clamped to 64–512, with at least `max_negotiations` workers | 128 |
| finished handshakes waiting for a worker | per worker | fixed | 64 |

A handshake over these limits gets HTTP 503 before any WebRTC state is created. ICE, DTLS and SCTP must finish
within 10 s of applying the client's offer. Idle or slow sockets each hold a worker, which is why there are
far more workers than one address may hold connections. Players behind one NAT share the per-IP counts, IPv6 counts per /64 and loopback is exempt.

RakNet players skip signaling and have their own:

| what | scope | limit | default |
|---|---|---|---|
| RakNet connections a second from one IP, and as many server list pings on top | whole proxy | `[raknet] max_handshakes_per_second_per_ip`, burst of 2x | 20 |
| RakNet connections a second, and pings, from everyone | whole proxy | fixed | 20,000 each |
| RakNet connections, joining included | whole proxy | `max_players` + 256 | 4352 |
| one RakNet handshake | per connection | fixed | 5 s |
| connected RakNet players waiting for a worker | whole proxy | fixed | 256 |

Nothing is kept for an address before it answers with the cookie it was sent, so spoofed addresses cost no memory.

Players are expected to reach the signaling port directly. Forwarding headers such as `X-Forwarded-For` are not
trusted, so behind another HTTP proxy or CDN every player shares that proxy's address and the per-IP limits apply to
all of them together. Raising `max_negotiations_per_ip` raises the per-IP connection cap with it, but such a setup
is not supported.

`[server] max_players_per_ip` counts the address ICE settled on, so players behind one NAT or relayed through
one TURN server share it, and IPv6 players share their /64. A player whose address ICE can't report only counts against the global limits and is never scored.

## Memory

| what | scope | limit | default |
|---|---|---|---|
| packets waiting for a backend dial, the managed login or a transfer target | per player | `pending_packets` / `pending_bytes` | 64 / 1 MiB |
| room past that for the batch a transfer target already has in flight | per transfer | fixed | 1024 packets / 4 MiB |
| the same queues, all players together | whole proxy | `total_pending_bytes` | 256 MiB |
| one NetherNet message | per connection | fixed | 2 MiB |
| received messages not yet read | per connection | fixed | 512 KiB / 512 messages |
| messages sent but not yet taken by the peer | per connection | fixed | 1 MiB queued behind SCTP's own 1 MiB send buffer, then reading stops (see below) |
| what SCTP had accepted when the peer closed while reading was paused | per connection | fixed | 1 MiB / 1024 messages |
| one RakNet message | per connection | fixed | 2 MiB |
| RakNet messages received and not yet read | per connection | fixed | the sender is held back at 1 MiB / 4096 messages, the connection closes at 9 MiB / 16,384 |
| RakNet messages sent and not yet on the wire | per connection | fixed | reading stops at 1 MiB, the connection closes at 5 MiB |
| Bedwire buffer pools | per worker | fixed, sized by the packet limits | 2.5 MiB for the passthrough observer |
| plugin messages, posts, actions and injections | whole proxy / per plugin | fixed | 1024 / 256 items |
| copied injection payloads | whole proxy / per plugin | fixed | 4 MiB / 1 MiB |
| plugin tasks | whole proxy / per plugin | fixed | 128 / 32 |
| tracked entities | per player | fixed | 1024, about 100 KiB |

`total_pending_bytes` is a reservation taken before each copy and given back exactly once when the queue is
flushed, cleared or freed. A player that would go over it is disconnected; a transfer that would go over it fails
before commit and the player stays where they were. Refusals are counted and reported every minute.

Every link holds two connections, one to the player and one to the backend. Their receive queues and
scratch buffers are reserved up front but only touched as they fill, so an idle player costs far less than the
limits above.

## CPU

| work | scope | limit | default |
|---|---|---|---|
| login signature checks (`[auth] mode = "verify"`) | per worker | `logins_per_second`, burst 2x | 100/s |
| decompressed bytes from a player | per player | `player_bytes_per_second`, burst 4x or at least 4 MiB | 8 MiB/s |
| packets from a managed player | per player | `player_packets_per_second`, burst 4x | 4096/s |
| bytes read from one player per turn | per worker | fixed, then the link waits for the next turn | 1 MiB |
| concurrent transfers | per worker | `[transfer] max_concurrent` | 64 |
| messages handled per link per turn | per worker | fixed | 64 each way |
| ICE, DTLS and SCTP | whole proxy | `[nethernet] threads` | one per core, up to 4 |

A throttled login is told the server is busy (managed mode) before any signature is checked. Before login a
batch holds a single packet and the handshake frame is capped, so a compressed bomb is refused before it inflates.
A player over their packet or byte rate is disconnected as a flood; in passthrough this only applies until the Login is through, and
unreliable messages are dropped until then, since the meter and the Login check only see the reliable channel.
With a packet limit, Bifrost decodes player batches to count packets and reuses unchanged frames when compression matches.
Only a zero packet limit allows opaque player relay, which counts bytes on the wire. Backend traffic is unmetered.
Plugin transfer and action calls past `max_concurrent`, or to a draining or full
backend, get `BUSY`.

## Backpressure

Once 1 MiB is queued for a player behind what SCTP itself holds (up to another 1 MiB), Bifrost stops reading that
player's backend until the queue drains to half.
The backend's receive queue then fills and SCTP stops taking from it, so its own flow control slows it down and
nothing is dropped or reordered. Plugin injections to a peer that far behind get `BUSY`. A player whose queue doesn't
drain back to half within `slow_player_timeout_ms` (5 s) is disconnected with "Connection too slow". The clock
restarts every time the queue drains to half, so a resource pack download that keeps refilling it isn't cut off
however long it runs. Before the player is in game, a link that still delivers at least 64 KiB per timeout keeps
going too: nothing it waits for goes stale, and the login, resource pack and join timeouts bound how long it can
take, so a client too slow for a large pack gets "timed out downloading resource packs" instead. In passthrough
Bifrost can't see the stages after login, so there the half-way rule applies. The disconnect logs the bytes still
queued, what was delivered meanwhile and what SCTP holds unacknowledged, which tells a stalled transport from a
slow one.

A backend that falls 1 MiB behind also stops Bifrost reading from its player. The threshold leaves room for
another full-size frame. The transport wakes a waiting link when its send queue drains to half, and the
once-a-second sweep also revisits a stalled player-side queue.

During a transfer, what the target sends waits until the client is in its dimension. Once that hold reaches
`pending_bytes` the target isn't read either, so its own flow control slows it down instead of the transfer
failing, and the batch already on its way still fits. A target held back this way doesn't start the player's
`slow_player_timeout_ms` clock, since it's the client loading the new world that's being waited on, not its
connection.

Closing a connection waits, for up to 2 s, until the far end has acknowledged everything already sent, so a
Disconnect reason or a player's last packets still arrive at the proxy and go on to the backend. A receive queue
with less than 256 KiB free stops SCTP reading; if the far end closes meanwhile, what SCTP had already accepted is
handed over on the close and read before the connection is let go, so a peer's last packets never go down with it.
Stopping the proxy tells managed players "Proxy shutting down" and gives every connection the same 2 s to
drain before it is closed.

## Diagnostics

Rejected connections log at most one warning every 10 s per worker, with a count of the ones skipped. The minute
report adds a line with rejections, timeouts, throttled logins, floods, slow players, queue refusals and queued
bytes whenever any of them is non-zero. The same counters are in `Stats`.

## Plugins

A plugin logging more than 200 lines a second has the rest dropped until the next second, and the count is logged.

Native plugins run inside the proxy process. The limits above cover what they can ask Bifrost to queue or send,
but a plugin can still allocate, block or crash on its own; there is no sandbox. Only load plugins you trust.
