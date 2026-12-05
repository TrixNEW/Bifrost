# Baseline

Recorded 2026-10-04 before managed sessions, transfers and plugins. Later changes should be compared against these
numbers on the same kind of host and build mode.

Host: WSL2 Ubuntu (kernel 6.6.87.2), 12 logical CPUs, loopback, clients and backends on the same machine.
Every column is one full `zig build bench` run. The workers rows also show two extra runs of `-- workers`.

```sh
zig build bench -Doptimize=ReleaseFast                       # work_stealing proxy, the production default
zig build bench -Doptimize=ReleaseFast -Dscheduling=pinned   # proxy tasks never migrate between executors
```

`-Dscheduling` only changes the proxy under test; the load driver always uses the default scheduler.

## ReleaseFast

| metric | Zig 0.16 (2558615) | Zig 0.17, work_stealing | Zig 0.17, pinned |
|---|---|---|---|
| relay 512 B 1x1, round trips/s | 6910 | 7782 | 8554 |
| relay 512 B 1x1, p50 / p99 us | 121 / 301 | 97 / 318 | 86 / 257 |
| relay 512 B 8x32, round trips/s | 31040 | 29056 | 35796 |
| relay 512 B 8x32, p50 / p99 us | 7428 / 16836 | 7547 / 23212 | 6248 / 14940 |
| relay 20 KiB 8x12, MiB/s one way | 45.2 | 54.0 | 56.5 |
| observed handshake, p50 / p99 us | 3366 / 4281 | 3330 / 4202 | 3125 / 4369 |
| joins/s, 2000 players wave 1 | 839 | 1101 | 958 |
| join p50 / p99 ms, 2000 players wave 1 | 41.7 / 557.3 | 27.5 / 550.3 | 35.3 / 547.0 |
| joins/s, 1 healthy backend | 1491 | 1509 | 1662 |
| reconnect churn, cycles/s per round | 1199 / 1238 / 1153 | 1439 / 1178 / 1555 | 1718 / 1563 / 1602 |
| reconnect churn round 1, p50 / p99 ms | 26.5 / 33.6 | 21.4 / 38.4 | 18.0 / 25.4 |
| RSS per held player, 2000 players | 222.9 KiB | 217.9 KiB | 218.0 KiB |
| heap per held player | 266.3 KiB | 266.3 KiB | 266.3 KiB |
| fresh proxy RSS | 3584 KiB | 3584 KiB | 3712 KiB |
| workers 1 / 2 / 4 / 8, round trips/s (k) | 21.6 / 48.4 / 78.6 / 101.2 | 23.2 / 55.8 / 83.0 / 83.0 | 28.1 / 24.5 / 79.5 / 121.0 |
| workers repeat 1 (k) | | 23.6 / 47.3 / 76.6 / 126.8 | 24.3 / 21.9 / 72.1 / 113.8 |
| workers repeat 2 (k) | | 25.1 / 46.2 / 83.8 / 138.5 | 26.1 / 25.1 / 82.1 / 122.5 |

Zig 0.17 is at or above the 0.16 numbers everywhere outside run-to-run noise, with identical heap per player.

Pinned scheduling halves 2-worker throughput in every run (proxy CPU stays near 100%): ZIO places tasks round-robin,
so the health and report tasks shift the worker tasks and both workers can share one executor. Pinned needs explicit
worker placement before it is worth considering as a default. At 4 and 8 workers the two are within noise.

Both versions occasionally lose a whole churn round or connection wave (thousands of failed cycles, or 0 joined) when
the kernel drops UDP bursts; see `net.core.rmem_max` in the README. Treat a single such row as noise, not a regression.

## Passthrough vs managed

`zig build bench -Doptimize=ReleaseFast -- managed`, same host, 1 worker, random payloads, no packet subscribers.
Managed sessions compress batches over 256 B with deflate on both legs.

| payload | load | passthrough round trips/s | managed round trips/s | managed p50 / p99 us | proxy CPU (pass / managed) |
|---|---|---|---|---|---|
| 64 B | 1x1 | 7921 | 7497 | 102 / 377 | 90% / 88% |
| 64 B | 8x32 | 31690 | 30022 | 8471 / 11096 | 98% / 98% |
| 512 B | 1x1 | 8272 | 2448 | 383 / 584 | 92% / 72% |
| 512 B | 8x32 | 34150 | 8535 | 27020 / 61497 | 94% / 93% |
| 8 KiB | 1x1 | 4645 | 1200 | 801 / 1180 | 95% / 64% |
| 8 KiB | 8x32 | 5025 | 1652 | 140321 / 249920 | 97% / 98% |

Joins: 1.9 ms per player passthrough, 15.1 ms managed (token check, proxy login, two key exchanges).
Below the compression threshold managed costs about 5%. Above it, re-compressing every batch makes the proxy
CPU-bound at roughly a quarter to a third of passthrough; that is the first thing to optimise in managed mode.

## Managed relay fast path

Recorded 2026-10-07 on Windows 11, ReleaseFast, `-- managed deflate --quick`, 1 worker, random payloads. Round trips/s;
"decoded" has two backends configured, so transfers are possible and every batch is decoded.

| payload | load | passthrough | decoded | relayed | relayed, 10 idle plugins | 1 decoded subscriber |
|---|---|---|---|---|---|---|
| 256 B | 1x1 | 7210 | 3504 | 4026 | 3994 | 3682 |
| 256 B | 8x32 | 21836 | 9924 | 12462 | 12800 | 12704 |
| 1 KiB | 1x1 | 4892 | 2420 | 2946 | 3174 | 2804 |
| 1 KiB | 8x32 | 15520 | 5554 | 9772 | 10068 | 8784 |
| 8 KiB | 1x1 | 1346 | 750 | 944 | 974 | 886 |
| 8 KiB | 8x32 | 2818 | 1364 | 2054 | 1982 | 1860 |
| 20 KiB | 1x1 | 676 | 304 | 370 | 392 | 346 |
| 20 KiB | 8x12 | 1376 | 546 | 834 | 826 | 786 |

Relaying skips the proxy's two deflate passes per batch: 1.6x to 1.8x the decoded throughput under load. The rest of
the gap to passthrough is the two AES/SHA legs and the bench client and backend compressing on the same machine. The
decoded subscriber only hooks player packets, so backend batches still relay (50% relayed).

Deflate level, in-process, one batch: on game-like data level 1 is 0% to 13% faster than level 6 with the same
output size; random data costs the same at every level. Not worth changing the default now that unchanged batches
skip compression.

## Stability baselines

Recorded 2026-10-06 on WSL2 Ubuntu, 12 logical CPUs, ReleaseFast, 1 worker, loopback, 512 B echoes.
`zig build bench -Doptimize=ReleaseFast -- relay managed plugins connections` and
`zig build test -Doptimize=ReleaseFast -Dtransfer-report=true`.

| setup | load | round trips/s | p50 / p95 / p99 us | proxy CPU | memory per player |
|---|---|---|---|---|---|
| passthrough | 1x1 | 9215 | 84 / 157 / 198 | 95% | 218.5 KiB RSS, 266.5 KiB heap |
| passthrough | 8x32 | 44700 | 5057 / 9021 / 11544 | 104% | |
| managed | 1x1 | 2613 | 350 / 428 / 593 | 77% | 252.5 KiB heap |
| managed | 8x32 | 11048 | 20382 / 34393 / 45700 | 102% | |
| managed, 10 plugins without packet hooks | 1x1 | 2962 | 323 / 361 / 399 | 77% | 252.5 KiB heap |
| managed, 10 plugins without packet hooks | 8x32 | 10862 | 20813 / 36041 / 49083 | 101% | |
| managed, 1 packet subscriber | 1x1 | 2849 | 329 / 385 / 457 | 75% | 276.5 KiB heap |
| managed, 1 packet subscriber | 8x32 | 10886 | 20763 / 34992 / 46146 | 104% | |

Managed rows already have transfers available: an idle transfer costs nothing per packet, so there is no separate
row for it. The packet-subscriber heap includes one ~190 KiB rewrite buffer per worker, spread over 8 players.

| transfers | p50 / p95 / p99 ms | live heap |
|---|---|---|
| one player, A↔B 200 times | 33.6 / - / 36.9 | identical after 20 and 200 |
| 8 players at once, 50 rounds, time for the whole batch | 80.5 / 88.0 / 90.8 | identical after 5 and 50 |

Joins take 1.4 ms passthrough and 14.3 ms managed per player. RSS for managed players is not measured separately.

## Plugin dispatch

`zig build bench -Doptimize=ReleaseFast -- plugins`. The first table times what a managed relay does per packet for
plugins, in-process, over a stream that alternates the hot packet with another one. Callbacks do nothing, so a
callback's cost is the table lookup, its two clock reads and its metrics. The bench prints `OVER` when a setup exceeds
its budget.

| setup | ns per callback, Windows / WSL2 | budget |
|---|---|---|
| 0 plugins | 0 (0.5 ns per packet total) | 2 ns |
| 10 plugins, no packet subscriptions | 0 | 2 ns |
| 1 raw subscriber on the hot packet | 49 / 52 | 100 ns |
| 1 decoded subscriber on the hot packet | 86 / 88 | 200 ns |
| 10 subscribers on different packet ids | 49 / 55 | 100 ns |
| 10 subscribers on the same hot packet | 52 / 54 | 100 ns |

End to end (managed echo, 512 B, WSL2) every setup stays within run-to-run noise of 0 plugins: 2.6k to 2.8k round
trips/s at 1x1 with p99 423 to 454 us, and 9.7k to 10.8k round trips/s at 8x32. Managed re-compression costs
microseconds per batch, so a few callbacks per packet don't show. Windows end-to-end runs vary more than the setups do.

Heap of a managed proxy (WSL2): 16.6 MiB fresh, 252 KiB per managed player. Idle plugins add nothing; packet
subscribers add one ~190 KiB rewrite buffer per worker.

### Lazy scratch and chained clock reads

Recorded 2026-10-11 on Windows, ReleaseFast, `-- plugins --quick`, dispatch table only, three alternating runs each
against 019660c. Ns per packet; the stream is half hot packets.

| setup | before | after |
|---|---|---|
| 1 raw subscriber on the hot packet | 29 to 43 | 31 to 34 |
| 1 decoded subscriber on the hot packet | 55 to 77 | 56 to 63 |
| 10 subscribers on different packet ids | 58 to 75 | 62 to 68 |
| 10 subscribers on the same hot packet | 285 to 339 | 171 to 180 |
| 1 before-game subscriber on the hot packet, in game | 4.4 to 6.3 | 2.0 to 3.4 |
| 1 subscriber replacing the hot packet | 55 to 73 | 66 to 75 |
| 2 subscribers chaining replacements | 122 to 137 | 118 to 139 |

One clock read now ends a callback and starts the next, so ten callbacks on a packet take 11 reads instead of 20.
Packets nobody hooks for the current phase skip dispatch, and in-game batches still take the opaque relay when every
hook in that direction is before-game only. The rewrite buffer is gone: a 128 KiB scratch buffer per worker is
allocated on the first hooked packet, and replacements are copied into the batch arena, so they no longer split
batches. A single replacement costs one extra copy, within run-to-run noise here.

## Player id translation

`zig build bench -Doptimize=ReleaseFast -- ids`, recorded 2026-10-08, three runs each. After a transfer the proxy swaps
the client's first actor ids with the current backend's. The stream is half MovePlayer and SetActorMotion, half text
and raw packets, which are never decoded.

| case | added ns per packet, Windows / WSL2 |
|---|---|
| no transfer yet, or the same ids | 0 (0.5 ns per packet total) |
| swap active, actor packets name other actors | 25 to 27 / 22 to 29 |
| swap active, actor packets name the player | 65 to 70 / 65 to 104 |

Per packet that can hold an actor id that is about 50 ns to decode and check, and 130 to 200 ns when it has to be
re-encoded, against microseconds per batch for managed re-compression.

Transfers, A/B on Windows against cace0fc (the commit before translation), two alternating runs each, ReleaseFast:
200 A↔B transfers p50 30.9 to 31.2 ms before and 31.3 to 31.5 ms after, p99 45 to 51 ms both; 8 concurrent
transfers p50 127 to 139 ms either way. The live heap stays flat and is 48 B larger.

## Plugin tasks

`zig build bench -Doptimize=ReleaseFast -- tasks`, recorded 2026-10-09, three runs each. Empty tasks from one plugin
(32 in flight), `done` drained on the submitting thread. Before is `std.Io.Threaded` with up to 128 threads, after is
the fixed pool with 4 threads.

| | tasks/s, Windows / WSL2 | submit to done p50 | p99 |
|---|---|---|---|
| before | 140k to 197k / 43k to 47k | 6.0 to 6.8 / 32.5 to 34.2 us | 9.5 to 11.1 / 72.6 to 76.1 us |
| after | 2.8M to 3.3M / 61k to 65k | 2.8 to 4.4 / 14.8 to 18.8 us | 7.7 to 14.8 / 33.5 to 117 us |

On WSL2 each submit wakes a sleeping thread through a futex, which is most of the cost; fine for blocking work.

## Plugin handle table

`zig build bench -Doptimize=ReleaseFast -- handles`, recorded 2026-10-09, two runs each, 12 CPUs. Threads resolve
random handles among 1024 live players nonstop, with and without another thread joining and leaving players nonstop.

| lookup threads | ns per lookup, Windows / WSL2 | with churn | total lookups/s, worst |
|---|---|---|---|
| 1 | 4.8 / - | 33 / 50 to 115 | 30M / 9M |
| 2 | 45 to 64 / 41 to 42 | 94 / 167 to 177 | 21M / 11M |
| 4 | 175 to 191 / 143 to 158 | 264 to 291 / 230 to 262 | 14M / 15M |
| 8 | 629 to 678 / 601 to 634 | 817 to 830 / 810 to 845 | 10M / 9.5M |

The global spinlock does contend when every thread does nothing but lookups, but lookups only come from plugin host
calls, joins, leaves and queue drains, never the relay itself. Even a host call per packet on 8 busy workers is around
1M lookups/s against 10M/s fully contended, so the table stays as it is.

## Plugin command advertisement

The decoded relay now checks each backend packet for `available_commands`. A/B on WSL2 against a76a533,
`-- managed --quick`, "managed, transfers possible", three alternating runs each, round trips/s:

| | before | after |
|---|---|---|
| 256 B 1x1 | 3200 to 3452 | 3288 to 3404 |
| 256 B 8x32 | 12.6k to 13.9k | 14.2k to 14.7k |
| 1 KiB 1x1 | 2472 to 2760 | 2536 to 2850 |
| 8 KiB 8x32 | 1934 to 2010 | 1704 to 2204 |
| 20 KiB 8x12 | 780 to 854 | 816 to 888 |

All within run-to-run noise. A proxy with plugin commands no longer takes the opaque relay in either direction,
so it costs what "transfers possible" costs instead of the relayed rows.

## Load audit

Recorded 2026-10-05 on WSL2, ReleaseFast. Nothing here needed a change.

Fairness (`-- fairness`): 4 light players (64 B, 1 in flight) next to 4 hot ones (512 B, 32 in flight) on 1 worker see
the same latency as the hot players, p50 3.3 ms and p99 4.3 ms, against 0.35 / 0.70 ms alone. Every packet waits
behind the same listener socket and saturated worker, so reordering the ready list cannot help.

Scheduling (`-- workers managed --quick`, both `-Dscheduling` values): pinned loses at every worker count above one,
17k against 63k round trips/s at 2 workers and 92k against 147k at 8, with p99 8.8 ms against 3.7 ms at 8. Managed
single-worker numbers are the same either way. Work stealing stays the default.

Queues: every queue has a packet and a byte limit. Copying each packet into its own allocation costs 0.7 us per
64 x 512 B burst against 27 us for one growing buffer when the queue is new, as it is for the initial-dial queue, so
`PacketQueue` stays as it is.

## Transfers

`zig build test -Doptimize=ReleaseFast -Dtransfer-report=true`. The stress test moves one player A↔B 200 times and
times each request until the client is synced and its echo comes back from the target. Windows 11, Zig 0.17.

| build | p50 / p99 ms | proxy live heap after 20 / 200 transfers |
|---|---|---|
| ReleaseFast | 31.1 / 32.7 | 16053437 / 16053437 B |
| ReleaseSafe | 31.0 / 32.7 | 16053525 / 16053525 B |
| Debug | 189.4 / 236.3 | 16053525 / 16053525 B |

WSL2 Ubuntu: ReleaseFast 33.7 / 34.4 ms, ReleaseSafe 33.9 / 35.6 ms, same flat heap.
The test fails if the live heap grows more than 64 KiB between those points.

## ReleaseSafe

`-- --quick`, Zig 0.17, work_stealing: relay 512 B 1x1 8554 round trips/s (p50 91 us, p99 221 us), 8 KiB 8x32 23.8 MiB/s,
observed handshake p50 9456 us, 400 joins/s at 500 players, churn 582 to 732 cycles/s with no failures,
328 KiB RSS per held player at 500 players, workers 1 / 2 / 4 / 8 at 27k / 55k / 105k / 144k round trips/s.

## Windows

Windows 11, same machine, ReleaseFast, Zig 0.17: relay 512 B 1x1 5076 round trips/s (p50 155 us, p99 303 us),
1149 joins/s with 1 healthy backend, churn 307 to 836 cycles/s. RSS, CPU and multiple workers are Linux only.

## 1.0.0-rc.1

Recorded 2026-10-10 on WSL2 Ubuntu, 12 logical CPUs, ReleaseFast, full `zig build bench` plus
`zig build test -Doptimize=ReleaseFast -Dtransfer-report=true`, with raknet `38b1da9`.

That raknet limits handshake traffic per IP instead of per client port, at 20 tokens a second by default. With every
bench client on 127.0.0.1 that capped joins at about 8 a second, both at the proxy and at the bench's own echo
backends. Bifrost now sets the player listener from `[limits] handshake_rate_per_ip` (default 2000), and the bench
and test backends lift the limit entirely.

| metric | result | earlier baseline |
|---|---|---|
| raw relay 512 B 1x1 | 10266 round trips/s, p50 80 us, p99 175 us | 9215, 84 / 198 |
| raw relay 512 B 8x32 | 44591 round trips/s, 21.8 MiB/s | 44700 |
| raw relay 20 KiB 8x12 | 62.5 MiB/s one way | 54.0 |
| managed 512 B 1x1, relayed | 3524 round trips/s, p50 257 us, p99 425 us | 2613 decoded |
| managed 512 B 8x32, relayed | 26094 round trips/s | 11048 decoded |
| managed 256 B 8x32, every batch decoded | 14676 round trips/s, p50 15.2 ms, p99 39.1 ms | |
| workers 1 / 2 / 4 / 8 | 34.2k / 66.1k / 107.9k / 146.5k round trips/s | 23.2k / 55.8k / 83.0k / 83.0k |
| joins/s, 2000 players, first wave | 800 to 872 | 1101 |
| join p50 / p99, 2000 players, first wave | 27.6 to 47.9 / 552 to 565 ms | 27.5 / 550.3 |
| joins/s, 1 healthy backend | 1617 | 1509 |
| reconnect churn, cycles/s per round | 617 to 1643 | 1153 to 1555 |
| RSS per held player, passthrough | 228.3 KiB | 217.9 KiB |
| heap per managed player | 252.5 KiB, 276.5 KiB with a packet hook | 252.5 / 276.5 |
| fresh proxy | 4096 KiB RSS, 0.1% CPU with 8 silent players | 3584 KiB |
| one player A↔B 200 times | p50 33.1 ms, p99 33.8 ms, live heap identical after 20 and 200 | 33.6 / 36.9 |
| 8 players at once, 50 rounds | p50 77.2 ms, p95 86.6 ms, p99 87.5 ms, live heap identical after 5 and 50 | 80.5 / 88.0 / 90.8 |

Nothing regressed beyond run-to-run noise once the handshake limit was lifted. Joins in the first 2000-player wave
are about a quarter below the old baseline and churn varies more between rounds; both runs logged thousands of
kernel UDP drops (`net.core.rmem_max` is 208 KiB here), which likely explains the spread. Second waves of 500
and 2000 players occasionally join nobody for the same reason.

## Plugin packet header and milestone checks

Recorded 2026-10-12 on Windows x86_64, 12 logical CPUs, Zig 0.17.0, ReleaseFast,
`zig build bench -Doptimize=ReleaseFast -- plugins --quick`. Both builds use the same alternating text/raw
stream. Dispatch figures are medians of seven samples, each processing 200 x 4096 packets. Relay figures are
medians of three 500 ms samples after a 300 ms warmup. The final run had no other Bifrost builds or tests running.

| dispatch setup | before, ns/packet | after, ns/packet |
|---|---|---|
| no plugins | 0.6 | 0.5 |
| 10 plugins without packet subscriptions | 0.5 | 0.5 |
| one raw listener | 33.3 | 30.0 |
| one validated listener | 56.4 | 53.6 |
| 10 listeners on different IDs | 64.5 | 58.2 |
| 10 listeners on the hot ID | 175.8 | 155.8 |
| before-game listener while in game | 2.3 | 0.5 |
| one replacement | 64.2 | 57.4 |
| two chained replacements | 115.3 | 106.7 |

The phase mismatch now skips header parsing by selecting the table once per batch. Other differences do not
establish a speedup: clock costs and machine load vary between runs. Canonical header validation and preserving
both sub-client indices stayed within the existing dispatch budgets. Header parsing and phase filtering introduce
no allocator calls or packet copies; accepted replacements retain their existing arena copy.

| managed relay setup | before, round trips/s | after, round trips/s | before/after p50 us | before/after p99 us |
|---|---|---|---|---|
| one raw listener, 1x1 | 2364 | 2346 | 359 / 359 | 654 / 650 |
| one raw listener, 8x32 | 7502 | 7442 | 28774 / 29621 | 93157 / 92550 |
| one replacement, 1x1 | 2412 | 2432 | 355 / 352 | 716 / 686 |
| one replacement, 8x32 | 7998 | 7628 | 28059 / 28687 | 76706 / 81138 |

Heap snapshots were unchanged in every setup: 16.6 MiB for a fresh proxy and 252.5 KiB per joined managed player,
except 268.5 KiB with subscriptions on 10 different IDs. These are snapshots after joining, before relay load;
they are not peak-memory measurements. Windows CPU and RSS measurements are unavailable, so reported zeros
must not be interpreted as measurements. Linux performance remains unverified for this change.

Verification: the 66 plugin unit/integration tests and the delivered-packet milestone regression passed in Debug,
ReleaseSafe and ReleaseFast, using the testing allocator. Formatting, whitespace checks, and the ReleaseSafe
proxy and native examples build passed. The regression cases cover all 16384 valid headers, malformed varints,
replacement validation reuse, split-screen routing, the 64 KiB replacement boundary, spawn cancellation, and
container cleanup after cancellation and transfer.

## Lazy native packet fields

Recorded 2026-10-12 on the same Windows x86_64 machine, 12 logical CPUs, Zig 0.17.0, ReleaseFast.
Before adding the dispatch cache, the codec prototype measured ten independent text decodes at 797.5 ns/packet
and one decode shared by ten readers at 106.6 ns/packet. That comparison justified a dispatch-local cache.

Final command: `zig build bench -Doptimize=ReleaseFast -- packet-dispatch decode --quick`, with other Bifrost
builds and tests stopped. Each dispatch result is the median of seven samples of 200 x 4096 packets, alternating
text and unknown raw packets. Typed listeners only run on the text half. The native codec uses seven samples of
100 x 4096 text packets with varying messages. The output sink consumes only encoded bytes, not unused scratch.

| dispatch setup | ns/packet | added ns/callback |
|---|---|---|
| one raw listener | 31.0 | 60.8 |
| one validated listener | 54.4 | 107.7 |
| ten raw listeners on the hot ID | 158.3 | 31.5 |
| one listener reading lazy fields | 87.0 | 172.8 |
| ten independent decoders | 572.8 | 114.4 |
| ten listeners sharing fields | 329.3 | 65.7 |
| raw replacement | 60.0 | 118.9 |
| typed text modification | 188.0 | 374.9 |

Sharing fields reduces the ten-reader dispatch cost from 572.8 to 329.3 ns/packet in this workload. Typed
modification costs more than raw replacement and exceeds the existing 200 ns/callback replacement budget;
it remains optional. Raw dispatch was 30.0 ns/packet in the previous batch and 31.0 here; validated dispatch
was 53.6 and 54.4. These small differences do not establish a regression or speedup. No-subscription and
phase-mismatch paths remain about 0.5 to 0.6 ns/packet.

| codec-only case | ns/packet |
|---|---|
| raw read | 1.1 |
| one lazy decode | 90.7 |
| ten independent decodes | 901.7 |
| one decode, ten readers | 126.5 |
| raw copy | 4.4 |
| decode and typed re-encode | 196.9 |

The codec takes no allocator. Decoded strings borrow packet memory, and the cache and candidate replacement
view live on the dispatch stack. There is no retained decode cache or global lock. The subscription stores one
additional host-context pointer; the per-ID table's phase flags fit its existing padding. Accepted replacements
keep their existing arena copy. Windows CPU/RSS and Linux network-worker behavior remain unmeasured here.

Verification: full ReleaseSafe tests passed (220 passed, three platform skips); after the final phase-filter
refinement, all 76 plugin tests passed in Debug, ReleaseSafe and ReleaseFast. Tests include every text variant,
signed numeric boundaries, malformed input, output aliasing and transactional failures, old-host SDK behavior,
C/C++ ABI layouts, cached failures, replacement refresh, callback scope, and concurrent worker-local dispatch.
Managed transport tests verify cancellation and edits through compression/encryption, again after a transfer,
and exercise the loaded C++23 example. ReleaseSafe proxy/example builds and formatting checks passed.

## C++ packet filter

Recorded 2026-10-12 on Windows x86_64, 12 logical CPUs, Zig 0.17.0, ReleaseFast.
Command: `zig build bench -Doptimize=ReleaseFast -- packet-dispatch --quick`, with other Bifrost builds and
tests stopped during measurement. Each result is the median of seven samples of 200 x 4096 packets, alternating
text and an unknown 64 B raw packet. Chat cases use matching chat packets and a valid named player handle.

| dispatch setup | ns/packet | added ns/callback |
|---|---|---|
| one raw listener | 28.8 | 57.1 |
| C++ filter passing raw text | 86.2 | 172.0 |
| native listener reading chat fields | 91.8 | 183.1 |
| C++ chat filter with player-name lookup | 93.9 | 187.4 |

Both filter pass paths meet the existing 200 ns/callback budget. These measurements include dispatch, timing,
metrics, decoding and the filter's policy checks; chat includes the real host name lookup. They do not measure
author correction, radius modification or multi-worker name-lookup contention. The plugin owns no heap state,
copies no message bodies on its pass path, and only encodes accepted field changes into the supplied replacement
buffer. Bifrost still copies accepted replacements into its existing batch arena. Windows CPU/RSS were not measured.

Verification: all 26 plugin integration tests passed in ReleaseSafe; 25 packet unit/integration tests passed in
Debug and ReleaseFast. The native C++ checks passed in all three modes, including the 512/513-byte boundary,
author correction, unchanged raw text, radius limits, stale handles, failed decoding/encoding, old-host rejection
and two concurrent callers. The loaded-plugin transport test checks cancellation, preserved fields and radius
caps through compression/encryption, again after transfer. Windows and Linux ReleaseSafe package builds passed;
the Windows package was restored afterward. Formatting and whitespace checks passed. Linux runtime behavior
and Linux network-worker performance remain unverified for this example.

## Native packet injection

Recorded 2026-10-12 on Windows x86_64, 12 logical CPUs, Zig 0.17.0, ReleaseFast.
Command: `zig build bench -Doptimize=ReleaseFast -- injection packet-dispatch --quick`, with other Bifrost builds
and tests stopped. Injection results are medians of seven samples of 500 batches of 32 Text packets, after one
warmup batch. They include strict decoding, copying, queue insertion, drain and free, plus allocation accounting.
The sink performs no session lookup, compression, encryption or network work; these are queue throughput figures.

| packet bytes | ns/packet | packets/s | allocations/packet | queued heap for 32 | retained heap after drain |
|---|---|---|---|---|---|
| 32 | 131.0 | 7,633,588 | 1 | 4,096 B | 0 B |
| 1,024 | 193.6 | 5,165,956 | 1 | 35,840 B | 0 B |
| 16,384 | 884.2 | 1,130,966 | 1 | 527,360 B | 0 B |
| 65,536 | 2,898.9 | 344,961 | 1 | 2,100,224 B | 0 B |

Each queued packet has one allocation containing 96 B of metadata and an exact-size payload. Queue arrays and
plugin/handle storage are allocated before the timed loop and excluded from the heap deltas. The copied-payload
budget is 4 MiB globally, and injections share the existing 1024-item bound with messages and posts. Counters stay
reserved until the allocation is freed. Retained heap is requested live memory, not allocator pages or process RSS.

The same isolated run measured raw dispatch at 27.1 ns/packet, the C++ raw-text filter at 74.3 and the C++ chat
filter at 79.8 (159.1 added ns/callback). The previous raw result was 28.8 and chat was 93.9; these differences
do not establish a speedup. Both filter pass paths remain within their 200 ns/callback budget. Typed modification
remains above that budget at 333.7 added ns/callback. The raw dispatch implementation is unchanged.

Verification: the final full ReleaseSafe suite passed 229 tests with three platform skips. The 18 packet unit
tests and 15 packet integration tests passed in Debug, ReleaseSafe and ReleaseFast, along with native C++ checks.
Coverage includes copied-buffer lifetime, FIFO sends, stale/reused handles, route invalidation, transfer rejection,
initialization publication, byte/count exhaustion, allocation failure, shutdown cleanup, deferred completion chains,
four submitter threads and two worker queues, malformed/truncated input, and the 64 KiB boundary. The managed
transport test delivers packets to player and backend, verifies listener bypass and compressed/encrypted maximum-size
delivery, and checks both injected radius fields replay to the new backend after transfer. C/C++ ABI layout checks,
old-host SDK rejection, formatting, whitespace checks, and Windows/Linux ReleaseSafe builds passed.

Linux runtime behavior, injection transport throughput, lookup scaling, multi-worker network throughput, process
CPU/RSS and allocator page retention were not measured. The supported injection set is Text in both directions and
RequestChunkRadius to the backend; other packet kinds remain unsupported.

## Windows process counters

Recorded 2026-10-12 on Windows x86_64, 12 logical CPUs, Zig 0.17.0, ReleaseFast.
Command: `zig build bench -Doptimize=ReleaseFast -- injection relay --quick`, with other Bifrost builds and tests
stopped. Windows benchmarks previously returned zero for process CPU and resident memory. They now use
[GetProcessTimes](https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-getprocesstimes)
for kernel plus user CPU time and
[K32GetProcessMemoryInfo](https://learn.microsoft.com/en-us/windows/win32/api/psapi/nf-psapi-getprocessmemoryinfo)
for current and peak working set. Working set includes resident shared pages; peak is the process lifetime peak.
These figures are distinct from requested live heap bytes and are not directly comparable to the earlier WSL2 runs.

Injection wall time remains the median of seven samples of 500 batches of 32. CPU is measured in a separate run
of at least 250 ms per packet size (1000 ms without `--quick`), with time checked between blocks of 2048 packets.
Process sampling occurs outside the packet loops and includes every process thread. CPU accounting resolution and
the different sampling window can make CPU ns/packet differ from the wall-time median. The sink still does no
session lookup, compression, encryption or transport work.

| packet bytes | before, wall ns/packet | after, wall ns/packet | CPU ns/packet | packets/s | resident / peak KiB |
|---|---|---|---|---|---|
| 32 | 166.1 | 165.3 | 136.9 | 6,051,208 | 6,708 / 6,708 |
| 1,024 | 224.9 | 275.2 | 261.4 | 3,634,381 | 6,772 / 6,780 |
| 16,384 | 1,049.3 | 1,190.0 | 1,109.7 | 840,363 | 7,304 / 7,304 |
| 65,536 | 3,434.8 | 3,570.3 | 3,390.8 | 280,091 | 8,896 / 8,912 |

Every size still has one allocation per accepted packet and zero retained payload heap after draining. Queued
heap for 32 packets remains 4,096 / 35,840 / 527,360 / 2,100,224 B. Resident memory covers the entire driver,
including its runtime, buffers and allocator pages. The production injection implementation is unchanged; CPU
probes now run between packet sizes, and these two runs do not establish a production speedup or regression.

The real child proxy's raw-relay benchmark reported 83–94% CPU under load and 0.0% with eight silent players;
100% means one fully occupied core. Working set was 6,956 KiB fresh, 9,920 KiB with eight players and 13,776 KiB
at its lifetime peak. All eight measured relay workloads completed with zero lost messages. These are passthrough
relay measurements, not injection transport throughput.

`zig build bench-test` runs the two process-counter checks: 64-bit FILETIME conversion, including the maximum
counter value, and live CPU/resident-memory sampling after touching 4 MiB. Both passed in Debug, ReleaseSafe and
ReleaseFast. `zig build bench-build -Dtarget=x86_64-linux-gnu -Doptimize=ReleaseFast` compiled both benchmark
binaries. The driver stops and joins its proxy worker task if stats collection or output fails. Failed supported
platform counters propagate an error; unsupported injection CPU/resident fields print `null`. Formatting and
whitespace checks passed. Linux runtime counters, macOS counters, injection network throughput and callback tail
latency remain unmeasured in this batch.

## Session memory snapshots

The benchmark now reads session memory from Bifrost's atomic stats. Each owning worker publishes its listener
quota after a turn and during shutdown; the previous atomic read raced with RakNet's non-atomic quota writes.
Session and total heap samples can represent different instants. This change adds no locks or allocations.

On Windows x86_64, `zig build bench -Doptimize=ReleaseFast -- connections --quick` completed both waves at
100 and 500 players with every player joined. Session memory was 86.4 KiB/player at both sizes. Three reconnect
churn rounds had zero failed operations and the same 4,657,709 B live heap after each round. These figures do not
establish a throughput improvement or prove the absence of all leaks; retained allocator pages and listener table
capacity remain distinct from live per-player allocations.

The lifecycle regression checks two connect/disconnect cycles and exact quota equality after worker shutdown.
It passed in Debug, ReleaseSafe and ReleaseFast. The full ReleaseSafe suite passed 231 tests with three platform
skips, and both Linux ReleaseFast benchmark binaries compiled. Linux runtime and multi-worker network behavior
were not exercised in this batch. Formatting and whitespace checks passed.

## Worker link index

Recorded 2026-10-12 on Windows x86_64, Zig 0.17.0, ReleaseFast, with other builds and tests stopped.
Command before and after: `zig build bench -Doptimize=ReleaseFast -- links --quick`. Each result is the median
of seven samples of 65,536 calls through `Proxy.packet`, after 4,096 warmup calls. Both runs use the same seeded
uniform sequence of live IDs and contiguous Link allocations. Links have no managed session: the measurement
covers worker lookup and the unsupported check, excluding queue validation, copying, compression, encryption,
and network delivery. The benchmark rejects missing links and any allocation during lookup.

| live links | list ns/lookup | index ns/lookup | index lookups/s | index heap B |
|---|---|---|---|---|
| 1 | 3.6 | 4.1 | 242,725,926 | 272 |
| 64 | 46.8 | 9.2 | 109,063,072 | 2,052 |
| 512 | 401.4 | 8.2 | 122,337,129 | 16,644 |
| 4,096 | 3,627.5 | 11.0 | 90,757,513 | 131,332 |

The worker now owns one standard-library array hash map instead of an intrusive linked list. Packet delivery,
messages, and transfer requests share its lookup. The table adds the gross heap shown above; Link allocations
are excluded, and their intrusive list node has been removed. Capacity grows with peak live links, is reused
across disconnects, and is freed on proxy destruction. No locks or allocations were added to lookup. These are
lookup microbenchmarks, not injection transport throughput; the one-link result does not establish an improvement.

Registration reserves table capacity before callbacks or asynchronous connection work. Internal IDs are consumed
before callbacks, including on failed connections, and exhaustion returns an error instead of wrapping. This
prevents an old queued transfer request from finding a later player under a reused ID. The ID regression failed
with the former update order and passed with the fix.

The three worker regression tests passed in Debug, ReleaseSafe, and ReleaseFast. They cover rejected connections,
ID exhaustion, lookup after table growth/removal and address reuse, and cleanup at every allocation failure during
registration. The full ReleaseSafe suite passed 234 tests with three platform skips, including existing managed
injection, transfer, disconnect, and shutdown checks. Native and Linux ReleaseFast benchmark binaries compiled;
Linux runtime and multi-worker network behavior were not tested. Formatting and whitespace checks passed.

## Injection scheduler notifications

The injection benchmark now attaches the actual scheduler wake notifier. Each batch checks that the event was
set, resets it before draining, and verifies the exact delivered count. Earlier injection queue measurements
omitted notification work. The sink still performs no session lookup, compression, encryption, or network send;
no worker is suspended on the event, so this does not measure a cross-thread wakeup or its latency.

Recorded 2026-10-12 on Windows x86_64, Zig 0.17.0, ReleaseFast. Command:
`zig build bench -Doptimize=ReleaseFast -- injection`, with other builds and tests stopped. Wall time is the median
of seven samples of 5,000 batches of 32. CPU is sampled separately for at least one second per packet size.

| packet bytes | wall ns/packet | CPU ns/packet | packets/s | allocations/packet | queued heap for 32 | retained payload heap |
|---|---|---|---|---|---|---|
| 32 | 166.1 | 162.5 | 6,018,680 | 1 | 4,096 B | 0 B |
| 1,024 | 205.0 | 200.5 | 4,878,376 | 1 | 35,840 B | 0 B |
| 16,384 | 1,048.2 | 1,044.2 | 954,061 | 1 | 527,360 B | 0 B |
| 65,536 | 3,058.3 | 3,170.7 | 326,981 | 1 | 2,100,224 B | 0 B |

Notifying only on an empty-to-nonempty queue transition was evaluated and rejected. Its wall times were
156.6 / 208.7 / 1,052.9 / 2,979.9 ns, while two runs of the existing behavior measured
151.8 / 243.8 / 1,038.6 / 3,038.2 and 166.1 / 205.0 / 1,048.2 / 3,058.3 ns. These results do not establish a
consistent speedup. Production queue behavior is unchanged. All four final benchmark cases completed with
the expected delivery, wake, allocation, and retained-heap checks; formatting and whitespace checks passed.
Linux compilation/runtime and concurrent notification throughput were not checked in this batch.

## Managed observer memory

Recorded 2026-10-13 on Windows x86_64, Zig 0.17.0, ReleaseFast, with other builds and tests stopped.
Managed workers now omit the passthrough observer pool and links omit observer initialization. Both directions
already use the managed session exclusively. Passthrough observation and authentication retain their own pool.
The benchmark's observer-pool counter reports zero in managed mode; it excludes the separate managed pool.

Fresh-process snapshots use the benchmark proxy with `proxy 1 500 1000 <mode> 9`, send `stats\n`, then close stdin.
Each mode was sampled in three independent processes before and after the change, with no players joined.
Every sample in each group had the exact tracked heap below, and every child exited successfully.

| mode | live heap before | live heap after | observer storage before | observer storage after |
|---|---|---|---|---|
| passthrough | 4,655,653 B | 4,655,661 B | 2,621,440 B | 2,621,440 B |
| managed | 17,386,111 B | 14,699,103 B | 2,621,440 B | 0 B |

Managed workers remove two allocations: 2.5 MiB of receive storage and its slot metadata, including 64 KiB of
decompression history. After the optional pool's 8 B presence tag, the net reduction is 2,687,008 B per worker.
This is allocated heap, not resident memory: the median managed working set was 6,176 KiB before and 6,188 KiB
after, so these fresh-process samples show no resident-memory reduction. The shared Link layout still reserves
space for either mode's observer; removing initialization does not establish a per-player heap improvement.

The regression checks pool presence, each link's mode, the observer's stable pool pointer, and cleanup at every
allocation failure during proxy and link creation in both modes. It passed in Debug, ReleaseSafe, and ReleaseFast.
The full ReleaseSafe suite passed 235 tests with three platform skips, including managed login allocation failures,
injection, transfers, disconnects, and passthrough authentication. Native and Linux ReleaseFast benchmark binaries
compiled. Linux runtime and multi-worker network behavior were not exercised.

Before and after: `zig build bench -Doptimize=ReleaseFast -- managed --quick`, three 500 ms iterations after
300 ms warmup, one worker, four driver threads. All 40 relay workloads completed in both runs. Selected results
for the managed relay with matching compression and no plugins:

| payload / load | trips/s before / after | p50 us before / after | p99 us before / after | CPU before / after |
|---|---|---|---|---|
| 256 B / 1x1 | 3,412 / 3,276 | 244 / 246 | 408 / 483 | 55% / 59% |
| 256 B / 8x32 | 11,422 / 11,916 | 19,654 / 19,041 | 39,883 / 41,151 | 97% / 94% |
| 20 KiB / 1x1 | 302 / 316 | 3,186 / 3,092 | 3,871 / 3,876 | 66% / 70% |
| 20 KiB / 8x12 | 630 / 762 | 116,750 / 100,351 | 400,572 / 293,930 | 90% / 86% |

Throughput is the median of the three iterations; latency percentiles combine their samples. CPU 100% is one
occupied core. These short runs have mixed throughput and tail-latency changes and do not establish a speedup.
The measured improvement is the worker's allocated heap. Formatting and whitespace checks passed.

## Final native packet API verification

Recorded 2026-10-13 on Windows x86_64 with Zig 0.17.0. The final review covered callback-scoped decoding,
replacement invalidation, queue bounds and ownership, stale handles, transfers, shutdown, ABI layouts and the
C++ packet filter. It found missing cleanup when a producer thread failed to start in the concurrency tests.
Those tests now stop and join started producers before releasing shared state, and limit delivery waits to five
seconds. A regression forces failure at each of four startup positions for both posts and packet injections;
all eight cases passed using the leak-detecting test allocator. The C++ test uses joining thread ownership.

`zig build test -Doptimize=ReleaseSafe --summary all` and the corresponding ReleaseFast command each passed
242 of 245 Zig tests, with three Windows platform skips, and ran the C++ filter checks successfully.
`zig build bench-test -Doptimize=ReleaseSafe --summary all` passed all four benchmark checks. ReleaseFast
`zig build` compiled and packaged the proxy, Zig maintenance plugin, C++ greeter and C++ packet filter for
both native Windows and `x86_64-linux-gnu`. Formatting and whitespace checks passed.

Linux runtime, network behavior with several reuse-port workers, injection transport throughput and callback
tail latency remain unmeasured. The earlier codec, dispatch, injection queue and heap measurements retain their
stated scope; this verification does not establish a new performance result or the absence of all races or leaks.

## Native packet API recheck

Recorded 2026-10-14 on Windows x86_64, 12 logical CPUs, Zig 0.17.0, ReleaseFast.
Command: `zig build bench -Doptimize=ReleaseFast -- decode packet-dispatch injection --quick`.
The API was already implemented on `main`; this change adds a typed replacement-chain regression and a raw
C++ access example in the ABI documentation. Production dispatch, codecs, queue behavior and ABI layouts are unchanged.
These are current measurements, not a before/after performance comparison.

| case | codec-only ns/packet | dispatch ns/packet |
|---|---|---|
| raw access | 1.2 | 28.4 |
| lazy typed decode | 79.5 | 88.6 |
| ten independent decoders | 806.7 | 509.0 |
| ten readers sharing fields | 114.4 | 287.8 |
| raw replacement | 3.6 | 60.8 |
| typed replacement | 179.3 | 176.4 |

Each result is the median of seven samples. Codec samples process 100 x 4096 Text packets; dispatch samples
process 200 x 4096 packets alternating Text and an unknown raw packet. Codec and dispatch columns therefore
have different workloads and must not be subtracted. Sharing reduced the measured ten-reader dispatch cost by
43.5%. Typed replacement remains above the existing 200 ns/callback budget at 352.4 added ns/callback.
The codec has no allocator, its views borrow packet bytes, and its cache lives on the dispatch stack.

| injected bytes | ns/packet | packets/s | CPU ns/packet | allocations/packet | queued heap for 32 | retained heap after drain | resident KiB | peak resident KiB |
|---|---|---|---|---|---|---|---|---|
| 32 | 130.3 | 7,674,597 | 142.0 | 1 | 4,096 B | 0 B | 7,500 | 7,732 |
| 1,024 | 213.9 | 4,676,175 | 161.4 | 1 | 35,840 B | 0 B | 7,100 | 7,732 |
| 16,384 | 872.0 | 1,146,838 | 1,049.9 | 1 | 527,360 B | 0 B | 7,628 | 7,732 |
| 65,536 | 3,407.4 | 293,477 | 2,774.3 | 1 | 2,100,224 B | 0 B | 9,216 | 9,216 |

Injection timings cover validation, copying, queue insertion, scheduler notification, wake reset, draining and
freeing, using seven samples of 500 batches of 32 packets. CPU is sampled separately over at least 250 ms.
Heap figures exclude setup allocations and measure requested live memory, while resident figures cover the
whole process. The sink does no compression, encryption or network work. Transport throughput, callback tail
latency, Linux runtime and multi-worker network behavior remain unmeasured in this run.

Verification: the full ReleaseSafe suite passed 247 of 250 Zig tests with three platform skips. The focused
packet suite passed all 34 tests in Debug and ReleaseFast. All three runs passed the native C++ filter checks.
The new regression chains three typed replacements across both scratch buffers, rejects a malformed fourth
replacement, and checks that later listeners, including a validated listener, retain the third version with shared decoding.
The documented raw callback compiled as C++23 with `-Wall -Wextra -Werror`. Repository formatting and
whitespace checks passed. No full Debug/ReleaseFast suite or cross-platform build was run for this recheck.

## Managed packet injection transport

Recorded 2026-10-14 on Windows x86_64, 12 logical CPUs, Zig 0.17.0, ReleaseFast, four driver threads and
one proxy worker. Command: `zig build bench -Doptimize=ReleaseFast -- injection-transport --quick`.
The driver authenticates eight managed sessions against a real child proxy and encrypted echo backend.
A native packet callback cancels each incoming Text packet and submits a copied packet through `send_packet`.
The player target replies directly; the backend target traverses the backend injection path and returns through
the normal backend relay. These are verified request/reply rates, not isolated injection queue throughput.

| target | packet bytes | load | replies/s median [min-max] | p50 us | p95 us | p99 us | proxy CPU % | resident KiB | peak resident KiB |
|---|---|---|---|---|---|---|---|---|---|
| player | 32 | 1x1 | 7,568 [7,452-7,586] | 89 | 143 | 247 | 72.9 | 9,848 | 9,848 |
| player | 32 | 8x32 | 20,820 [19,512-22,772] | 12,316 | 14,096 | 14,837 | 98.6 | 9,880 | 9,880 |
| player | 1,024 | 1x1 | 3,280 [3,278-3,370] | 246 | 304 | 445 | 78.1 | 9,904 | 9,904 |
| player | 1,024 | 8x32 | 10,562 [10,538-10,934] | 18,886 | 66,825 | 77,096 | 89.8 | 11,240 | 11,240 |
| player | 16,384 | 1x1 | 638 [608-656] | 1,483 | 1,799 | 2,121 | 70.7 | 11,320 | 11,320 |
| player | 16,384 | 8x16 | 1,164 [1,148-1,182] | 96,375 | 184,442 | 248,018 | 98.5 | 12,508 | 13,180 |
| player | 65,536 | 1x1 | 154 [152-158] | 6,382 | 6,915 | 7,119 | 70.3 | 12,772 | 13,180 |
| player | 65,536 | 8x4 | 266 [262-268] | 98,268 | 201,765 | 252,248 | 90.1 | 12,996 | 13,772 |
| backend | 32 | 1x1 | 4,062 [3,860-4,092] | 201 | 266 | 347 | 72.9 | 9,324 | 9,324 |
| backend | 32 | 8x32 | 16,042 [14,994-16,792] | 15,903 | 18,116 | 18,708 | 99.2 | 9,396 | 9,396 |
| backend | 1,024 | 1x1 | 2,252 [2,234-2,276] | 394 | 465 | 647 | 72.9 | 9,424 | 9,424 |
| backend | 1,024 | 8x32 | 7,856 [7,798-8,010] | 25,582 | 74,791 | 104,813 | 96.7 | 10,872 | 10,872 |
| backend | 16,384 | 1x1 | 386 [378-388] | 2,548 | 2,789 | 2,928 | 63.3 | 10,964 | 10,964 |
| backend | 16,384 | 8x16 | 808 [774-836] | 129,632 | 225,997 | 300,226 | 94.5 | 11,900 | 12,944 |
| backend | 65,536 | 1x1 | 90 [90-92] | 10,896 | 11,851 | 12,013 | 60.5 | 12,280 | 12,944 |
| backend | 65,536 | 8x4 | 196 [190-202] | 129,499 | 255,400 | 298,888 | 95.6 | 13,164 | 13,904 |

Throughput is the median of three 500 ms intervals after 300 ms warmup. Latency runs from before driver
encoding through reply decoding and content checks. Percentiles combine the intervals' samples, including
replies drained after each interval; throughput excludes those late replies. Every submitted
request must receive exactly one ordered reply with the expected message fields and per-player content, or the
run fails. Outstanding replies have a three-second drain deadline. Sample storage is bounded and exhaustion
fails the run. Printable pseudorandom message bodies permit strict UTF-8 decoding, with deflate above 256 B
and encryption enabled. Each player has at most the stated number of requests in flight.

CPU and memory cover the child proxy only, excluding driver and backend work on the same host. CPU includes
the measured intervals, draining and sample collection; 100% is one core. Resident memory is sampled after each
case and peak memory covers the lifetime of that destination's proxy. The separate queue benchmark measures
allocation counts. These short loopback measurements do not establish network capacity or a speedup.
Production packet handling and the native ABI are unchanged.

The same command and workload also passed on WSL2 Ubuntu, Linux 6.6.87.2-microsoft-standard-WSL2, x86_64,
12 logical CPUs and Zig 0.17.0. The compiler cache was placed on the Linux filesystem with
`--cache-dir /tmp/bifrost-injection-cache-20261014` after an artifact rename was denied in the OneDrive-backed
Windows cache. All sixteen Linux cases verified exact delivery, order and content.

| target | packet bytes | load | replies/s median [min-max] | p50 us | p95 us | p99 us | proxy CPU % | resident KiB | peak resident KiB |
|---|---|---|---|---|---|---|---|---|---|
| player | 32 | 1x1 | 10,222 [9,704-10,234] | 77 | 124 | 228 | 82.1 | 6,912 | 6,912 |
| player | 32 | 8x32 | 56,170 [55,880-56,636] | 4,346 | 5,925 | 8,615 | 92.0 | 7,168 | 7,168 |
| player | 1,024 | 1x1 | 3,438 [3,416-3,492] | 242 | 329 | 505 | 65.3 | 7,168 | 7,168 |
| player | 1,024 | 8x32 | 14,698 [14,086-14,920] | 16,000 | 27,819 | 40,866 | 85.4 | 8,064 | 8,064 |
| player | 16,384 | 1x1 | 914 [898-980] | 997 | 1,273 | 1,494 | 58.0 | 8,192 | 8,192 |
| player | 16,384 | 8x16 | 1,640 [1,636-1,644] | 69,933 | 110,140 | 127,818 | 93.6 | 9,216 | 9,344 |
| player | 65,536 | 1x1 | 222 [218-226] | 4,345 | 5,022 | 5,182 | 53.7 | 9,472 | 9,472 |
| player | 65,536 | 8x4 | 386 [370-394] | 70,381 | 127,284 | 149,493 | 92.4 | 9,744 | 10,308 |
| backend | 32 | 1x1 | 4,038 [3,830-4,070] | 226 | 319 | 537 | 75.1 | 7,040 | 7,040 |
| backend | 32 | 8x32 | 30,154 [26,546-30,406] | 8,462 | 12,019 | 13,598 | 94.5 | 7,424 | 7,424 |
| backend | 1,024 | 1x1 | 1,934 [1,892-1,970] | 467 | 631 | 867 | 63.4 | 7,424 | 7,424 |
| backend | 1,024 | 8x32 | 12,306 [12,144-12,394] | 19,188 | 31,634 | 39,867 | 94.6 | 8,832 | 8,832 |
| backend | 16,384 | 1x1 | 598 [598-600] | 1,590 | 2,015 | 2,218 | 51.8 | 8,960 | 8,960 |
| backend | 16,384 | 8x16 | 1,256 [1,232-1,320] | 87,234 | 143,431 | 165,172 | 93.1 | 10,624 | 10,624 |
| backend | 65,536 | 1x1 | 136 [134-138] | 7,172 | 7,875 | 8,206 | 44.5 | 10,880 | 10,880 |
| backend | 65,536 | 8x4 | 294 [290-298] | 91,005 | 156,106 | 198,568 | 91.7 | 11,384 | 11,704 |

WSL scheduling, filesystem and networking differ from native Windows and bare-metal Linux. These separate
platform runs do not establish a production throughput advantage. Multi-worker transport throughput and
isolated callback latency remain unmeasured by this scenario.

Verification: Windows `bench-test` passed all six checks in Debug, ReleaseSafe and ReleaseFast. Linux
`zig build test bench-test -Doptimize=ReleaseSafe --summary all`, using the Linux cache above, passed 255 of
256 checks: 249 repository tests and six benchmark tests. The skipped test checks rejection of multiple workers
on platforms without reuse-port support; Linux reuse-port distribution, admission and shutdown tests passed.
The native C++ filter checks passed on Linux. The benchmark regressions check truncated, reordered, altered and
duplicate replies, exclude drained replies from throughput while retaining their latency, and force allocation
failure at all ten job-initialization positions with the leak-detecting test allocator. Formatting and final
whitespace checks passed.

## Injection across Linux workers

Recorded 2026-10-14 on WSL2 Ubuntu, Linux 6.6.87.2-microsoft-standard-WSL2, x86_64, 12 logical CPUs,
Zig 0.17.0, ReleaseFast, eight driver threads and work-stealing scheduling.
Command: `zig build bench -Doptimize=ReleaseFast --cache-dir /tmp/bifrost-injection-cache-20261014 -- injection-workers --quick --driver-threads 8`.

Each destination uses a fresh proxy and encrypted echo backend for each worker count. All rows use the same
32 players, one request in flight per player, deflate above 256 B, and the existing validated native injection
queue. The kernel chooses each connection's reuse-port worker. The benchmark verifies that every configured
worker owns at least one of the 32 connections and every player completes a verified exchange in every measured
iteration, including drain. Throughput counts only replies received before that iteration's timed deadline.
Per-player tags in the sequence stamp detect misrouting even in the smallest 32-byte packet. The sequence is
bounded before its 24-bit counter can wrap. Production packet handling and the ABI are unchanged.

| workers | target | packet bytes | replies/s median [min-max] | p50 us | p95 us | p99 us | proxy CPU % | resident KiB | peak resident KiB | players per worker |
|---|---|---|---|---|---|---|---|---|---|---|
| 1 | player | 32 | 15,431 [15,198-15,651] | 2,058 | 2,371 | 2,612 | 94.2 | 11,904 | 11,904 | 32 |
| 1 | player | 1,024 | 8,857 [8,733-8,942] | 3,577 | 3,987 | 4,246 | 92.0 | 11,904 | 11,904 | 32 |
| 1 | player | 16,384 | 1,878 [1,852-1,895] | 8,182 | 55,553 | 172,473 | 88.5 | 13,568 | 13,568 | 32 |
| 1 | player | 65,536 | 394 [392-395] | 64,751 | 197,807 | 268,477 | 89.0 | 15,260 | 15,700 | 32 |
| 1 | backend | 32 | 8,663 [8,182-8,895] | 3,680 | 4,966 | 5,545 | 94.1 | 12,032 | 12,032 | 32 |
| 1 | backend | 1,024 | 5,886 [4,893-6,216] | 5,476 | 7,617 | 9,739 | 93.8 | 12,160 | 12,160 | 32 |
| 1 | backend | 16,384 | 1,235 [1,189-1,335] | 14,563 | 105,203 | 178,863 | 86.5 | 14,848 | 14,848 | 32 |
| 1 | backend | 65,536 | 307 [304-309] | 84,071 | 228,004 | 389,916 | 90.1 | 20,216 | 20,748 | 32 |
| 2 | player | 32 | 28,857 [27,955-32,561] | 828 | 2,074 | 2,953 | 148.8 | 13,312 | 13,312 | 16 / 16 |
| 2 | player | 1,024 | 18,567 [18,096-18,596] | 1,637 | 2,331 | 2,686 | 187.8 | 13,312 | 13,312 | 16 / 16 |
| 2 | player | 16,384 | 3,623 [3,606-3,670] | 7,732 | 9,730 | 18,755 | 176.4 | 14,848 | 14,848 | 16 / 16 |
| 2 | player | 65,536 | 746 [744-778] | 36,086 | 84,063 | 192,886 | 175.7 | 18,132 | 18,840 | 16 / 16 |
| 2 | backend | 32 | 16,207 [15,560-16,878] | 1,793 | 3,715 | 4,855 | 167.4 | 13,184 | 13,184 | 10 / 22 |
| 2 | backend | 1,024 | 10,727 [10,647-10,764] | 2,852 | 5,242 | 6,189 | 162.9 | 13,312 | 13,312 | 10 / 22 |
| 2 | backend | 16,384 | 1,796 [1,692-1,876] | 14,316 | 28,194 | 167,872 | 126.8 | 16,128 | 16,128 | 10 / 22 |
| 2 | backend | 65,536 | 346 [316-361] | 81,763 | 175,359 | 264,293 | 124.5 | 21,788 | 22,216 | 10 / 22 |
| 4 | player | 32 | 60,542 [60,232-65,739] | 419 | 1,016 | 1,525 | 317.8 | 14,848 | 14,848 | 10 / 4 / 8 / 10 |
| 4 | player | 1,024 | 30,699 [30,266-31,423] | 956 | 1,834 | 2,513 | 346.6 | 14,848 | 14,848 | 10 / 4 / 8 / 10 |
| 4 | player | 16,384 | 5,803 [5,641-5,894] | 5,815 | 8,332 | 11,996 | 370.2 | 16,256 | 16,256 | 10 / 4 / 8 / 10 |
| 4 | player | 65,536 | 1,273 [1,242-1,335] | 21,007 | 47,593 | 110,314 | 367.6 | 22,656 | 23,288 | 10 / 4 / 8 / 10 |
| 4 | backend | 32 | 21,305 [19,940-23,438] | 1,387 | 2,613 | 3,861 | 294.7 | 14,720 | 14,720 | 12 / 11 / 7 / 2 |
| 4 | backend | 1,024 | 9,094 [8,985-11,051] | 3,109 | 5,280 | 8,513 | 263.7 | 14,848 | 14,848 | 12 / 11 / 7 / 2 |
| 4 | backend | 16,384 | 1,665 [1,631-1,777] | 12,057 | 60,695 | 123,124 | 178.6 | 18,176 | 18,176 | 12 / 11 / 7 / 2 |
| 4 | backend | 65,536 | 357 [347-370] | 76,488 | 158,747 | 238,934 | 144.6 | 23,280 | 24,160 | 12 / 11 / 7 / 2 |

Rates are medians of three two-second intervals after 300 ms warmup. CPU, memory, latency and drain accounting
use the same definitions as the transport benchmark above. The worker scenario uses at least two seconds per
interval even with `--quick`. Preliminary 500 ms runs exposed an overly strict progress check that rejected
players whose valid replies arrived during drain. Progress now requires a verified exchange per player per
iteration, including drain, while late replies remain excluded from throughput. The comparison bounds request
packets in flight to 2 MiB at the largest size. All 24 recorded cases passed order, content, identity and delivery checks.

The direct-player 32-byte rate rose from 15,431 replies/s with one worker to 60,542 with four in this run.
Backend scaling was mixed: the 1 KiB result was lower with four workers than with two. Kernel-selected connection
distribution, WSL scheduling and the shared driver/echo-backend host are part of this workload; their individual
effects are not isolated. These are measurements of this setup, not a general capacity or speedup claim.
Isolated callback latency remains unmeasured.

Verification: all seven benchmark checks passed in Debug, ReleaseSafe and ReleaseFast on Windows and in
ReleaseSafe on Linux. They cover missing/empty workers, incorrect or overflowing connection totals, wrong-player
replies including the 32-byte case, order/content/duplicate checks, drained-only reply accounting and allocation
failure cleanup. The existing single-worker transport matrix also passed all sixteen Windows ReleaseFast cases
after the drain-accounting correction, and the worker scenario explicitly skipped its unsupported Windows mode.
The full repository test suite was not rerun for this benchmark-only change. Formatting and final whitespace
checks passed.

## Isolated native callback latency

Recorded 2026-10-14 on Windows x86_64 and WSL2 Ubuntu Linux x86_64, 12 logical CPUs, Zig 0.17.0,
ReleaseFast and four driver threads. Platform runs were sequential, with no other Bifrost builds running.
Command: `zig build bench -Doptimize=ReleaseFast -- callback-latency --quick`.
Linux additionally used `--cache-dir /tmp/bifrost-injection-cache-20261014` before `--`.

The optional scenario wraps the existing native callbacks inside `Packets.run`, preserving their original user
pointers and callback-scoped host access. Every case repeats the same chat packet with a 33-byte message and a
matching `Steve` player name. After 1,024 uninstrumented warmup dispatches, it records 65,536 callback durations
per listener. Normal mode records 262,144 instead. The first listener is reported separately from all later
listeners pooled together. Shared decoding is scoped to each dispatch, so the first shared reader decodes on
every packet and the later nine reuse that result.

Times include the original callback's indirect call, field access or encoding, and clock overhead. Host work
outside that callback, including replacement validation and metrics, is excluded, as are sample storage and
transport. The empty raw callback uses the same wrapper and clock pair to expose the measurement baseline.
No overhead is subtracted from any percentile. Samples use preallocated bounded storage, 512 KiB per listener
in quick mode, plus the existing 128 KiB replacement scratch buffer per case. This instrumentation changes no
production code or ABI. The generic benchmark header's interval timing does not apply to this sample-count scenario.

| platform | case | listener | samples | p50 ns | p95 ns | p99 ns | max ns |
|---|---|---|---|---|---|---|---|
| Windows | empty raw | first | 65,536 | 0 | 100 | 100 | 4,500 |
| Windows | lazy fields | first | 65,536 | 100 | 200 | 200 | 24,100 |
| Windows | independent decoding | first | 65,536 | 100 | 100 | 100 | 24,200 |
| Windows | independent decoding | later | 589,824 | 100 | 100 | 100 | 23,600 |
| Windows | shared fields | first | 65,536 | 100 | 200 | 200 | 8,700 |
| Windows | shared fields | later | 589,824 | 0 | 100 | 100 | 34,500 |
| Windows | raw replacement | first | 65,536 | 0 | 100 | 100 | 100 |
| Windows | chained raw replacement | first | 65,536 | 0 | 100 | 100 | 2,800 |
| Windows | chained raw replacement | later | 65,536 | 0 | 100 | 100 | 2,300 |
| Windows | typed modification | first | 65,536 | 200 | 300 | 300 | 23,700 |
| Windows | C++ chat filter with name lookup | first | 65,536 | 100 | 200 | 200 | 6,600 |
| Linux | empty raw | first | 65,536 | 30 | 30 | 31 | 47,019 |
| Linux | lazy fields | first | 65,536 | 130 | 141 | 150 | 29,896 |
| Linux | independent decoding | first | 65,536 | 101 | 111 | 120 | 26,290 |
| Linux | independent decoding | later | 589,824 | 101 | 111 | 120 | 27,551 |
| Linux | shared fields | first | 65,536 | 130 | 141 | 151 | 20,779 |
| Linux | shared fields | later | 589,824 | 40 | 50 | 51 | 19,006 |
| Linux | raw replacement | first | 65,536 | 30 | 30 | 31 | 10,510 |
| Linux | chained raw replacement | first | 65,536 | 30 | 30 | 31 | 18,675 |
| Linux | chained raw replacement | later | 65,536 | 30 | 30 | 31 | 90 |
| Linux | typed modification | first | 65,536 | 211 | 221 | 240 | 26,831 |
| Linux | C++ chat filter with name lookup | first | 65,536 | 130 | 131 | 141 | 27,822 |

The Windows clock produces 100 ns increments here, so a reported zero means the callback fell within one
clock increment. Linux provides finer resolution in this run. Later shared readers measured 40 ns median
against independent readers' 101 ns, with a 30 ns empty-callback baseline. The native host accessor has work
beyond the protocol decoder, so the first shared reader need not match the independent decoder's cost.
These are observed distributions from one warm-cache run per platform, not production latency bounds or
transport timings. Clock overhead, instrumentation and scheduler interruptions affect the measurements,
especially maxima. No timer baseline or individual percentile is treated as an exact correction factor.

Every dispatch checks its expected action and verifies replacement contents. Sample counts and host error
counters are checked for every measured listener. Benchmark regression coverage exercises all eight setups,
including callback-scoped typed access, chained replacements and the dynamically loaded C++ filter, using
the leak-detecting test allocator. The full repository suite was not rerun for this benchmark-only change.

Verification: all eight `bench-test` checks passed on Windows in Debug, ReleaseSafe and ReleaseFast and on
Linux in ReleaseSafe. Both ReleaseFast latency runs completed all eight cases and their eleven percentile
rows. Repository formatting and final whitespace checks passed.

## Final native packet API validation

Recorded 2026-10-14 with Zig 0.17.0 on Windows x86_64 and WSL2 Ubuntu Linux x86_64. The closing audit
reviewed the native codec, callback scopes, replacement cache, worker queues, handle generations, transfer
epochs, session sends, SDK, C header and C++ example against the packet API requirements. The implementation
already supplies lazy borrowed Text and RequestChunkRadius fields, shared dispatch decoding, validated raw
and typed replacements, and bounded injection through managed transport. This pass adds fuzz coverage,
explicit filtered-test discovery, packet destination ABI checks, CI checks and verification documentation.
Production packet handling, ABI version 1 and the raw dispatch path are unchanged.

Commands used for the full matrix were `zig build test bench-test --test-timeout 120s --summary all`, with
`-Doptimize=ReleaseSafe` or `-Doptimize=ReleaseFast` for the release modes. Linux used the cache directory
shown above. Counts include 124 unit tests, 127 integration tests and eight benchmark checks. The C++ filter
executable passed separately in every mode.

| platform | mode | passed | skipped | timed out |
|---|---|---|---|---|
| Windows | Debug | 256 | 3 | 0 |
| Windows | ReleaseSafe | 256 | 3 | 0 |
| Windows | ReleaseFast | 256 | 3 | 0 |
| Linux | Debug, initial 120-second bound | 256 | 1 | 2 |
| Linux | ReleaseSafe | 258 | 1 | 0 |
| Linux | ReleaseFast | 258 | 1 | 0 |

Windows skips the three reuse-port worker tests. Linux skips the test that requires an unsupported reuse-port
platform. The two Linux Debug timeouts were the existing transfer memory/time stress cases. Both passed in an
isolated retry with their workloads and assertions unchanged:
`zig build test -Dtest-filter="keep transfer time and memory flat" -Dtransfer-report=true --test-timeout 5m --summary all`.
That retry passed all four discovered checks. Across 200 transfers, median transfer time was 644.28 ms and
live heap stayed at 13,372,569 bytes from round 20 through round 200. Across 50 rounds of eight concurrent
transfers, median batch time was 2343.65 ms and live heap stayed at 15,183,200 bytes from round 5 through
round 50. These Debug test timings explain why a 120-second per-test limit was insufficient here, and are
not release performance measurements. The added packet destination ABI assertion also passed a focused
Windows ReleaseSafe check after its addition.

`zig build stress -Doptimize=ReleaseSafe --test-timeout 120s --summary all` repeated the full integration
suite successfully on both platforms: 124 passed and three skipped on Windows, 126 passed and one skipped
on Linux. Native installs passed for Windows ReleaseFast and Linux ReleaseSafe, including Maintenance,
Greeter and PacketFilter. ReleaseSafe installs also cross-compiled successfully for `x86_64-macos` and
`aarch64-linux-musl`, with the proxy and all three plugins built for each target.

`zig build fuzz-test --fuzz=1M --test-timeout 120s --summary all` completed 1,001,958 executions on Linux,
with 1,944 unique runs reported, in a six-second campaign after compilation. Fourteen seeds cover all twelve
Text variants and positive and negative chunk radii. Mutated inputs are bounded to 1024 bytes. The target
checks both injection destinations and decode/encode/decode field and header preservation. No failure was
reported. An initial attempt through the default compiler backend failed with a zero-length coverage-file
error, so the dedicated fuzz step explicitly selects LLVM, which completed the campaign. Normal tests replay
the seeds, while existing tests separately cover the maximum 65536-byte packet and malformed/truncated input.
CI now runs benchmark checks in all three test modes and the bounded LLVM campaign on Linux.

Repository formatting, whitespace checks and final diff review passed. No new production performance claim
is made by this verification pass. The earlier codec, dispatch, queue, callback and managed transport results
retain their documented workloads and limits. macOS and ARM64 runtime tests, the 25x nightly soak, race
sanitizers and exhaustive fuzzing were not run. This evidence does not establish the absence of all races,
leaks or malformed-input failures.

## Native player API revision 2

Recorded 2026-10-14 on Windows x86_64, 12 logical CPUs, Zig 0.17.0, ReleaseFast, four driver threads.
Implementation: `62cb902`, based on `main` at `a235fa0`. The requested `foundations` ref was absent from the remote.

```sh
zig build bench -Doptimize=ReleaseFast -- players packet-dispatch handles --quick
```

Player cases use the median of seven samples of 50,000 calls. Transport state is seeded with a 125 ms RTT,
1,000 acknowledged datagrams and 10 timeout observations so networking snapshots exercise availability and
loss-estimate calculation. These are synthetic benchmark inputs, not measurements of a live connection.
Information and networking calls go through the actual host table and stable handle validation. The network
case includes RakNet statistics collection, timestamp, output copying and loss calculation. The rate case
advances 250 ms between samples. Posts include an empty completion; disconnects use a counting sink with no
transport I/O. Both scheduling cases include allocation, insertion, drain and free. Allocation accounting is
enabled, and each sample checks that live heap returns to its setup baseline.

| operation | ns per call | allocations per call |
|---|---|---|
| copied player information | 37.1 | 0 |
| underlying RakNet statistics | 7.5 | 0 |
| host networking snapshot | 45.2 | 0 |
| backend rate calculation | 16.3 | 0 |
| worker post and completion | 110.2 | 1 |
| disconnect action scheduling | 64.2 | 1 |
| event dispatch, no subscribers | 2.6 | 0 |
| event dispatch, one subscriber | 3.3 | 0 |
| event dispatch, ten subscribers | 16.1 | 0 |

The copied information output is 192 bytes and networking output is 240 bytes. The per-link rate sampler
retains only four counter baselines and a timestamp, occupying 48 bytes. Networking collection runs only on
request, with no background timer, per-packet counter or per-packet allocation. Player-state publication compares
the current state at batch/service boundaries and locks the existing handle table only when that state changes.
These microbenchmarks do not measure total managed-relay throughput or WAN latency.

The dispatch and handle scenarios were also run before editing at `a235fa0`, with the same compiler, build mode
and quick workload. Below are the pre-change and final samples. They are isolated runs, not a statistically
controlled throughput claim. No tests ran alongside the final benchmark.

| packet dispatch case | before ns/packet | after ns/packet |
|---|---|---|
| no plugins | 0.2 | 0.2 |
| idle plugins | 0.2 | 0.2 |
| one raw subscriber | 31.3 | 31.8 |
| one validated subscriber | 60.5 | 56.6 |
| ten subscribers on the hot packet | 151.4 | 155.5 |
| one lazy typed reader | 77.1 | 76.8 |
| ten shared typed readers | 266.5 | 271.7 |
| typed text modification | 168.1 | 170.5 |
| C++ filter with name lookup | 82.9 | 85.6 |

The typed-modification callback remains above its existing 200 ns budget: 340.5 ns/callback in the final run
versus 335.7 ns before this change. Other final dispatch cases passed their printed budgets. Worker ownership
adds callback-local thread state; the zero-subscriber fast path remains unchanged.

| lookup threads | churn | before ns/lookup | after ns/lookup |
|---|---|---|---|
| 1 | no | 5.1 | 5.1 |
| 2 | no | 36.5 | 37.4 |
| 4 | no | 308.5 | 322.3 |
| 8 | no | 1128.5 | 1149.1 |
| 1 | yes | 40.1 | 50.3 |
| 2 | yes | 134.5 | 141.3 |
| 4 | yes | 351.6 | 379.2 |
| 8 | yes | 1125.7 | 1197.0 |

The existing shared handle-table lock still limits heavily contended lookups. Player snapshots reuse that lock
for a bounded copy; transport reads remain on the owning worker. No new locking scheme or dependency was added.

Verification used `zig build test bench-test --test-timeout 120s --summary all`, with the listed optimization
mode. The completed Windows Debug run used `--test-timeout 10m` for the existing cryptographic transfer stress.
Two initial Debug runs were interrupted while investigating its duration; a direct player-filtered run and the
subsequent full run passed. Final compact-sampler Debug network and benchmark checks also passed, 12/12.
Linux used `--cache-dir /tmp/bifrost-player-api-cache`.

| platform | mode | passed | skipped | failed |
|---|---|---|---|---|
| Windows | Debug | 266 | 3 | 0 |
| Windows | ReleaseSafe | 266 | 3 | 0 |
| Windows | ReleaseFast | 266 | 3 | 0 |
| WSL2 Linux | ReleaseSafe | 268 | 1 | 0 |

Each row includes all nine benchmark accounting/cleanup checks. The C++ packet-filter executable also passed.
Windows skips three reuse-port tests; Linux skips the unsupported-platform rejection test. Native ReleaseSafe
proxy and Maintenance, Greeter and PacketFilter builds passed on both platforms. Repository formatting,
whitespace validation and final diff review passed.

Regression coverage includes copied identity/authentication state, stale handles and slot reuse, transfer commit
and shutdown after commit, managed disconnect reason delivery, concurrent producers, two real proxy workers,
callback affinity, queue capacity, allocation failure, closed queues and shutdown cancellation. Real RakNet core
tests delay ACKs by 1,500 ms and expire a reliable datagram to validate RTT, loss estimates and retransmissions.
Unavailable metrics, rate intervals and backend rate-baseline resets are checked separately.

Jitter, duplicate and out-of-order counts, reliability anomaly counts and shared-listener player rates remain
explicitly unavailable. Passthrough disconnect reasons cannot be delivered inside opaque Bedrock encryption.
This pass did not run macOS/ARM64 runtime tests, race sanitizers, a WAN fault emulator or an extended soak.
It does not establish the absence of all concurrency or transport failures.

## Gameplay and entity tracking

Recorded 2026-10-16 on Windows x86_64, 12 logical CPUs, Zig 0.17.0, ReleaseFast.

```sh
zig build bench -Doptimize=ReleaseFast -- gameplay
```

Median of seven samples of 200,000 calls, against one player's table filled to its 1,024-entity bound. Tracked
packet cases include the header decode the proxy already does, the full borrowed decode and the state update.
`header only` and `untracked kind` are what the same packets cost with tracking off. Spawn and remove is one
`RemoveActor`, which scans the table, then one `AddPainting`. Listing copies all 1,024 entries.

| case | ns per call | allocations per call |
|---|---|---|
| header only, tracking off | 2.1 | 0 |
| untracked kind check | 2.1 | 0 |
| `PlayerAuthInput` tracked | 80.7 | 0 |
| `MoveActorDelta` tracked | 73.9 | 0 |
| `MoveActorAbsolute` tracked | 49.1 | 0 |
| `RemoveActor` and `AddPainting` at the bound | 913.3 | 0 |
| `player_gameplay` snapshot | 14.5 | 0 |
| `list_entities`, 1,024 entries | 12,523.5 | 0 |

A full entity table holds 100,661 heap bytes per player; an empty one holds none. The player snapshot lives inline
in the managed session (`bifrost_gameplay` is 232 bytes). Storage only grows when entities are added, so steady
movement allocates nothing. These are microbenchmarks.

End to end, `zig build bench -Doptimize=ReleaseFast -- plugins --quick` adds a `tracking` setup: one plugin
declaring both capabilities, on the managed 512 B echo relay with one worker and one backend, run in the same
session as the other setups.

| setup | load | round trips/s | p50 us | p99 us | proxy CPU |
|---|---|---|---|---|---|
| 0 plugins | 1x1 | 3498 | 234 | 368 | 61% |
| 0 plugins | 8x32 | 10782 | 20801 | 78859 | 92% |
| 1 raw subscriber on the hot packet | 8x32 | 9362 | 23741 | 75985 | 100% |
| 1 plugin tracking gameplay and entities | 1x1 | 2644 | 326 | 580 | 66% |
| 1 plugin tracking gameplay and entities | 8x32 | 7180 | 29944 | 85024 | 100% |

The echo payload is not a tracked packet, so this is almost entirely the opaque relay fast path being given up.
A packet subscriber gives it up only in its own direction, while tracking needs both, so every batch is
decompressed, decrypted and re-encoded each way. Heap per managed player was unchanged at 252.9 KiB with no
entities. Tracking is therefore opt-in and costs nothing while no loaded plugin declares it.

## Resource limits

Recorded 2026-10-17 on Windows x86_64, 12 logical CPUs, Zig 0.17.0, ReleaseFast, same session for both columns.

```sh
zig build bench -Doptimize=ReleaseFast -- relay managed handshake connections
```

Before is a3dc0ec, after adds stage deadlines, the shared queue budget, login and player byte rates, the
backlog pause and per-plugin quotas. Median round trips/s; both runs are single samples on a desktop, so treat
differences under about 10% as noise. The after column was mostly higher, which is not a claimed speedup.

| case | before | after |
|---|---|---|
| relay 512 B 1x1 | 5050 | 5430 |
| relay 512 B 8x32 | 17424 | 19340 |
| relay 20 KiB 8x12 | 1147 | 1250 |
| managed 256 B 8x32, transfers possible | 8608 | 9127 |
| managed 256 B 8x32, relayed | 12683 | 13214 |
| managed 8 KiB 1x1, transfers possible | 730 | 777 |
| managed 20 KiB 1x1, transfers possible | 271 | 301 |
| managed 20 KiB 8x12, 1 decoded subscriber | 714 | 764 |
| observed handshake p50 / p99 us | 6226 / 8885 | 5283 / 7044 |
| joins/s, 2000 players wave 1 | 695 | 881 |
| heap per held player | 269.6 KiB | 269.7 KiB |
| heap after churn, fresh worker | 4659305 B | 4661673 B |

The first after run used a 2 MiB/s default for `player_bytes_per_second`, and one benchmark player pushing about
6 MiB/s of decoded echo got disconnected as a flood (0 round trips at 8 and 20 KiB 1x1 on the decoded paths). The
default is now 8 MiB/s, and the table shows that run. Real clients send far less, but the limit shouldn't trip on
a legitimate heavy sender.

Reconnect churn lost a round of 32 cycles in both builds (2 of 6 baseline rounds, 1 of 9 after); one after round
right behind a WSL test run lost 2385. Alternating runs of both builds showed the same pattern, so this is host
UDP loss, not the change.

Per turn the worker now reads the clock once and walks the (usually empty) backlog list; links are swept once a
second. A decoded player batch adds one clock read and a token bucket update, and each backend poll reads the
player's RakNet queue counts. Nothing on these paths allocates or takes a lock. The budget is one atomic shared
by all workers, touched only when a packet is queued behind a dial, login or transfer.

Stress coverage in `tests/integration/limits.zig` and the unit tests, all passing on Windows and Linux (WSL):
4096 queues inside their own limits exhausting one budget and draining to zero; 8 threads hammering one budget;
16 real players filling the shared budget so the 17th is refused while the rest stay; 20 connect, queue and leave
cycles returning every byte; a silent client timed out at login; 6 parallel logins against 1 login a second;
a 1 MiB-per-batch compression bomb ending only its sender; 600 queued backend messages held behind a player that
stops acking for 1.5 s and then delivered in order; the same player cut off after `slow_player_timeout_ms`; a
transfer refused past `max_concurrent`; and one plugin's message and injection quota leaving another's intact.

## Final audit, 1.2.1-rc.3

Recorded 2026-10-17 on WSL2 Ubuntu, 12 logical CPUs, Zig 0.17.0, ReleaseFast, work-stealing scheduling.
`zig build bench -Doptimize=ReleaseFast` ran every default scenario. The injection scenario had been failing since
the per-plugin quota landed, because one 32-packet batch at 64 KiB is 2 MiB against a 1 MiB plugin quota; the
benchmark now raises its own quota and `bench-test` runs it.

Passthrough against f9f55c9, the last commit before managed sessions, plugins and limits. Two alternating runs of
`-- relay` in one session, round trips/s:

| case | f9f55c9 run 1 / 2 | 1.2.1-rc.3 run 1 / 2 |
|---|---|---|
| 64 B 1x1 | 8716 / 7274 | 9069 / 8517 |
| 512 B 1x1 | 9089 / 8312 | 6743 / 8857 |
| 512 B 8x32 | 40562 / 39102 | 30678 / 39576 |
| 8 KiB 1x1 | 5168 / 4660 | 3518 / 4231 |
| 20 KiB 8x12 | 3008 / 2483 | 2417 / 2015 |
| fresh proxy RSS | 3456 KiB | 4224 KiB |

Small payloads are at parity once the noisy first run is set aside. Payloads of 8 KiB and up are 10 to 20% lower
in both runs. A perf profile of the proxy during `relay` puts Bifrost's own frames (`Proxy.turn`,
`Proxy.onMessage`, `Link.onBackendMessage`) at about 3% of proxy CPU; the rest is RakNet reliability and
fragmentation, zio and syscalls, and the RakNet pin has moved since f9f55c9. Fresh RSS grew by 768 KiB.

Plugin costs from the same full run, ns per packet: no plugins 0.2, ten plugins without subscriptions 0.2, one raw
subscriber 34.7, one decoded subscriber 60.9, ten subscribers on other ids 64.7, one replacement 76.5, lazy typed
read 85.6, typed text modification 179.5. Managed echo at 512 B 8x32 runs 21464 round trips/s with no plugins,
20969 with ten idle plugins, 15142 with one raw subscriber and 10719 with gameplay and entity tracking. Player APIs:
`player_info` 35.3 ns, network snapshot 38.5 ns, worker post 96.8 ns with one allocation. Joins/s at 2000 players
1073 and 1017 over two waves, 221.2 KiB RSS and 269.7 KiB heap per held player, and churn rounds return to the same
heap.

Linux injection queue, ns per packet: 32 B 118.7, 1 KiB 168.0, 16 KiB 9765.6, 64 KiB 51886.7. The large cases are
glibc giving the heap top back after each drained batch and faulting it in again; with
`MALLOC_TRIM_THRESHOLD_=268435456 MALLOC_MMAP_THRESHOLD_=268435456` they drop to 645.4 and 3074.8. The proxy links
glibc on Linux, so bursts of large injections pay this in production too. Text-sized injections are unaffected.

## glibc top pad

Recorded 2026-10-17 on the same WSL2 host, ReleaseFast. On glibc the proxy and bench now call
`mallopt(M_TOP_PAD, 4 MiB)` at startup, so a burst of large frees no longer hands the heap top back only to fault
it in again. musl, macOS and Windows are untouched.

Injection queue, ns per packet: 16 KiB 9765.6 -> 639.9, 64 KiB 51886.7 -> 2502.7; 32 B and 1 KiB unchanged.

Whole proxy, `-- connections managed`, alternating control / pad / control / pad with `MALLOC_TOP_PAD_` standing
in for the call:

| case | control 1 / 2 | 4 MiB pad 1 / 2 |
|---|---|---|
| joins/s, 2000 players wave 1 | 816 / 981 | 934 / 1077 |
| managed 256 B 8x32, transfers possible | 11793 / 12879 | 12949 / 12590 |
| managed 256 B 8x32, relayed | 26114 / 28891 | 28575 / 28426 |
| managed 8 KiB 8x32, transfers possible | 1612 / 1942 | 1942 / 1925 |
| managed 20 KiB 8x12, 1 decoded subscriber | 1017 / 1151 | 1045 / 1131 |
| RSS per held player, 2000 players | 221.1 / 221.5 KiB | 221.3 / 221.3 KiB |
| heap after each churn round | 4658873 B | 4658873 B |

The first control run was slow across the board, so the throughput rows are noise; the second pair is level.
Memory per player and after churn is the same. Setting the pad also turns off glibc's adaptive mmap threshold,
which none of these cases showed a cost for.

## Worker reply queues

Recorded 2026-10-18 on Windows x86_64, 12 CPUs, ReleaseFast, `-- queues`, while other desktop apps held the host
near 45% load. Plugin replies, messages, injections and actions reach a worker from any thread, so a per-worker SPSC
queue or a ring-decomposed MPSC would need every producer registered up front; only multi-producer designs fit.
freref/spsc-queue's build script doesn't run on Zig 0.17 and ringmpsc is Linux only, so the comparison
uses local copies of the three shapes. One million items, one consumer draining in batches, queue of 1024:

| producers | spin (current) items/s | mutex items/s | lock-free ring items/s | p99 spin / mutex / ring us |
|---|---|---|---|---|
| 1 | 7.5 M | 9.4 M | 26.4 M | 42.6 / 141.2 / 4.8 |
| 4 | 6.8 M | 23.5 M | 13.0 M | 89.5 / 133.9 / 122.9 |
| 24 | 4.5 M | 5.5 M | 9.8 M | 147.2 / 485.1 / 264.8 |

The worst case still moves 4.5 M items/s, about 220 ns each, while per-plugin quotas keep real reply traffic in the
thousands per second, and the spin lock holds up when oversubscribed with the best p99 at 24 producers. The task pool
and reply queues stay as they are: bounded, drained once per turn, futex sleep when idle, and closed before
shutdown drains them.

## Allocation audit, allocators and maps

Recorded 2026-10-18 on Windows x86_64, ReleaseFast, `-- relay managed connections --quick`, with the host partly
loaded by other apps; throughput differences under 5% are noise here. The relay and managed tables now report proxy
allocations per round trip.

Forwarding below the MTU never reaches the allocator: 64 B and 512 B single-player relays are 0.00 per round trip
in passthrough and every managed setup, and the loaded rows only pay RakNet's outbound queue when a player falls
behind (about 0.5 at 512 B 8x32). Above the MTU passthrough pays about one allocation per fragment, 12.0 at 8 KiB and
30.1 at 20 KiB, the same as managed. Tracing the bench proxy put them all in raknet-zig's reassembler: fragment
buffers bigger than its largest 1200 B class are freed after every message, and every reassembled message gets a
fresh output buffer. A raknet-zig change that adds a 1536 B class, keeps up to 16 KiB of fragment storage and a
16 KiB output buffer per session took 8 KiB round trips to 0.00 and 20 KiB to 6.0 in a `--fork` run, with 8 KiB 1x1
going from 978 / 1028 to 1064 round trips/s and p50 from 922 / 905 to 811 us. It is not committed or pinned here
yet; it costs up to 32 KiB more per session that receives large splits.

`std.heap.smp_allocator` against the default libc allocator, alternating c / smp / c / smp in the bench proxy:

| case | c allocator | smp allocator |
|---|---|---|
| relay 8 KiB 1x1, round trips/s | 1122 / 1158 | 1138 / 1116 |
| relay 20 KiB 8x12, round trips/s | 888 / 968 | 1000 / 988 |
| RSS per held player, 500 players | 282.0 / 282.0 KiB | 303.5 / 303.8 KiB |
| RSS above fresh after 1000 players left | 14212 / 12256 KiB | 64864 / 65316 KiB |
| RSS after the first churn round | 9168 / 8928 KiB | 12364 / 13448 KiB |

Throughput is level and smp keeps more memory, so the libc allocator stays. mimalloc has no Zig 0.17 package and
wasn't built; with forwarding allocation free below the MTU there is little for it to win.

verztable builds from source on Zig 0.17 but not as a package. Against the link index Bifrost uses, ns per lookup:
64 links 2.07 vs 1.77, 1000 links 2.44 vs 2.01, 10000 links 3.12 vs 2.25. Packets find their link through the RakNet
session, so that index is only consulted by plugin calls that already cost tens of ns; no change.

Tracy: zig-gamedev/ztracy's build script doesn't run on Zig 0.17, so `-Dtracy=true` compiles Tracy v0.13.1's client
directly behind `src/trace.zig`. Default builds don't fetch or link it. Metrics add two clock reads per worker turn
and plain stores for the new counters; the RakNet totals are sampled once a second with the deadline sweep.

## NetherNet, 2.0.0-rc.1

Recorded 2026-10-20 on Windows 11, 12 logical CPUs, Zig 0.17.0, ReleaseFast, `-- --quick`. RakNet is gone, so the
comparison is against the last Windows RakNet numbers above (`## Windows`) on the same machine. Every hop is now
HTTP signaling, ICE, DTLS and SCTP through libdatachannel's thread pool (4 threads per process), and the bench
driver hosts its players and backends in one more such process.

| case | RakNet (Windows) | NetherNet |
|---|---|---|
| relay 512 B 1x1, round trips/s | 5076 (p50 155 us, p99 303 us) | 2470 (p50 391 us, p99 536 us) |
| relay 64 B 1x1 | | 2348 (p50 405 us), 73% proxy CPU |
| relay 512 B 8x32 | | 10016, 4.9 MiB/s, 217% proxy CPU |
| relay 8 KiB 8x32 | | 1718, 13.4 MiB/s, 286% proxy CPU |
| allocations per relayed round trip | | 0.00 in every relay and managed case |
| joins/s, 500 players, 64 in flight | 1149 (1 healthy backend) | 127 / 117 (p50 418 / 466 ms) |
| churn cycles/s, 32 tasks | 307 to 836 | 121 to 137, 0 failed |
| RSS per held player, 500 players | Linux only before | 675 KiB |
| fresh proxy RSS | | 8212 KiB |

A round trip crosses four DTLS/SCTP legs, each a thread handoff into libdatachannel and back, so latency per hop
roughly doubles against RakNet. Joins are bound by two WebRTC handshakes per player (player and backend dial),
each with an ECDSA P-384 identity signature, which is why the join rate is about a tenth of RakNet's. The
observed-handshake row in the scenario includes the backend dial, about 25 ms, that the raw row doesn't.

Memory: each player holds two connections. The receive ring was 1 MiB per connection and gets touched page by
page as it wraps, so it is now 512 KiB; heap per player went from 3086 to 2062 KiB, most of it reserved and never
touched (scratch and send buffers sized for a full 256 KiB SCTP message). Most of the 675 KiB RSS per player is
libdatachannel's own per-connection state, which only shows in RSS. Churn rounds return to the same heap.

Workers, 32 players at 512 B 8x32: 1 / 2 / 4 / 8 workers at 10572 / 11588 / 12898 / 10984 round trips/s. Bifrost
workers aren't the bottleneck any more; the shared native pool is (`[nethernet] threads`).

Managed, 256 B 8x32 from the same run: passthrough 11506, managed relayed 9752, managed with transfers possible
(every batch decoded) 6190 round trips/s. Join time per player 24.7 ms passthrough, 35.5 ms managed.

The first quick run let only 8 of 100 and 117 of 500 bench players in: every bench player dials from 127.0.0.1
and `max_negotiations_per_ip` defaults to 4. The bench proxy now raises both negotiation limits.

## Dependency and codec audit, 2.0.0-rc.10

Recorded 2026-11-08 on Windows 11, 12 logical CPUs, Zig 0.17.0, ReleaseFast, with other desktop apps running.
Bedwire 0.4.0 -> 0.5.6, nethernet 1.7.0 -> 1.9.0 and zio moved from the EuroZig pre-merge branch to upstream
lalinsky/zio 0.19.0, which now targets Zig 0.17 and carries the batch callback use-after-free and IOCP accept and
connect fixes. Bedwire 0.6 and later drop protocol-zig from sessions and move to Minecraft 1.26.60, which is a
separate migration.

Bedwire's libdeflate backend was never switched on, so managed sessions used std's flate. It is now the default
(`-Dlibdeflate=false` goes back) at level 1. Bifrost already links libc, and each worker keeps one compressor and
one decompressor, so the memory cost is small. `-- deflate --quick`, one batch in process, us per batch, two runs:

| data | size | pure Zig encode / decode | libdeflate encode / decode |
|---|---|---|---|
| game | 256 B | 0.21-0.22 / 0.65-0.70 | 3.71-3.75 / 0.25-0.26 |
| game | 512 B | 0.36-0.37 / 0.86-0.98 | 3.84-3.94 / 0.33 |
| game | 1 KiB | 14.5-14.6 / 1.26-1.27 | 4.34-4.47 / 0.42 |
| game | 8 KiB | 46.4-46.8 / 9.35-9.40 | 11.4-11.8 / 3.50-3.65 |
| game | 64 KiB | 256 / 44.7-44.9 | 59.9-60.6 / 13.2-14.2 |
| noise | 8 KiB | 93.6-95.6 / 42.6 | 19.3 / 0.09 |
| noise | 64 KiB | 1094-1112 / 324-325 | 344-346 / 1.13-1.15 |

Output sizes are the same on game data and up to 5 points smaller on noise below 1 KiB. Up to 512 B Bedwire's
pure Zig encoder writes one fixed Huffman block, which libdeflate can't match: a 256 to 512 B batch costs about 3 us
more per round trip. From 1 KiB up the round trip is 3 to 4 times faster. libdeflate level 3 gave the same output
as level 1 here at 1.3 to 2 times the encode time.

End to end, `-- managed --quick` alternating pure Zig and libdeflate proxies against one driver couldn't separate
them: passthrough and relayed rows, which never touch the codec, moved 8 to 25% between runs, and libdatachannel
dominates proxy CPU. Treat the table above as the evidence and the managed rows as unchanged within noise.

Rejected:

- baskingspot/fastmem: its AVX2 copy beats ucrt and compiler-rt by 1.1 to 2.3 times in isolation (16 B to 1 MiB,
  aligned and misaligned), move and set are level. Bifrost forwards payload slices straight to libdatachannel, which
  copies with its own libc, and the remaining Zig copies are small or once per login. The export layer that would
  replace memcpy everywhere is ELF only.
- baskingspot/compress: builds with Zig 0.16 only. Its DEFLATE would replace the libdeflate backend above, which
  Bedwire already vendors and tests.
- baskingspot/stdx, http and tls, zmath, zBench: nothing on Bifrost's paths needs them. Config, HTTP signaling and
  DTLS belong to zig-toml, nethernet and libdatachannel.
- libxev: zio covers the event loop and Bifrost's own I/O is limited to signaling and health probes.
- zig-gamedev/ztracy: `-Dtracy=true` already builds Tracy's client directly, see the allocation audit above.

## Dependency update and unchanged batches, 2.0.0-rc.11

Recorded 2026-11-12 on Windows 11, 12 logical CPUs, Zig 0.17.0, ReleaseFast. "Old" is rc.10 (nethernet 1.9.0, zio
0.19.0) and "new" is rc.11 (nethernet 1.11.0, zio 0.20.1), built once each and run in turn on the same machine.

Memory and joins, `-- connections`, three runs each:

| | old | new |
|---|---|---|
| RSS per held player at 2000 players | 657 / 656 KiB | 382 / 380 / 382 KiB |
| RSS held with 2000 players | 1323 MiB | 773 MiB |
| joins/s, 100 players, first wave | 168 / 144 / 155 | 141 / 171 / 172 |
| joins/s, 2000 players, first wave | 137 / 124 / 126 | 120 / 140 / 133 |
| churn cycles/s, first round | 167 / 161 / 166 | 145 / 144 / 167 |
| heap above fresh after two waves of 2000 left | 64812 B | 64812 B |

The memory comes from nethernet 1.11: 16 SCTP streams instead of libdatachannel's default and 4 KiB DTLS records.
Joins and churn are the same within the spread between runs.

Managed relay, `-- managed --quick`, old and new alternated twice, round trips/s:

| payload | load | old, transfers possible | new, transfers possible | old, relayed | new, relayed |
|---|---|---|---|---|---|
| 256 B | 1x1 | 3050 / 2944 | 2938 / 3034 | 2954 / 2802 | 2966 / 2962 |
| 256 B | 8x32 | 9574 / 9732 | 9548 / 9712 | 9784 / 10082 | 9928 / 10060 |
| 1 KiB | 1x1 | 2330 / 2330 | 2368 / 2370 | 2288 / 2334 | 2392 / 2336 |
| 1 KiB | 8x32 | 7966 / 7948 | 7900 / 7928 | 8054 / 8232 | 8186 / 8182 |
| 8 KiB | 1x1 | 586 / 580 | 590 / 588 | 586 / 586 | 572 / 584 |
| 8 KiB | 8x32 | 1602 / 1628 | 1574 / 1634 | 1648 / 1608 | 1622 / 1570 |
| 20 KiB | 1x1 | 256 / 258 | 258 / 258 | 258 / 258 | 258 / 254 |
| 20 KiB | 8x12 | 658 / 672 | 674 / 656 | 662 / 688 | 676 / 690 |

With transfers possible every batch is still decompressed and read, but one that nothing changed now goes out as the
frame it came in: the "as received" column reads 100% where it used to read 0%. That skips one encode per batch,
which `-- deflate` puts at 3.6 us for 256 B of game data, 11 us for 8 KiB and 60 us for 64 KiB. End to end it
doesn't show. Decoded, relayed and passthrough rows all sit within a few percent of each other at every size, so
libdatachannel and the bench's own client and backend set these numbers, not the proxy's codec work. The earlier
full runs, taken while other work was using the machine, moved 10 to 25% between identical setups.

Workers, `-- workers`, 64 players at 512 B with 8 in flight, round trips/s at 1 / 2 / 4 / 8 workers, two runs:

| build | run 1 | run 2 |
|---|---|---|
| old, work stealing | 15.4k / 19.9k / 20.0k / 19.9k | 13.0k / 18.3k / 18.8k / 18.7k |
| new, work stealing | 15.3k / 20.1k / 20.1k / 17.7k | 13.2k / 18.1k / 19.2k / 18.6k |
| new, pinned | 15.0k / 19.4k / 20.0k / 19.7k | 13.4k / 19.0k / 20.0k / 19.5k |

Two workers beat one by about a third and more add nothing, with proxy CPU flat near 430%: the shared native threads
and the driver are the limit. Workers now start before the health, report and metrics tasks, so a runtime that
deals tasks out in turn gives each worker its own executor. Pinned and work stealing are level at every count, and
the two-worker collapse pinned showed on RakNet doesn't appear.

Raw relay, `-- relay`, one full run each: 64 B 1x1 at 2711 against 2702 round trips/s with p50 362 against 357 us,
512 B 8x32 at 15770 against 14525 [11330-16350]. No allocations per round trip and no lost messages either way.
Proxy CPU with 8 silent players reads 0.0% in both.

Tests: 330 passed and 2 skipped in Debug on Windows and on Linux (WSL2), 332 of 332 in ReleaseSafe and in
ReleaseFast on Windows. TSan, the Linux release modes and a real client were not run for this version.

## Bedwire 0.8.0 and protocol-zig, 2.0.0-rc.12

Bifrost now takes packet codecs from protocol-zig 0.10.1 (Minecraft 1.26.60, protocol 2225) and sessions from
Bedwire 0.8.0. Windows 11, Ryzen 5 5500, ReleaseFast, the rc.11 build (`0f083a5`) against this one, each run twice
in alternating order. The table takes the better of the two runs for each build.

`-- managed`, round trips/s, rc.11 / rc.12:

| payload | load | passthrough | managed, transfers possible | managed, relayed | 1 decoded subscriber |
|---|---|---|---|---|---|
| 256 B | 1x1 | 3610 / 3657 | 3069 / 3229 | 3193 / 3164 | 3173 / 3207 |
| 256 B | 8x32 | 15829 / 15912 | 12123 / 12259 | 12356 / 12654 | 12500 / 12625 |
| 1 KiB | 1x1 | 3207 / 3362 | 3014 / 2953 | 2806 / 2926 | 2871 / 2921 |
| 1 KiB | 8x32 | 19360 / 19497 | 11975 / 12159 | 11926 / 11217 | 10673 / 10998 |
| 8 KiB | 1x1 | 905 / 930 | 806 / 813 | 804 / 798 | 807 / 807 |
| 8 KiB | 8x32 | 2123 / 2095 | 2050 / 2068 | 2085 / 2058 | 2088 / 2101 |
| 20 KiB | 1x1 | 425 / 421 | 356 / 354 | 356 / 358 | 358 / 357 |
| 20 KiB | 8x12 | 906 / 906 | 881 / 855 | 863 / 877 | 885 / 875 |

Every row is within 6% either way, which is what two runs of the same build differ by here. One of the four runs
had its first three setups of every group 25 to 35% low, passthrough included, so a single run is not evidence.

`-- decode ids injection`, ns per packet, rc.11 / rc.12, two runs each:

| case | rc.11 | rc.12 |
|---|---|---|
| lazy decode | 69.1, 70.5 | 67.6, 67.8 |
| independent decode | 688.7, 700.6 | 678.6, 679.7 |
| shared decode | 101.1, 102.0 | 100.2, 100.2 |
| typed replacement | 165.5, 165.6 | 155.4, 154.6 |
| id swap, other actors | 25.2, 25.1 | 27.4, 25.5 |
| id swap, the player | 73.2, 69.3 | 69.3, 72.7 |
| injection, 1 KiB | 155.2, 185.4 | 158.6, 156.4 |

The move changed which library decodes a packet and nothing about when one is decoded, and the numbers agree.

Tests: the full suite and bench-test pass in Debug, ReleaseSafe and ReleaseFast on Windows. A real client, Linux and TSan were not run for this version.

## Readiness pass, 2.0.0-rc.14

Linux (WSL2 Ubuntu 24.04, 12 threads, 7 GiB), ReleaseFast. The rc.14 driver ran the rc.13 proxy (`045c98c`) and the
rc.14 proxy (`1fd553c`) through `--proxy-exe`, alternating, so both see the same driver. Nothing in this pass targets
the relay path; the point was to check that pinned scheduling, routing claims and the signaling changes cost nothing.

`-- relay --quick`, round trips/s, two alternating rounds, rc.13 / rc.14:

| payload | load | round 1 | round 2 |
|---|---|---|---|
| 64 B | 1x1 | 1232 / 1202 | 1350 / 1380 |
| 64 B | 8x32 | 14180 / 12344 | 14334 / 15110 |
| 512 B | 1x1 | 1224 / 1152 | 1354 / 1368 |
| 512 B | 8x32 | 13528 / 10742 | 14314 / 15202 |

Round 1 favours rc.13 and round 2 rc.14 by about the same margin, so the difference is run-to-run noise.

`-- scale` (new): one worker, passthrough, players join one by one, sit idle 5 s, then each sends 64 B every 50 ms
for 5 s and the backend echoes it. Proxy CPU is a share of one core, RTT in ms. rc.14, first run:

| players | RSS | RSS/player | idle CPU | active CPU | messages/s | RTT p50 | RTT p99 | lost |
|---|---|---|---|---|---|---|---|---|
| 0 | 12.0 MiB | - | 0.0% | 0.0% | 0 | - | - | 0 |
| 1 | 17.0 MiB | - | 0.4% | 2.0% | 20 | 5.30 | 5.43 | 0 |
| 50 | 32.3 MiB | 420 KiB | 0.9% | 17.3% | 735 | 5.34 | 5.74 | 0 |
| 100 | 47.8 MiB | 367 KiB | 1.1% | 33.3% | 1399 | 5.53 | 11.10 | 0 |
| 250 | 93.5 MiB | 335 KiB | 3.3% | 63.5% | 3371 | 10.46 | 15.83 | 0 |
| 500 | 170.0 MiB | 324 KiB | 6.7% | 110.1% | 5290 | 21.10 | 36.40 | 0 |
| 1000 | 323.6 MiB | 319 KiB | 17.6% | 145.2% | 6723 | 474.45 | 1257.36 | 0 |

Three runs of each build at 250, 500 and 1000 players, rc.13 / rc.14:

| players | active CPU | messages/s | RTT p50 |
|---|---|---|---|
| 250 | 67.8, 72.8, 69.9 / 63.5, 65.9, 68.3 | ~3360 both | 10.5 to 10.6 both |
| 500 | 119.8, 113.8, 121.8 / 110.1, 106.2, 108.6 | ~5280 both | 20.6 to 25.9 / 20.8 to 21.1 |
| 1000 | 120.9, 141.0, 151.3 / 145.2, 141.6, 142.2 | 7070 to 7503 / 6723 to 7392 | 40.4, 176.8, 268.0 / 474.5, 174.1, 149.1 |

- One worker tops out between 500 and 1000 players at 20 messages a second each: the 1000-player rows ask for
  20,000 echoes a second and get about 7,400, with latency set by queueing. That's the same for both builds; the
  first rc.13 run at 1000 was an outlier. Above about 500 such players, raise `[server] workers`.
- Idle CPU grows with players because every connection keeps its ICE consent, DTLS and SCTP timers running.
- rc.14 starts 3.6 MiB larger: the signaling listener now keeps 128 HTTP workers instead of 32, so idle sockets
  can't hold every one of them. Per-player RSS is unchanged at about 320 KiB.
- The driver's timer granularity on Windows makes this scenario meaningless there (RTT floors at about 15 ms and the
  send rate can't be held), so it's only recorded on Linux.

`-- connections`, rc.14:

| players | wave | joins/s | join p50 ms | join p99 ms | leaves/s |
|---|---|---|---|---|---|
| 100 | 1 / 2 | 123 / 135 | 513.9 / 460.7 | 577.1 / 521.3 | 4792 / 4586 |
| 500 | 1 / 2 | 108 / 131 | 543.4 / 469.3 | 1028.9 / 606.8 | 4142 / 3321 |
| 1000 | 1 / 2 | 113 / 104 | 548.1 / 606.2 | 773.0 / 866.6 | 3337 / 3704 |
| 2000 | 1 / 2 | 101 / 110 | 631.5 / 570.7 | 850.7 / 784.5 | 3736 / 1001 |

RSS per held player is 328 KiB at 2000 players. After two waves of 2000 left, 64,804 B of heap above the fresh proxy
remained; RSS stays near its peak because the allocator keeps freed pages. Three churn rounds left the heap at the
same 2,787,468 B each time, so nothing accumulates across join and leave cycles.

Tests: the suite and bench-test pass on Windows in Debug (360 of 362, 2 skipped) and ReleaseSafe (362 of 362), and
on Linux in ReleaseSafe (361 of 361) and Debug. One Linux Debug run hung in a single test while another suite ran
on the same machine; the test wasn't identified, and two later Linux Debug runs didn't hang. Another Linux Debug run
failed "a player skips several dead backends" under the same load; every dial in that test, the live one included,
gets 500 ms, which a Debug P-384 handshake under load can exceed. A real client and TSan were not run.

## Overhaul, 2.0.0-rc.16

ReleaseFast, 12 threads. One rc.16 driver ran the rc.15 proxy (`2f1d877`) and the rc.16 proxy through `--proxy-exe`,
alternating. This pass fixed bugs and reorganised code; nothing in it targets the relay path, so these runs are
here to show that nothing got slower and to find where the time actually goes.

`-- relay --quick`, round trips/s, rc.15 / rc.16:

| payload | load | Windows 11, round 1 | round 2 | WSL2 Ubuntu 24.04, round 1 | round 2 |
|---|---|---|---|---|---|
| 64 B | 1x1 | 1968 / 1848 | 1922 / 1964 | 1372 / 1296 | 1172 / 1406 |
| 64 B | 8x32 | 8292 / 7902 | 7112 / 7986 | 14054 / 13712 | 12608 / 13926 |
| 512 B | 1x1 | 1860 / 1798 | 1852 / 1850 | 1356 / 1084 | 1062 / 1372 |
| 512 B | 8x32 | 7522 / 8280 | 8620 / 8564 | 14036 / 12546 | 8340 / 13934 |
| 8 KiB | 1x1 | 360 / 422 | 438 / 424 | 478 / 410 | 474 / 480 |
| 8 KiB | 8x32 | 734 / 974 | 1040 / 972 | 1432 / 1122 | 1346 / 1492 |
| 20 KiB | 1x1 | 188 / 200 | 198 / 212 | 246 / 198 | 210 / 232 |
| 20 KiB | 8x12 | 410 / 408 | 408 / 400 | 670 / 602 | 660 / 660 |

Each build wins about as often as it loses in every row, so the difference is run-to-run noise. Both stay at 0
allocations per round trip. `-- managed --quick` on Linux, two rounds each, shows the same: no row where one build
is ahead both times.

`-- scale` on Linux, one worker, rc.15 / rc.16:

| players | RSS/player | idle CPU | active CPU | messages/s | RTT p50 ms |
|---|---|---|---|---|---|
| 50 | 417 / 415 KiB | 1.1% / 0.8% | 19.6% / 16.8% | 743 / 743 | 5.32 / 5.24 |
| 100 | 367 / 366 KiB | 1.1% / 1.2% | 29.6% / 30.8% | 1421 / 1424 | 5.30 / 5.30 |
| 250 | 336 / 334 KiB | 3.3% / 3.0% | 76.7% / 86.9% | 3406 / 3397 | 10.50 / 10.70 |
| 500 | 324 / 324 KiB | 7.7% / 6.2% | 131.4% / 121.7% | 5383 / 5386 | 22.46 / 21.98 |
| 1000 | 319 / 319 KiB | 18.2% / 17.9% | 146.4% / 155.1% | 7578 / 7575 | 106 / 213 |

One run each, so the CPU columns are within noise. Memory per player is unchanged.

### Where the time goes

`-- workers` on Linux (64 players, 512 B, 8 in flight each, 4 backends), round trips/s, and the proxy's threads over
2 s windows while it ran (`top -H`, share of one core):

| workers | rc.15 | rc.16 | rc.16, 8 pool threads | each Bifrost worker | `juice poll` | each of 4 `RTC worker` |
|---|---|---|---|---|---|---|
| 1 | 13140 | 13454 | 13901 | 80 to 94% | 43 to 52% | 35 to 39% |
| 2 | 13242 | 13633 | 17639 | 54% | 52% | 35 to 38% |
| 4 | 16009 | 13782 | 16625 | 30 to 32% | 47 to 52% | 36 to 42% |
| 8 | 14797 | 15552 | 16729 | 16 to 18% | 50% | 41 to 42% |

Stack samples of the one-worker relay proxy (gdb stopping it every 40 ms, 242 stops, 58 of them with the worker
running): 62% of the worker's busy samples were in the kernel sending a UDP datagram through libjuice, 16% in usrsctp,
8% in mbedTLS and the rest in libdatachannel. None were in Bifrost's or nethernet's Zig code.

- libdatachannel sends inline: every `send` runs SCTP, DTLS and one `sendto` on the calling thread, one datagram
  per message. That is what a worker's CPU is spent on, which is why a single worker is the first thing to fill up
  and why the second worker helps.
- Past two workers nothing in the proxy is busy: each worker is at a third of a core or less, the one libjuice
  thread that receives every datagram at half, the pool at 40%. What's left is the benchmark driver, which carries
  the same traffic for both players and backends in one process, so that is most likely what sets the number
  from there.
- A bigger libdatachannel pool (`BIFROST_NETHERNET_THREADS`, the bench's stand-in for `[nethernet] threads`) was
  ahead once on Linux at 2 to 8 workers and behind on Windows, where `-- workers --quick` gave, per worker count
  1 / 2 / 4 / 8: default 10784, 9060 / 12624, 11054 / 12578, 13114 / 13512, 12142; 8 threads 10106, 9064 /
  8314, 9544 / 9868, 11838 / 9814, 11692; 12 threads 10072, 11040 / 10830, 11106 / 11286, 8922 / 11274, 11780.
  Not enough to change the default of up to four.
- New players now go to the worker holding the fewest instead of the next in turn. With a fresh proxy that is the
  same even split as before (the players-per-worker column is unchanged); it only matters once sessions of
  different lengths have left workers uneven.

So the cost of a player is one syscall and one DTLS record per message each way, inside libdatachannel, and
`-- scale` shows what that buys: one worker carries about 500 players at 20 messages a second each. Cutting it
needs datagram batching in libjuice or SCTP bundling across a worker's turn, not anything in Bifrost.

Tests at rc.16: Windows Debug 355 of 357 (2 skipped), ReleaseSafe 356 of 356, a ReleaseSafe stress pass 169 of 169
and bench-test 12 of 12; Linux ReleaseSafe 357 of 357 and ThreadSanitizer 357 of 357 with no reports;
`fuzz-test --fuzz=1M` passes now that its list of injectable packets matches what validation accepts. The Windows
ReleaseSafe and stress runs predate the last review fixes (one more unit test, a few lines in `Link` and `Peer`),
which the Windows Debug and both Linux runs cover. The ReleaseFast suite and a real client were not run.

## nethernet-zig 1.12.0

Linux (WSL2 Ubuntu 24.04, 12 threads), ReleaseFast, `-- relay workers`, two alternating rounds of the same
Bifrost tree against nethernet-zig 1.11.2 and 1.12.0, each with its own patched libdatachannel. Round trips/s:

| payload | load | 1.11.2 | 1.12.0 | p50 us, 1.11.2 / 1.12.0 |
|---|---|---|---|---|
| 64 B | 1x1 | 1214, 1090 | 1598, 1416 | 794 / 614, 891 / 685 |
| 512 B | 1x1 | 1198, 1204 | 1385, 1343 | 827 / 701, 810 / 721 |
| 8 KiB | 1x1 | 449, 443 | 515, 529 | 2173 / 1866, 2193 / 1853 |
| 20 KiB | 1x1 | 223, 225 | 249, 257 | 4480 / 3953, 4384 / 3893 |
| 512 B | 8x32 | 13716, 13528 | 13536, 14125 | |

Workers at 1 / 2 / 4 / 8 stayed within run-to-run noise (12.6k to 16.7k either way). Two libdatachannel changes
do it: SCTP no longer queues a pool task for every acknowledgement, only while a send waits for buffer space, and
each idle pool worker waits on its own condition, so handing a datagram to the pool no longer blocks the one ICE
thread until workers woken earlier have run. Loaded queues are unchanged, since the driver process saturates
first. Tests: Windows ReleaseSafe 174 of 175 (1 skipped).

## Protection, 2.0.0-rc.19

Windows, ReleaseFast, `-- handshake managed --quick`, 91e9b00 against this tree, one run each plus a second
`managed` run of this tree. Admission now takes one mutex per accepted connection, Link counts packets per
managed player and checks a per-turn byte cap, and managed backends are dialed after the login is verified.

| row | 91e9b00 | rc.19 |
|---|---|---|
| join per player, passthrough | 27.1 ms | 25.2 ms |
| join per player, managed relayed | 37.0 ms | 41.0 ms |
| join per player, managed with transfers | 48.4 ms | 40.5 ms |
| handshake observer p50 | 31550 us | 32391 us |
| 1 KiB 1x1 passthrough, round trips/s | 2382 | 1244, then 2374 |
| 1 KiB 8x32 passthrough | 16736 | 8652, then 15600 |
| 1 KiB 1x1 managed relayed | 2094 | 2610 |
| 1 KiB 8x32 managed relayed | 7464 | 9428 |
| 8 KiB 8x32 managed relayed | 1392 | 1760 |

Everything moved within run-to-run noise; the one passthrough outlier came back on the second run. The deferred dial
does lengthen a managed join: the backend's ICE, DTLS and SCTP setup used to overlap the client's settings and login
round trips and now starts after verification. On loopback those round trips are too short for the bench to show
it; over a real network expect about one `bifrost_backend_dial_seconds` more per managed join. The bench driver used to log
every player in as one XUID, which the new one-session-per-account rule turns into evictions, so each bench player
now has its own. Tests: Windows Debug and Linux (WSL2) Debug 393 of 396 each (3 skipped).
