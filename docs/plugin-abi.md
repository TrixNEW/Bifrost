# Plugin ABI v1

The contract between Bifrost and native plugins, as declared in
[`include/bifrost_plugin.h`](../include/bifrost_plugin.h). Zig plugins get the same thing through the
`bifrost_plugin` module. v1 is frozen: nothing below changes meaning, moves or disappears; it can only grow in the
ways listed under [Versioning](#versioning).

## Trust

Plugins are native code loaded into the proxy's process. They are trusted completely: a crash, an infinite loop or
memory corruption in a plugin takes the whole proxy down. There is no sandbox or process isolation. Constructors and `DllMain` may run before manifest validation,
including for rejected libraries. Manifest validation does not establish trust.

No exception may cross into Bifrost, from `bifrost_plugin_init` or any callback. With C++17 or newer the header
makes the entry point and every callback type `noexcept`, so passing a function that might throw doesn't compile, and
an exception that escapes anyway calls `std::terminate` instead of unwinding through Bifrost. Catch inside.

## Loading

Plugins are single shared libraries with embedded `plugin.toml` metadata, described in
[`plugins.md`](plugins.md). `bifrost_plugin_init(host, plugin)` is called once, on the main thread, before any player connects. Fill in
`plugin` (`name`, `plugin_version`, `capabilities`, optionally `state` and `shutdown`) and register everything you
need; subscriptions and commands can't be added later. Returning anything but `OK` unloads the plugin and fails
startup. Bifrost refuses a plugin whose `abi_version` differs from `BIFROST_ABI_VERSION`, whose `struct_size` is
smaller than it knows, or that asks for a capability bit it doesn't know. It also refuses one that subscribes to
events, hooks packets, registers commands or registers a protocol without declaring `EVENTS`, `PACKETS`, `COMMANDS`
or `PROTOCOLS`, and `spawn_task`
returns `UNSUPPORTED` without `TASKS`. `GAMEPLAY` and `ENTITIES` switch on the matching tracking described in
[Gameplay and entity information](#gameplay-and-entity-information). Whatever a refused plugin registered is dropped with it. `spawn_task` and
`post` also return `UNSUPPORTED` until initialization, metadata validation and registration all succeed, including
from `shutdown` when loading fails, so no queued callback can outlive a refused plugin.

`name` (up to 64 bytes) and `plugin_version` (up to 64 bytes) are required and must be printable UTF-8: no control
characters, and no `NULL` pointer with a non-zero length. A plugin can also call `set_description` with up to 256
bytes of the same. Bifrost checks and copies all three when `bifrost_plugin_init` returns, so they only have to stay
valid until then, and logs them as the plugin loads. Bifrost pre-fills `name` and `plugin_version` from the
manifest so plugins may leave them unchanged. Values written by the plugin must equal the embedded
`plugin.toml` exactly, and its `description` replaces whatever `set_description` set. Two plugins can't share a name,
ignoring ASCII case.

`shutdown(state)` runs once, after every worker has stopped and every task has finished or been canceled, newest
plugin first. Stop any threads you started before it returns; Bifrost unloads the library right after. It also
runs if `bifrost_plugin_init` returned `OK` and Bifrost then refused the plugin, but never after a failed init.

Once shutdown begins, valid new messages, posts and tasks return `UNSUPPORTED`; valid packet and transfer submissions return `CANCELED`.
Calls already in progress can still be queued. Messages, posts, tasks and packets are settled during teardown;
a queued transfer can be abandoned when shutdown disconnects its player. When embedding Bifrost, stop and
join workers, unload plugins, then destroy workers before deinitializing the plugin runtime and its I/O runtime.

## Embedded manifest export

Dynamic plugins must also export `bifrost_plugin_get_manifest(bifrost_str *out)`.
Return `INVALID_ARGUMENT` for null `out`, otherwise return `OK` and static UTF-8 TOML bytes with an explicit
length of 1 to 4096 bytes. The bytes remain valid until unload and require no allocation.
Bifrost validates the pointer/length shape before parsing and copies the bounded name, version and
description fields into host-owned storage. Retrieval and parsing happen once per load at startup.
This independent export does not change ABI v1 layouts or packet callback costs.

## Threads

Callbacks may run concurrently, so they must be quick and thread-safe. Never block in
one; anything slower than `slow_plugin_callback_ms` on a worker is logged. Player events, packet hooks, commands and task
completions for a live player run on that player's worker. Completions without a live player can run on a task
thread or the teardown thread and report `BIFROST_NO_WORKER`. `PROXY_STARTED` runs on whichever worker starts first,
and `PROXY_STOPPING` on whichever thread stops the proxy.

Callbacks for one live player never overlap. Bifrost holds no lock while it calls a plugin, so callbacks may call host
functions, including ones that queue more work for the same player; that work runs after the callback returns,
never inside it.

| host function | where it may be called |
|---|---|
| `log`, `worker_count`, `backend_count`, `backend_name`, `player_name`, `player_info`, `player_account`, `player_protocol`, `security_stats`, `send_message`, `send_packet`, `post`, `disconnect`, `request_transfer` | any thread |
| `network_stats`, `player_gameplay`, `find_entity`, `list_entities` | a callback on this player's worker, use `post` from other threads |
| `transfer`, `spawn_task` | inside a callback Bifrost is running |
| `subscribe`, `subscribe_packet`, `register_command`, `register_command_info`, `set_description`, `register_protocol` | inside `bifrost_plugin_init` |

A restricted call made from your own thread returns `WRONG_THREAD` and does nothing. To act on a player from your
own thread, `post` to their worker and make the call from the `done` callback.

## Memory

Everything Bifrost passes in (events, packets, commands, task results and the strings inside them) is borrowed and
only valid until the callback returns; copy what you keep. Strings and buffers you pass to Bifrost are copied before
the call returns. `backend_name` returns a string that lives as long as the proxy. `user` and `state` pointers are
yours; Bifrost only hands them back.

## Host functions

Every function returning `bifrost_status` returns `OK` or one of the codes listed, plus `FAILED` if Bifrost runs out
of memory.

| function | does | statuses |
|---|---|---|
| `log(level, message)` | logs under the plugin's name | none |
| `subscribe(kind, callback, user)` | calls `callback` for every event of `kind` | `INVALID_ARGUMENT` for an unknown kind, no callback or a duplicate; `TOO_LATE` after init |
| `subscribe_packet(direction, id, phase, flags, callback, user)` | hooks one packet id in one direction, managed mode only | `UNSUPPORTED` in passthrough; `INVALID_ARGUMENT` for a bad direction, id or phase, an unknown flag, no callback or a duplicate; `TOO_LATE` |
| `register_command(name, callback, user)` | same as `register_command_info` with no description and permission `ANY` | as below |
| `register_command_info(info)` | claims a `/command` and advertises it to clients, managed mode only | `UNSUPPORTED` in passthrough; `INVALID_ARGUMENT` for a name outside `[A-Za-z0-9_-]{1,32}`, a name already taken, a description over 256 bytes or not UTF-8, an unknown permission, no callback or a short `struct_size`; `TOO_LATE` |
| `set_description(description)` | sets the description shown when the plugin loads; calling it again replaces it | `INVALID_ARGUMENT` for over 256 bytes, not printable UTF-8 or a `NULL` pointer with a length; `TOO_LATE` |
| `backend_count()` | number of configured backends | none |
| `backend_name(backend, name)` | name of a backend | `INVALID_ARGUMENT` for an unknown backend or no `name` |
| `player_name(player, out, capacity, len)` | copies up to `capacity` bytes of the name and sets `len` to its full length | `STALE_HANDLE` after the player left (before authentication the name is empty); `INVALID_ARGUMENT` for no `len` or no `out` with a capacity |
| `transfer(player, backend)` | asks to move a player; while running, the outcome arrives as `TRANSFER_COMPLETED` or `TRANSFER_FAILED` | `INVALID_ARGUMENT` for an unknown backend; `STALE_HANDLE`; `BUSY` when the worker's transfer mailbox is full; `UNSUPPORTED` during init; `CANCELED` while shutting down |
| `worker_count()` | number of workers | none |
| `spawn_task(player, run, done, user)` | runs `run` on a shared task thread, then `done` once | `UNSUPPORTED` without `TASKS`, during init or while shutting down; `INVALID_ARGUMENT` for no `run` or `done`; `BUSY` past 128 tasks in total or 32 per plugin |
| `send_message(player, text)` | sends the player a chat message, managed mode only | `UNSUPPORTED` in passthrough or while shutting down; `INVALID_ARGUMENT` for empty, over 1024 bytes or not UTF-8; `STALE_HANDLE`; `BUSY` past 1024 queued messages, posts, injections and actions in total or 256 per plugin |
| `post(player, done, user)` | runs `done` once on the player's worker | `INVALID_ARGUMENT` for no `done`; `STALE_HANDLE`; `BUSY` as for `send_message`; `UNSUPPORTED` during init or while shutting down |

`done` from `spawn_task` and `post` always runs exactly once. Its `bifrost_task_result.status` is `OK` on the
player's worker, `STALE_HANDLE` if the player left or the proxy stopped while it ran, or `CANCELED` if the proxy stopped before `run` started. A task
spawned with no player (`id` 0) finishes with `OK` on the task thread itself. Its `done` is a Bifrost callback and
may call `transfer` and `spawn_task`, subject to their usual limits and shutdown checks. The callback scope belongs
to the current thread and ends when `done` returns. `run` cannot make callback-only calls. Task threads execute `run` and
completions without a live player. `run` may block, but a stuck task holds a thread and delays shutdown.

## Callbacks

- **Events** get a `bifrost_event`. Only `TRANSFER_REQUESTED` passes a `bifrost_transfer_decision`; set `action` to
  `CANCEL`, or to `REDIRECT` with a `backend`. Other events pass `NULL`.
- **Packets** get the whole packet, header included, in `bytes`. Return `PASS`, `CANCEL` or `REPLACE` after writing
  a whole replacement packet into `replacement` (up to `replacement_capacity`, 64 KiB) and setting
  `replacement_len`. A replacement that doesn't decode or changes the packet id or either split-screen sub-client
  index is dropped and counted as an error. Later hooks on the same packet see the latest replacement;
  a `CANCEL` stops the rest. Proxy state, such as
  what gets cleaned up on a transfer and the transition into game, follows what was actually delivered.
  Headers must use the protocol's canonical varint encoding. With `BIFROST_PACKET_VALIDATED` the hook
  only sees packets that decode; validation is shared until an accepted replacement changes the packet.
- **Commands** get the lowercase `name` and the trimmed `args`. A plugin command replaces a backend command with the
  same name, both in autocomplete and when run.

### Typed packet fields

Check `BIFROST_HOST_HAS(host, decode_packet)` and `BIFROST_HOST_HAS(host, encode_packet)` before using the
extension. ABI version 1 and the existing packet layout are unchanged. Subscribe with `BIFROST_PACKET_FIELDS`
to enable these functions for that callback; this flag does not decode the packet automatically. Raw access,
replacement and cancellation continue to work as before.

Raw-only callbacks can inspect the whole packet without requesting fields or calling the decoder:

```cpp
#include <span>

bifrost_packet_action onRaw(void *, bifrost_packet *packet) noexcept {
    const std::span<const uint8_t> bytes(packet->bytes.ptr, packet->bytes.len);
    return bytes.empty() ? BIFROST_PACKET_CANCEL : BIFROST_PACKET_PASS;
}
```

Register this callback with flags `0`. The bytes include the header and borrow host memory until the callback
returns. A fields-enabled callback has the same raw access and can choose whether to call `decode_packet`.

| type | output | fields |
|---|---|---|
| `BIFROST_PACKET_TYPE_TEXT` | `bifrost_text` | all twelve message types, source, message, localization, XUID, platform ID, optional filtered message, and up to four parameters |
| `BIFROST_PACKET_TYPE_CHUNK_RADIUS` | `bifrost_chunk_radius` | signed radius and unsigned maximum radius |

`decode_packet(context, packet, type, out, capacity)` fills the matching structure. Pass the current callback's
packet pointer and correctly aligned storage of at least `sizeof` that structure. Strings borrow the current
packet and expire when the callback returns; copy them into plugin-owned memory to keep them. Output storage
must not overlap the input packet or replacement buffer. Unsupported packet types remain available as raw bytes.

The first requested decode uses protocol-zig with the managed session's existing limits and phase/direction
checks. Its success or failure is shared across listeners on that packet. Validated subscriptions reuse this
decode, and an accepted replacement supplies a new decoded version. Rejected replacements preserve the current
version. The cache lives only in the worker's dispatch stack, with no allocation or global lock. These accessors
use the same `Current` protocol profile as the managed session; they do not assume a different client version.

`encode_packet(context, packet, type, data, size)` encodes the matching structure into the host's replacement
buffer and sets `replacement_len`. Return `BIFROST_PACKET_REPLACE` to apply it. Fields are checked and the encoded
packet remains staged until the callback returns; decoding again in that callback still reads its input.
The size is measured before writing. Failure preserves the previous replacement bytes and length. Strings and the
input structure must not overlap the output buffer. The packet ID and both sub-client indices are preserved;
the dispatch still validates the bytes after the callback returns. The replacement limit is 128 KiB.

Both functions return `WRONG_THREAD` outside a fields-enabled callback or for another plugin's context,
`STALE_HANDLE` for a different packet pointer, `UNSUPPORTED` for an unsupported type or mismatching packet ID,
and `INVALID_ARGUMENT` for malformed data, insufficient storage, bad alignment, aliasing, or an invalid session
phase. Native code must provide valid memory for every pointer and declared length.

The Zig SDK exposes `host.decodePacket(packet, sdk.Text)` and `host.encodePacket(packet, text)`, also accepting
`sdk.ChunkRadius`. Older hosts return `error.Unsupported` without reading missing function pointers.
[`PacketFilter.cpp`](../examples/packets/src/PacketFilter.cpp) demonstrates subscriptions, lazy decoding, cancellation,
typed text replacement and packet injection in C++23.

### Packet injection

Check `BIFROST_HOST_HAS(host, send_packet)` before calling
`send_packet(context, player, target, bytes, done, user)`. The Zig SDK exposes
`host.sendPacket(player, target, bytes, done, user)`. `target` is `BIFROST_PACKET_TO_PLAYER` or
`BIFROST_PACKET_TO_BACKEND`, meaning that player's current backend connection. This requires `PACKETS` and
managed mode, and is available from worker callbacks, task threads and plugin-owned threads after initialization.

`bytes` is one complete packet with its canonical Bedrock header, at most 131072 bytes. Text and PlayerSkin in either
direction, ScriptMessage and nonnegative RequestChunkRadius to the backend, and the following packets to players are supported.

- ToastRequest, NetworkStackLatency, UpdateBlock, SetActorData and InventorySlot
- ModalFormRequest with valid JSON up to 64 KiB
- Player-type CorrectPlayerMovePrediction with finite values
- MovePlayer in reset (1, called respawn in protocol-zig) or teleport (2) mode with finite position, pitch, yaw and head yaw

Both sub-client indices must be zero. A latency marker sent from inside a backend packet hook leaves
after the batch holding that packet on the same ordered channel, so its echo shows the client has received everything before it.
The client's echo travels to the backend like any other packet; a plugin that owns the marker should cancel it in a player packet hook.
Validation uses the managed session's `Current` protocol profile. Unsupported IDs, login/handshake/resource-pack
packets and unlisted world/entity packets are refused. Use client-visible runtime IDs for player-bound injections,
including MovePlayer's player and mount IDs. Bifrost sends them without translation. Backend
radius injection also updates the radius Bifrost replays during transfers. Use protocol-zig to encode raw packets in Zig, or encode modified
fields into a callback's replacement buffer in C++ before submitting it. Input bytes are copied before return.

`OK` means accepted into the owning worker's FIFO queue, not delivered to the peer. A supplied `done` runs once
with a `bifrost_task_result`: `OK` means the reliable data channel accepted the packet;
`STALE_HANDLE` means the player disconnected; `CANCELED` means a backend selection or transfer changed the route,
the queue closed, or shutdown started; `BUSY` means a transfer is active or the peer is too far behind to take more
(the same send backlog that pauses relaying, see [limits](limits.md)); `TOO_LATE` means the session is not in
game; `FAILED` means encoding or transport failed. Shutdown completions run before plugin shutdown with
`worker == BIFROST_NO_WORKER`. Keep callback state alive until completion. Rejected submissions never call `done`.

Submission returns `INVALID_ARGUMENT` for malformed packets, invalid targets or sizes, `UNSUPPORTED` for an
unsupported packet, missing capability, passthrough mode or initialization, `STALE_HANDLE` for an expired player,
`CANCELED` during shutdown or on a closed queue, `FAILED` on allocation failure, or `BUSY` when either bound is
full. Injections share the 1024-item limit (256 per plugin) with messages and posts and have a separate 4 MiB
copied-payload budget, of which one plugin may hold 1 MiB;
reserved bytes and queue items are released on every delivery and failure path. Metadata is bounded by item count.

The worker drains a snapshot of the queue after transfer requests and before its next network service. Calls
accepted in queue order send in that order, after the current callback/batch has finished. Concurrent submitters
have no ordering guarantee before queue insertion. A transfer cancels queued packets even if it is rejected or
rolls back, so an old submission cannot reach a different backend. Delivery checks the live handle and route again.
Injections use the session's normal batching, compression and reliable ordered data channel and bypass
packet listeners in both directions. There is no synchronous listener recursion. A completion may submit another
packet; it waits for a later drain and remains subject to the same bounds. Responses from the backend traverse
packet listeners normally.

### Command permissions

Since revision 8 a command registered above `ANY` only runs for operators: players whose Xbox-verified XUID is in
`[commands] operators`. Anyone else gets "You don't have permission to use this command." and neither the plugin
nor a backend command of the same name sees it. With no operators configured, such commands never run. Names and
anything else the client claims are never trusted for this. The levels above `ANY` all mean "operator"; their only
other effect is which clients list the command in autocomplete. Older hosts run such commands for anyone, so the Zig
SDK and `bifrost.hpp` refuse them with `UNSUPPORTED` unless `BIFROST_HOST_HAS(host, revision)`; check the same when
calling the C ABI directly. Commands from a split-screen guest go to the backend, since the guest shares the host's
handle and XUID.

`bifrost_command.is_operator` (read it when `struct_size` covers it) tells an `ANY` command whether the player is
an operator, for commands that do more for operators. Finer rules, such as ranks, belong in the plugin, keyed by the
XUID from `player_info`.

## Player handles

A `bifrost_player` is valid from `PLAYER_CONNECTED` until `PLAYER_DISCONNECTED` returns. After that every call with
it returns `STALE_HANDLE`, even if a new player gets the same slot. `id` 0 is never a player.

### Copied player information

API revision 2 adds `player_info(player, out, capacity)`. Check `BIFROST_HOST_HAS(host, player_info)` first,
then pass a `bifrost_player_info` and `sizeof(*out)`. It returns `INVALID_ARGUMENT` for a null or short output
and `STALE_HANDLE` for a retired handle. The output owns its bytes and contains no session pointers or borrowed
strings. It needs no allocation, takes one short handle-table lock, and is safe from any thread.

`name`, `xuid` and `uuid` have explicit byte lengths and no promised terminator. Zero length means unavailable,
including an identity field too large for its fixed buffer. Identity is copied only after successful verification.
`online` distinguishes an online identity from an authenticated offline identity; it is meaningful only when
`authentication` is `AUTHENTICATED`. Authentication may instead be pending, disabled, unavailable or rejected.
An empty name never means an authenticated anonymous player. `player_name` retains its original truncation rules.

Revision 8 adds `find_player(name_or_xuid, out)` and `list_players(out, capacity, total)`, both safe from any thread;
each scans the handle table under its lock. `find_player` matches an exact XUID, or else a display name ignoring ASCII
case, the newest session when names repeat, skips sessions that are closing and returns `NOT_FOUND` when nobody
matches. `list_players` copies up to `capacity` handles of every session the proxy holds, including ones still
logging in or closing, and sets `total` to how many there are; pass `NULL` and 0 to only count. Handles may go stale
right after either call.

### Verified account data

API revision 9 adds `player_account(player, out, capacity)`, safe from any thread. Check
`BIFROST_HOST_HAS(host, player_account)` first and pass a `bifrost_player_account` with `sizeof(*out)`.
Bifrost copies what fits in `capacity` (at least the 8-byte header, else `INVALID_ARGUMENT`) and sets `struct_size`
to the bytes written, so the struct can grow at the end without breaking older plugins. A retired handle returns
`STALE_HANDLE`. `bifrost_player_info` stays frozen, which is why this is its own call.

`available` is a bit set. A field whose bit is clear is unknown, never zero:

- `BIFROST_ACCOUNT_PLAYFAB_CREATED`: `playfab_created_s` is the Unix time in the token's `pfcd` claim, which is when
  the account first signed in to Minecraft's PlayFab title. It is not the Xbox account's age.

Only a login verified against Microsoft's keys fills it, read after the signature check. It stays empty for offline
identities, chain-format logins, a token without `pfcd` and a `pfcd` that is neither Unix seconds nor an ISO 8601 UTC
time. The value is set before `PLAYER_AUTHENTICATED` fires, so an admission plugin can decide on it before the
backend sees the login. Treat a missing or future date according to your own policy.

`state` reports the connection, session mode, connection phase, current backend and transfer state. `NO_BACKEND`
means no backend has been selected. During the initial dial the selected backend is reported even before it connects.
During transfer the source remains current until commit, then the target becomes current, including inside
`TRANSFER_COMPLETED`. The handle and connection duration survive transfers. Duration uses elapsed awake-clock
milliseconds since handle creation, rather than wall time. A snapshot is coherent at the copy instant and may
immediately become stale. During `PLAYER_DISCONNECTED` it reports disconnected; after that callback the handle is retired.

Managed phases follow the player-facing Bedrock session: settings, login, handshake, resource packs, joining and
in-game. Passthrough phases are `UNKNOWN` because the proxy stops following the session after the Login. Both modes
report closing and disconnected. Changes publish at session/batch boundaries, with no lock or copy for unchanged
state. `TRANSFER_REQUESTED` reports requested, then snapshots expose the transfer state machine's current phase.

### Networking snapshots

`network_stats(player, target, out, capacity)` returns a `bifrost_network_stats` for `PACKET_TO_PLAYER` or
`PACKET_TO_BACKEND`. Directions are relative to the proxy: incoming is received by the proxy, outgoing is sent
by it. The backend target means the active transport, which switches at commit. It returns `WRONG_THREAD` outside
this player's worker callback, `STALE_HANDLE` for a retired handle, `TOO_LATE` before the link/backend is ready or
while closing, and `INVALID_ARGUMENT` for an invalid target or null/short output. Check the host function first.
Use `post` to query from another thread and copy the result in its completion. No internal transport pointer escapes.

Only fields whose `available` bit is set are meaningful. An unset bit means unavailable, even if the field is zero.

| availability bit | meaning |
|---|---|
| `QUEUES` | `mtu` (1200), `queued_bytes` waiting in the data channels to that peer, and the receive queue's high-water message count in `queued_packets_high_water` |
| `RTT`, `RELIABILITY`, `LOSS_ESTIMATE` | RakNet only: smoothed round trip, retransmission timeout, acknowledged, lost and resent datagrams, ACK and NACK records, recovery and ordering queues, congestion window, and lost datagrams per million sent |
| `RATES` | messages and bytes per second each way over `rate_interval_ms`, sampled on demand, backend target only |

NetherNet runs over SCTP inside libdatachannel, whose API exposes no round trip, retransmission or loss counters,
so `RTT`, `RELIABILITY` and `LOSS_ESTIMATE` stay unset on NetherNet legs, as do jitter, duplicate, out-of-order and
anomaly counts. Their fields are left zero and their bits unset; Bifrost does not synthesize them from unrelated
counters. The bit values and the struct layout are unchanged, so older plugins keep working and simply see fewer bits.

Backend rates use that connection's own message and byte counters. The first query establishes a baseline; a
subsequent query at least 250 ms later yields rates for that interval. Queries closer together report rates
unavailable and leave the baseline alone. Samples are shared by plugins on that player and reset when the active
backend changes. `sampled_at_ms` uses the awake clock and has no wall-clock epoch. Integer rates truncate
fractions. There is no timer, per-packet counter, allocation or background scan; `queued_bytes` asks
libdatachannel, which takes its lock briefly.

### Gameplay and entity information

API revision 3 adds `player_gameplay`, `find_entity` and `list_entities`. Bifrost is a proxy: it has no world, no
physics and no say in the game, so everything here is what it saw on the wire, never authoritative state. Tracking is
off unless a loaded plugin declares `BIFROST_CAPABILITY_GAMEPLAY` (the player) or `BIFROST_CAPABILITY_ENTITIES`
(other entities). Tracking can reuse the decoded packet from a validated hook when its bytes are unchanged.
With multiple backends Bifrost already reads every batch for transfers. With a single backend, in-game
player batches can otherwise skip decoding entirely, and so can backend batches when `[transfer] external = true`
(otherwise they're read for Transfer packets); `GAMEPLAY` gives that up in both directions and `ENTITIES` only for
backend batches, which cost a quarter to a third of managed echo throughput in the plugin relay benchmark. With
neither declared, the proxy does no extra work. Calls from a plugin without the matching
capability, or for a passthrough player, return `UNSUPPORTED`. Like `network_stats` they need the player's worker
(`WRONG_THREAD` otherwise), return `STALE_HANDLE` for a retired handle and `TOO_LATE` while closing. Copies are taken
from packets after plugins and runtime-ID translation, so ids always match what the client and packet hooks see.

`player_gameplay(player, out, capacity)` fills a `bifrost_gameplay`. Only fields whose `available` bit is set mean
anything, and a field is cleared rather than kept when it can no longer be trusted.

| bit | fields | source |
|---|---|---|
| `POSITION` | `position`, `pitch`, `yaw`, `head_yaw`, `position_source`, `position_at_ms`, `teleport_pending` | backend `StartGame`, `MovePlayer`, `Respawn`, `ChangeDimension`, `CorrectPlayerMovePrediction` for the player, or the client's `PlayerAuthInput` |
| `VELOCITY` | `velocity` | the client's position delta for its last tick |
| `DIMENSION` | `dimension` | `StartGame`, `ChangeDimension`, the transfer target |
| `GAME_MODE` | `game_mode` (Bedrock `GameType`) | `StartGame`, `SetPlayerGameType`, `UpdatePlayerGameType`, `SetDefaultGameType`, resolved from "default" |
| `MOVEMENT` | `movement` (`BIFROST_MOVEMENT_*`) | the client's input flags; swimming, gliding, crawling and flying follow its start and stop flags |
| `ATTRIBUTES` | `attributes`, `attributes_available` | `UpdateAttributes` for the player, for the eight vanilla names in `bifrost_attribute_kind` |
| `EFFECTS` | `effects`, a 256-bit set of effect ids | `MobEffect` adds and removes for the player |

`position_source` describes the packet direction. `BACKEND` includes positions sent to the player by plugins.
`CLIENT` is the position the client reports, which a server-authoritative backend may still reject. After a teleport, reset, dimension
change or transfer, `teleport_pending` is 1 and client reports are ignored until the client handles the teleport,
acknowledges the dimension or finishes the transfer sync. Bedrock player positions are at eye height.
`sampled_at_ms` and `position_at_ms` use the awake clock, so their difference is the age of the position.

A transfer resets the snapshot to the target's spawn, dimension and game mode, and clears velocity and attributes
until the target sends them. Bifrost also sends the client the target's game mode, since the client otherwise keeps
the old backend's. Effects come from the same tracking that clears them on transfer. Disconnecting frees everything.

`find_entity(player, runtime_id, out, capacity)` and `list_entities(player, out, count, total, complete)` describe
other entities as the client was told about them: `AddActor`, `AddPlayer`, `AddItemActor` and `AddPainting` add them,
`MoveActorAbsolute`, `MoveActorDelta` and `MovePlayer` move them and `RemoveActor` removes them. A dimension change or
transfer drops them all, since the backend sends them again. `find_entity` returns `NOT_FOUND` for an id it does not
track. `list_entities` copies up to `count` in no particular order and sets `total`; `complete` is 0 when a spawn did
not fit. Up to 1024 entities are tracked per player, about 100 KiB at worst, and up to 128 identifiers of at most
64 bytes are kept; a longer or extra identifier leaves `identifier_len` at 0. `bifrost_entity` is frozen because
`list_entities` fills an array of them.

Not provided, and why:

- Blocks, chunks and collision. Answering them needs a world cache and block palette per player, which costs far
  more memory than a proxy should spend, and still would not match the backend's view. Plugins that need world
  queries should ask the backend.
- Bounding boxes, entity attributes, metadata and velocity. They live in actor metadata that Bifrost would have to
  decode on every `SetActorData`; nothing reads them today.
- Authoritative movement. Injecting `MovePlayer` changes the client's view. The backend still owns the position
  and can override the setback. Avoid sending setbacks during dimension changes.
- Backend integration. Authoritative positions, world queries and corrections need a protocol a backend implements,
  and no Bifrost backend counterpart exists yet, so none is defined. The intended contract: an optional, versioned
  channel per backend connection; requests are asynchronous with bounded per-player and global queues, answered on
  the player's worker; every answer carries the backend, the transfer epoch it belongs to and a timestamp, and is
  dropped when the player has since transferred or left; a backend that never answers costs a timeout, not a stalled
  callback; and normal Bedrock servers, which never answer, keep working exactly as now.

### Queued actions

`disconnect(player, reason, done, user)` and `request_transfer(player, backend, done, user)` accept calls from any
thread. `OK` means queued, not completed. Both share the existing 1024-item message/post/injection budget, 256 per
plugin, and use
one bounded allocation per accepted action. They return `BUSY` before allocation when full, `STALE_HANDLE` for a
retired handle, `UNSUPPORTED` before plugin initialization, `CANCELED` during shutdown, and `FAILED` on allocation
failure. Bad pointer/length shapes, invalid UTF-8, reasons over 1024 bytes and unknown backend indices return
`INVALID_ARGUMENT`. Empty reasons are allowed. Rejected submissions never call `done`.

The worker drains actions in insertion order after the current callback, revalidates the handle, and invokes the
optional completion exactly once. A player leaving before delivery produces `STALE_HANDLE`; shutdown cancels
pending actions with `CANCELED` and `NO_WORKER`. User data must remain alive through completion. Queue insertion
is thread-safe; simultaneous producers have no ordering guarantee before insertion. Plugins must stop their
own submitting threads before shutdown returns, as with existing posts and packet injections.

A disconnect completion reports the close being initiated, not a remote acknowledgment. Repeated attempts
return `TOO_LATE` once closing, or `STALE_HANDLE` after detachment. Managed reasons use a Bedrock Disconnect
packet through normal compression, bypassing packet listeners, then close the connection once what is queued has
gone out, for up to 2 s. Delivery is best effort and depends on the peer and connection phase. `FAILED` can mean the
reason failed to encode or send; the transport still closes. In passthrough the proxy doesn't own the session, so the
reason is ignored and only the connection is closed. It is never sent as chat. Disconnect also invalidates queued injections.

A transfer completion reports that the state machine started. Its eventual outcome still arrives through the
existing transfer events. Worker delivery returns `UNSUPPORTED` in passthrough, `BUSY` during another transfer or
when the worker already runs `[transfer] max_concurrent` transfers,
`TOO_LATE` outside a connected in-game session or when already on that backend, `CANCELED` if a plugin vetoes,
and `FAILED` for other dial/setup failures. The original callback-only `transfer` mailbox keeps its existing contract.
Use `post` for other short worker-affine work and the existing bounded `send_packet` API for packet injection.

### Phase events and existing hooks

`CONNECTION_PHASE_CHANGED` appends one event kind. `worker`, `phase` and `previous_phase` are appended to
`bifrost_event`; older hosts require a `struct_size` check before reading them. The snapshot is updated before
dispatch. Each observed change emits once, in registration order on the player's worker. Initialization is
reported by `PLAYER_CONNECTED`, not a duplicate phase event. The final disconnected phase precedes
`PLAYER_DISCONNECTED`; the handle remains queryable until that callback returns.

Existing connection, authentication, backend selection and transfer callback ordering remains intact. No movement,
combat, interaction, dimension or respawn events are added: packet subscriptions remain the source for those
notifications and avoid extra decoding or disabling the existing relay fast path. No network anomaly event is
invented from unsupported measurements. A plugin logging more than 200 lines a second has the rest dropped until the
next second, and the drop count is logged with its next line after that. The host copies admitted plugin lines
into a shared 512-line queue. A background thread timestamps and writes them, reports overflow and drains
the queue on unload. Plugin lines can therefore appear after a later host diagnostic.

### Attack protection

API revision 10 adds `security_stats(out, capacity)`, safe from any thread, and the `PROTECTION_CHANGED` event.
Bifrost enforces admission and attack protection itself ([limits.md](limits.md#protection)); plugins observe it and
never decide it. Check `BIFROST_HOST_HAS(host, security_stats)` and pass a `bifrost_security_stats` with
`sizeof(*out)`. Bifrost copies what fits in `capacity` (at least the first 16 bytes, else `INVALID_ARGUMENT`) and
sets `struct_size` to the bytes written. It returns `UNSUPPORTED` before `PROXY_STARTED` and when the host has no
admission to read, such as a proxy embedded without `Workers`. `level`, `mode` and `cause` use the `BIFROST_PROTECTION_*` constants; the counts are
the current state and the 64-bit counters run from startup.

`PROTECTION_CHANGED` fires on worker 0 with `protection` and `previous_protection` set and no player. Read them only
when `struct_size` covers them. In `monitor` mode the level still changes, so a plugin sees what enforce would do.

Revision 10 also changes one ordering in managed mode: the backend is chosen and dialed only after the login is
verified, so `BACKEND_SELECTED` now follows `PLAYER_AUTHENTICATED` instead of preceding it. A plugin holding the
login with `HOLD_LOGIN` still overlaps the dial. Passthrough order is unchanged. An account that logs in again ends
its older session, which sees `PLAYER_DISCONNECTED` as usual.

## Protocol adapters

API revision 11 lets a plugin admit clients of one more protocol. Declare `BIFROST_CAPABILITY_PROTOCOLS` and call
`register_protocol` inside init with a `bifrost_protocol_adapter`: the protocol number, the flags that describe its
session, and `open`, `close` and `translate`. Bifrost copies the struct. Adapters require managed mode.
Protocol zero is reserved, and each protocol can have one adapter.

Bifrost keeps doing everything it does for a native session: framing, compression, encryption, login verification,
limits, transfers and plugin hooks. All of that, and every other plugin, only ever sees native packets. The adapter
sits at the edge of the player's connection:

| direction | input | committed for `TO_BACKEND` | committed for `TO_PLAYER` |
|---|---|---|---|
| `FROM_PLAYER` | one packet in the adapter's protocol | native packets, handled as if the client had sent them | packets in the adapter's protocol, sent straight back |
| `FROM_BACKEND` | one native packet, after hooks and ID rewrites | native packets for the backend, unseen by hooks like an injection | packets in the adapter's protocol |

`translate` returns `PASS` to forward the input unchanged, `HANDLED` to forward only what it committed (nothing
drops the packet) or `FAIL` to end the session. To emit a packet, `reserve` its largest possible size, write the
whole packet with its header into the returned memory and `commit` the length used. `reserve` returns `NULL` past
`max_packet_bytes` or if the output for this batch would exceed twice `max_batch_bytes` or twice
`max_packets_per_batch` across both targets. A new reservation cancels any uncommitted one. The sink and the
input are only valid during the call. Callbacks for one session never overlap and run on its worker.
Bifrost passes the `state` from `open` to each translation and to `close`. It calls `close` once per successful
`open`, even if login later fails.

The flags tell Bifrost how the session starts, since that happens before any packet can be translated:

| flag | meaning |
|---|---|
| `LOGIN_FIRST` | the client opens with Login under implicit raw DEFLATE, without RequestNetworkSettings. Required for now: a client that opens with RequestNetworkSettings is answered in the native layout |
| `LEGACY_CHAIN` | Login carries a bare certificate chain, verified against Mojang's current and previous root keys, instead of a Microsoft token |
| `CFB8` | the session encrypts with AES-256-CFB8 instead of CTR |
| `FIXED_PACK_RESPONSE` | ResourcePackClientResponse has a one byte status and a 16-bit pack count |

The packets the session layer reads itself must keep their native IDs and leading fields in the adapter's protocol:
Login, PlayStatus, both handshakes, Disconnect, the resource pack packets, StartGame's two actor IDs,
RequestChunkRadius's ID, ClientCacheStatus's ID and SetLocalPlayerAsInitialised. `raknet_version` adds a RakNet
version to the RakNet listener. The listener accepts up to seven distinct additional versions and fails to start
if plugins request more. `player_protocol` reports a player's protocol from any thread, and the native one
for everyone else. Sessions with an adapter never use the opaque relay; native sessions are untouched apart from one
null check per batch. The counters `adapted_sessions_total` and `adapter_failures_total` are in the metrics.

## Known limitations

- Plugins load once at startup and unload at shutdown. There is no hot reload, and a crashing or hanging plugin
  takes the proxy with it.
- Packet hooks, commands, messages and injection need managed mode. Passthrough only gets events, player
  information, networking snapshots and the transport-level disconnect.
- Typed fields cover Text and RequestChunkRadius. See [packet injection](#packet-injection) for supported raw packets and directions.
- Every hook, command or tracking capability that needs in-game batches turns off the opaque relay for that
  direction, and with more than one backend every batch is decoded anyway for transfers, as is every backend batch
  while `[transfer] external = false`. When both sessions are compatible, an unchanged batch can reuse its
  original frame. A different compression threshold at the destination can still require compression.
- `run` callbacks share one pool of `[limits] plugin_task_threads` threads (128 tasks in total, 32 per plugin), so a blocking
  task delays everyone's.
- Player-side networking rates, jitter, duplicate, out-of-order and anomaly counts are not available.
- Gameplay and entity data are what the proxy saw, never authoritative, and there are no world or collision queries.
- The managed pipeline is tested against bedwire's client and backend in this repository. Behaviour with every
  real Bedrock client and server build is not verified here.

## Versioning

- `BIFROST_ABI_VERSION` changes only for a breaking change. Each side checks the other's `abi_version` and refuses
  a mismatch: Bifrost returns an error for the plugin, a plugin should return `INCOMPATIBLE`.
- `BIFROST_API_REVISION` identifies the header's additive API revision, currently 11.
  Hosts from revision 7 expose `revision` at the end of the table. Check `BIFROST_HOST_HAS(host, revision)`
  before reading it. Continue checking each optional function with `BIFROST_HOST_HAS`. Keep the host pointer rather than copying a newer
  header's entire table from an older host. New player/network snapshot layouts are fixed in v1.
- `bifrost_host` only grows at the end. A plugin must not compare `host->struct_size` with its own
  `sizeof(bifrost_host)`, or it would refuse older v1 hosts for no reason. Check the functions it needs with
  `BIFROST_HOST_HAS(host, fn)` (`host.has(.fn)` in Zig) and skip the optional ones that are missing.
  `set_description` is the first function added this way.
- Structs Bifrost passes in (`bifrost_event`, `bifrost_packet`, `bifrost_command`, `bifrost_task_result`) can grow
  at the end too: read a field newer than your header only when `struct_size` covers it.
- Structs a plugin writes into (`bifrost_plugin`, `bifrost_transfer_decision`, `bifrost_packet`) never grow in v1,
  because a newer plugin writing a field into an older host's smaller struct would corrupt it. New outputs arrive as
  new host functions instead.
- Typed outputs (`bifrost_text`, `bifrost_chunk_radius`) and `bifrost_entity` also keep their v1 layouts. New layouts require new packet types.
- Structs you pass in (`bifrost_command_info`) carry `struct_size` so Bifrost knows which fields you set; fill it in.
- Enums and status codes can gain values; treat unknown ones as "not for me" rather than as errors.

## Verification

API revision 11 adds [protocol adapters](#protocol-adapters): `register_protocol`, `player_protocol` and the
`PROTOCOLS` capability. Nothing existing changed layout.

API revision 10 adds `security_stats` and `PROTECTION_CHANGED`, and dials managed backends after verification.
To migrate, rebuild against the new header; nothing existing changed layout. A plugin that relied on
`BACKEND_SELECTED` arriving before `PLAYER_AUTHENTICATED` in managed mode must not.

API revision 9 adds `player_account`, which exposes the PlayFab creation date of a verified login.

API revision 8 enforces command permissions through `[commands] operators`, adds `bifrost_command.is_operator`,
`find_player` and `list_players`.

API revision 7 runs client packet hooks before dispatching plugin commands.
Hooks can cancel or replace a command before either a plugin or backend sees it.
Plugins depending on this ordering must require the host's `revision` field to be
present and at least 7. Earlier hosts cannot provide that guarantee.

`zig build test` covers the native ABI layouts and constants, borrowed field access, replacement chains,
phase and direction checks, queue limits, allocation failures, worker ownership, disconnects, transfers and
shutdown. `zig build bench-test` checks benchmark accounting and cleanup separately.

On Linux, `zig build fuzz-test --fuzz=1M` runs the native packet target with LLVM coverage instrumentation.
Its sixteen seeds cover all twelve Text variants, positive and negative chunk radii, a ScriptMessage and a NetworkStackLatency marker. Inputs are bounded
to 1024 bytes. Successful native decodes must survive encoding and decoding with the same fields and header.
Accepted injections must have supported types, destinations, sub-client indices and radius values. Normal
test runs replay the seeds. Existing boundary tests exercise the 131072-byte injection limit separately.

Use `zig build bench -Doptimize=ReleaseFast -- packet-dispatch decode injection --quick` for dispatch,
codec and queue costs. The optional `callback-latency`, `injection-transport` and Linux `injection-workers`
scenarios measure callback distributions and verified managed transport. Workloads, results and measurement
limits are recorded in [`tests/bench/baseline.md`](../tests/bench/baseline.md).


## Login admission

API revision 4 appends `login_hints` and `resume_login`. Check their host fields
before use. One plugin may declare `ADMISSION` alongside `EVENTS`. This requires
managed sessions and prevents a second admission owner from loading.

Only that plugin receives a decision pointer for `player_authenticated`. Set
`HOLD_LOGIN` to wait for an asynchronous check or `CANCEL` to reject the player.
The verified Login packet stays off the backend while held. Other decisions
continue login. Bifrost's normal handshake deadline still applies.

`login_hints` copies bounded client device, client random and self-signed IDs
and the connection address into caller-owned storage on the player's worker.
These client-supplied identifiers are correlation hints, not verified identity.
Use the authenticated XUID from `player_info` for account ownership.

The admission owner may call `resume_login` from any thread. It queues work on
the player's worker and optionally reports completion. A stale handle cannot
resume another connection. Repeated resumes report `TOO_LATE`. Admission tasks
use the existing task pool and shutdown rules.


## Backend health

API revision 5 adds `backend_health(player, backend, out)` and the Zig wrapper
`Host.backendHealth`. Check the host field before use. An `EVENTS` plugin calls
it on the player's worker, including from a posted callback. It copies Bifrost's
cached routing health and never performs a probe or allocates memory.

The states are `UNKNOWN`, `HEALTHY` and `UNHEALTHY`. Unknown means no monitor is
attached or no check has completed. Healthy means the signaling endpoint last
answered successfully. It does not imply that the backend is joinable or that
its whitelist is disabled. Counts and backend gameplay state remain separate.

Invalid indices or null outputs return `INVALID_ARGUMENT`, an expired player
returns `STALE_HANDLE`, and another worker or a plugin thread gets `WRONG_THREAD`.
Older hosts return `Unsupported` through the Zig wrapper.

### Client data

API revision 6 adds client_data and set_client_data, exposed in Zig as
host.clientData(player) and host.setClientData(player, json). Check host size
before calling either function. Both require PACKETS capability, a managed
authenticated session and the owning worker callback. Other threads receive
WRONG_THREAD and stale player handles receive STALE_HANDLE.

The getter borrows the verified client JSON until the callback ends or the setter
succeeds. The setter validates a JSON object with the existing 1 MiB and nesting
limits that has none of the `identityPublicKey`, `extraData`, `certificateAuthority`, `fingerprint`
or `cpk` claims, since the proxy key signs it, then copies it before replacing the previous data. Players whose
Login carries these claims are rejected the same way. Invalid input and
allocation failures leave the previous value intact. The authenticated identity
is separate. Future downstream logins are signed with the updated client data.
Bifrost does not impose a skin policy. Plugins own validation and any skin
changes that must be replayed after a transfer.
