# Iris performance and readiness

These Linux WSL2 runs used Zig 0.17, PHP 8.4 ZTS, 12 logical CPUs and 7.7 GiB of guest RAM.
All transports ran locally. The mTLS results include authentication and encryption costs
on loopback but no WAN delay. Each cell is a single run. Some builds and tests shared the
host during the baseline. The unchanged NetherNet control varied substantially. Use these
numbers to identify bottlenecks, not as capacity guarantees or precise causal estimates.

| Component | Before | After |
|---|---|---|
| Iris | 56f7b52 | 01267cd |
| ext-iris | 6f95cff | 1e34b44 |
| Bifrost | e2517dc, including partial flush | 80b64ad |
| Quark | 57741473e | 5f59076da |

The benchmark fixture and queue instrumentation were applied to both versions. The final
Bifrost run used a local Iris source override as described in [setup](../setup.md).
The default remote dependency stays on the published revision until the new revision
is available upstream.

## Raw transport

[Reproduce](../../tests/bench/raw.md) ? [Before](raw-baseline.csv) ? [After](raw-final.csv)

Each peer completes 1,024 reliable round trips after warmup. One in 32 messages carries
16 KiB. At 500 peers Unix increased from 95,146 to 130,258 round trips/s and p99 fell
from 9.61 to 6.98 ms. The mTLS run increased from 26,456 to 30,072 round trips/s and
p99 fell from 37.88 to 31.31 ms. The NetherNet control also changed from 15,246 to
18,326 round trips/s and p99 fell from 66.15 to 39.70 ms. At 150 peers Unix p99 rose
from 1.68 to 1.95 ms. The 500-peer mTLS peak RSS increased by 700 KiB.

Iris now pools a 16 KiB message plus framing and its ACK. In the 500-peer steady phase
the supplied allocator saw 32,016 to 16 calls on Unix and 64,000 to zero on mTLS.
A separate mTLS test with 10,000 256-byte round trips and a PHP echo server recorded
30,003 to 20,003 read calls. TLS prefetch uses 512 bytes per session. Unconsumed bytes
remain pending and the TLS record limits still apply.

## Mixed workload

[Reproduce](../testing.md#movement-and-combat-latency) ? [Measurements](mixed.csv) ?
[Eight-player syscall samples](mixed-syscalls.csv) ? [Transfers](transfers.csv)

One proxy worker and two flat-world Quark processes share the load. Players enter the same
spawn area on their assigned backend, each with a target. The client uses NetherNet in all
cases, signs in, waits for all players, then sends the next movement and attack pair only
after both replies. The script varies the chunk radius and checks one inventory transaction
per player. Concurrent clients interact with each other's entity broadcasts. This is a dense
spawn workload with a synchronized burst at the barrier. It is closed-loop and reduces the
offered rate when a server slows down. No tick rate or game timeout was adjusted.

- Use the 40 ms join interval for the main comparison. The additional 80 ms rows test
  slower admission at 500 players. Failed attempts have no latency or throughput estimates.
  Joined counts come from server logs and can include joins after another client failed.
  The memory guard ended one slower baseline run below 600,000 KiB of guest available memory.
- The client and proxy share one process. CPU seconds, maximum RSS and context switches
  include startup and teardown. Allocation counts exclude native libraries and PHP.
  Exit TPS and tick usage are medians of the snapshots logged at client disconnects.
  Peak PHP bytes are the maximum reported by either server. Those are not whole-run averages.
- Queue latency measures scheduling to service across the proxy, including connection setup.
  Percentile bounds are rounded up to powers of two in microseconds. Wakeups are consumed
  eventfd notifications. A backlog pause is a Bifrost flow-control event. Traced syscall
  samples are separate from all latency timings.
- Transfer times measure request to observed commit plus dimension change. Each mode used
  18 successive transfers with inventory, virtual-container and reconnect checks. The sample
  is too small to infer tail behavior. The earlier transfer fixture targeted hotbar slot 1.
  The final transfer test again targets the held slot 0. The mixed workload always uses
  slot 1 to keep the attacking hand empty. The benchmark measures event arrival.
  Damage acceptance, rewind and the outcome of a real PvP fight require separate tests.

## Operational findings

In the eight-player run Unix worker wakeups fell from 4,304 to 906 and mTLS from
5,346 to 1,138. The worker schedules Iris callbacks locally and still wakes for external
callbacks. A 4 KiB Bifrost buffer trial raised 150-player Unix allocations from 36,032 to
66,467. Restoring the full buffer brought the count to 35,502. The extension kept its
smaller pool. An isolated 500-client PHP echo run finished around 17.9 MiB instead of
23.8 MiB, although some bursts still reached the earlier peak.

A 180-second native soak replaced 1,800 connections per transport. All 1,798,896 accepted
messages arrived, 1,080 offers were refused under churn, and descriptor counts held at 416.
RSS rose from 13,886 to 17,188 KiB across the first and last thirds. A separate allocator
diagnostic showed stable live heap after warmup and reclaimable retained memory. No forced
allocator trim runs on the production path.

The separate eight-player traces recorded 158,331 to 155,636 total syscalls for Unix,
178,896 to 161,576 for mTLS, and 186,858 to 187,357 for NetherNet. The mTLS test
process made 24,357 reads before and 11,369 after. Transfer medians in milliseconds
were 395 to 451 for NetherNet, 306 to 344 for Unix and 359 to 322 for mTLS.

## Gameplay limits

The 40 ms ramp completed through 150 players in every mode. With 150 players, Unix
attack p99 fell from 100.54 to 61.43 ms, while movement p99 fell from 117.18 to
91.92 ms. At this same load, the final NetherNet control had lower median attack RTT
(19.46 ms vs 27.67 ms for Unix) but higher p99 (158.36 ms). Final mTLS attack p99
was 163.56 ms. At eight players mTLS attack p99 regressed from 3.11 to 4.32 ms.
No blanket improvement to hit registration follows from these measurements.

None of the three final 500-player runs completed at the 40 ms interval. The NetherNet
control exceeded the response deadline after all players joined. Unix lost a connection
during admission and mTLS stopped on a missing message. The earlier NetherNet control
completed but its median exit snapshot was only 4.42 TPS. At the separate 80 ms interval,
only final mTLS completed, with 1.11 s attack p99. This host and configuration did not
sustain a 500-player match at 20 TPS. The barrier holds already joined clients until the
last spawn, and a five-second response failure aborts the cohort. These runs cannot
attribute a timeout solely to the transport.

Keep rollout in staging. Test with real clients, Lumos and Atlas together and measure
rewind decisions and presence across transfers before increasing the deployment limit.
