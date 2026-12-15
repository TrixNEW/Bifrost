# Linux transport benchmark

Build with Zig 0.17 and Bifrost's native dependencies. Install Python 3, GNU time and strace. Use a private absolute directory for
the socket. Set `PKI` to a disposable test PKI directory containing `ca.pem`, `client.pem`,
`client.key`, `server.pem` and `server.key`. Both certificates need the appropriate TLS roles.
Generate pins using the same method as the [deployment guide](../../docs/setup.md).

```sh
set -eu
zig build raw-bench-build -Doptimize=ReleaseFast -Dnative-prefix="$NATIVE"
export LD_LIBRARY_PATH="$NATIVE/lib"
for name in client server; do
    openssl x509 -in "$PKI/$name.pem" -pubkey -noout |
        openssl pkey -pubin -outform DER | openssl dgst -sha256 -r |
        cut -d' ' -f1 > "$PKI/$name.pin"
done
python3 tests/bench/raw.py zig-out/bin/bifrost-raw "$PKI" > results.csv
```

Each process runs both native endpoints on loopback, authenticating NetherNet with pinned
identities, Unix with peer credentials and mTLS with CA verification and peer pins.
The runner covers 1, 8, 32, 50, 150, 300, 500 and 1,000 peers. It measures 1,024
round trips per peer, reduced to 1,000 at 1,000 peers to keep the million-sample limit.
Endpoints connect sequentially, then run concurrently. Each peer sends another reliable
message as soon as it receives its echo. The harness checks size, peer ID and sequence.
Every 32nd message is 16 KiB, staggered across peers. The rest are 128 bytes.
The benchmark measures saturation without Bedrock decoding, PHP, Quark ticks or gameplay
traffic shaping. A single owner drives both endpoints. NetherNet uses native workers
and a shared wakeup with a peer scan. Iris uses one loop with readiness dispatch.

Latency uses nearest-rank percentiles in nanoseconds from send to echo receipt.
Throughput counts completed round trips per second. The timed phase excludes setup and
up to 32 warmup rounds. Allocation counts cover the supplied Zig allocator during the timed
phase. Live bytes include setup and exclude external libraries. The `waits` counter records
Iris poll calls or NetherNet wait attempts, which may return immediately. Iris `wakeups`
counts explicit eventfd notifications. These counters do not measure OS scheduling.
Process CPU, peak RSS and context switches from time include setup and teardown.
The script collects syscall counts separately under `strace -f -qq -c -w` with 32 measured rounds
and 32 warmup rounds. Tracing perturbs scheduling, so discard traced timing results.

## Recorded runs

The [baseline](../../docs/results/raw-baseline.csv) uses Bifrost e2517dc (including the
partial-flush fix) and Iris 56f7b52 with this harness. The [final run](../../docs/results/raw-final.csv)
uses Iris a1d66a3. The driver exercises the native transports directly, so neither run
exercises Bifrost's application queues. Both include the NetherNet control. The baseline predates reporting
of the Iris eventfd and would-block counters, so those cells are empty. Allocation counts exclude
libdatachannel and Mbed TLS heap operations. CPU times are rounded to 0.01 seconds.
Each row is one run on the same WSL2 host. Compilation and unrelated tests may have shared CPU
time with the runs. Interpret small differences and extreme percentiles cautiously, particularly
for one peer where p99.9 is the second-largest observation.
