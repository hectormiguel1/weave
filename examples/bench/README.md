# Weave benchmark

One executable with several modes. Every mode runs on one scheduler worker. For related workloads and measurement guidance, see [docs/BENCHMARKS.md](../../docs/BENCHMARKS.md).

Build from the repository root. `scripts/with-nasm.sh` puts a usable NASM on PATH.

```sh
export ODIN="${WEAVE_ODIN:-$(command -v odin)}"
mkdir -p build
scripts/with-nasm.sh "$ODIN" build examples/bench -o:speed -out:build/bench
```

## Usage

```text
build/bench [yield|joins|parked|tcp|yields|timer|cycles] [count]
```

Counts are limited per mode. A count outside the range prints usage and exits 2. A Weave error prints `weave error: <Error>` and exits 1.

| Mode     | Default | Maximum | What one unit is |
|----------|---------|---------|------------------|
| `yield`  | 10000   | 10000   | one rendezvous round trip over two unbuffered channels with a peer task |
| `joins`  | 10000   | 10000   | one typed child task submitted and awaited (spawn + join) |
| `parked` | 10000   | 10000   | one child blocked in a channel receive at the same time |
| `tcp`    | 100     | 1000    | one sequential loopback TCP echo client (not a load test) |
| `yields` | 1000000 | 1000000 | one `yield()` call from the root task (a task to worker to task switch) |
| `timer`  | 1000    | 10000   | one timed sleep of 1 ms, measured against the requested duration, with 64 busy-yielding tasks sharing the worker |
| `cycles` | 50      | 1000    | one full `w.run` (runtime startup and shutdown) in the same process |

Notes on each mode.

- `yield` counts round trips, not individual switches. The number of switches per round is not counted.
- `joins` allocates lazily-grown stacks, so the children are not all running at once.
- `parked` gates on the scheduler's own state, not on a counter the children bump. The parent polls `runtime_snapshot` once every 64 yields and proceeds only when exactly `count` tasks are `Parked` with wait reason `Channel_Receive`. Every submitted child is released and joined on every path, including failures. A 30-second limit bounds the wait. On timeout the run returns `Deadline` and the wait spins one core.
- `yields` has no scheduler switch counter. Each call moves the task to the back of the run queue and switches to the worker loop, which later switches back. Treat the count as yield calls.
- `timer` prints `latency_min/p50/p99/max` in nanoseconds. Latency is measured sleep minus requested sleep, signed, so an early wake shows as negative. Percentiles are nearest-rank on the sorted samples.
- `cycles` runs `w.run` repeatedly. It reads `/proc/self` for open fds, threads and mappings. The first 10 cycles warm the allocator. Later cycles fail with `Invalid` (exit 1) if fds or threads differ from the pre-run baseline, or if mappings or mapped KiB exceed the warm-up level. Thread counts are polled briefly (up to 1 s) because `/proc` can list a joined thread for a few milliseconds.

## Bounded runs

```sh
timeout 10s build/bench yield 10000
timeout 30s build/bench joins 10000
timeout 60s build/bench parked 10000
timeout 60s build/bench yields 1000000
timeout 60s build/bench timer 1000
timeout 60s build/bench cycles 50
timeout 60s build/bench tcp 100
```

Use `tcp` only with small counts. High-count TCP is covered elsewhere.

Measurements depend on the host, the compiler and system load. Run each mode several times on an otherwise idle machine when comparing changes. The numbers in docs/BENCHMARKS.md were taken on a shared host and are not a clean baseline.
