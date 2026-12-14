"""Run each raw transport in its own Linux process. Write metrics to stdout."""
import csv
import os
import subprocess
import sys
import tempfile
from pathlib import Path

MODES = ("unix", "tls", "nethernet")
PEERS = (1, 8, 50, 150, 500)
TIMING = "user_s=%U system_s=%S rss_kib=%M voluntary=%w involuntary=%c wall_s=%e"
FIELDS = (
    "mode players rtts rtts_s allocs live_bytes waits wakeups would_block "
    "p50_ns p95_ns p99_ns p99.9_ns user_s system_s rss_kib voluntary involuntary wall_s"
).split()
TRACE = "syscalls futex epoll_wait epoll_pwait epoll_ctl sendmsg recvmsg sendto recvfrom read write".split()


def metrics(output):
    return dict(word.split("=", 1) for word in output.split() if "=" in word)


def syscalls(output):
    counts = {}
    for line in output.splitlines():
        parts = line.split()
        if len(parts) >= 5 and parts[3].isdigit() and parts[-1] in (*TRACE, "total"):
            counts[parts[-1]] = int(parts[3])
    return {"syscalls": counts["total"], **{name: counts.get(name, 0) for name in TRACE[1:]}}


def run(command):
    result = subprocess.run(["timeout", "-k", "5", "240", *command],
                            stderr=subprocess.PIPE, text=True)
    if result.returncode:
        raise SystemExit(f"Benchmark failed ({result.returncode}): {result.stderr}")
    return result.stderr


def main(binary, pki):
    os.environ["LC_ALL"] = "C"
    writer = csv.DictWriter(sys.stdout, FIELDS + TRACE, lineterminator="\n")
    writer.writeheader()
    with tempfile.TemporaryDirectory() as directory:
        args = {"unix": [Path(directory).absolute() / "raw.sock"], "tls": [pki], "nethernet": []}
        results = {}
        for peers in PEERS:
            for mode in MODES:
                output = run(["/usr/bin/time", "-f", TIMING, binary, mode, str(peers), "1024", *args[mode]])
                row = metrics(output)
                if int(row["rtts"]) != peers * 1024:
                    raise SystemExit("Incomplete round trips")
                results[mode, peers] = row
        for peers in PEERS:
            for mode in MODES:
                output = run(["strace", "-f", "-qq", "-c", "-w", binary, mode, str(peers), "32", *args[mode]])
                writer.writerow({"mode": mode, **results[mode, peers], **syscalls(output)})
                sys.stdout.flush()


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("Usage: python3 raw.py BINARY PKI_DIRECTORY")
    main(*sys.argv[1:])
