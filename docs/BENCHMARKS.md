# Benchmarks

Start with the [Linux sample](../benchmarks/sample/README.md) for commands, charts and measurements. The other results on this page come from earlier revisions of the runtime and apply only to the workloads and hosts described. The VFS and view comparisons require an external SDK checkout.

## Borrowing mapped and decoded ranges

The [view benchmark](../benchmarks/views/README.md) compares Weave against an external asset SDK using the same synthetic file. Direct slices of a held buffer cost about 1 ns in both libraries. For queued ranges the Weave ring took 144 ns per request and the SDK VFS took 722 ns in the median run. Weave borrows a path and returns a lease. The SDK clones a path and constructs an asset. These timings sample two bytes from a warm range and exclude first inflation. The full-transfer benchmarks below use a different workload.

## Scheduler and native range reads

Each number is the median of 20 timed samples on Linux amd64 with the pinned Odin speed build. Four pairs of processes ran in alternating order with one warmup and five timed repetitions per process. Both revisions used the same benchmark sources and all checksums matched. The baseline is an earlier revision that is not included in the repository.

| Workload | Before | After |
|---|---:|---:|
| Submit and join, 1 worker | 673 ns/job | 289 ns/job |
| Submit and join, 4 workers | 2,548 ns/job | 1,218 ns/job |
| Submit and join, 8 workers | 6,385 ns/job | 3,800 ns/job |
| Native reads, batches of 32 | 254.05 ms | 51.41 ms |
| Mapped reads, batches of 32 | 18.33 ms | 16.55 ms |
| Mapped reads, one at a time | 78.30 ms | 79.28 ms |

The scheduler test submits 20,000 tiny tasks per sample with a window of 128 and 4,096 slots. Leaf tasks skip the implicit drain, workers retire cached stacks and notify joiners under one lock, and awaiting an already complete child takes one critical section. More workers still cost more for jobs this small.

The read test uses 16,384 warm random 4 KiB ranges per sample, one scheduler worker, one blocking worker and no io_uring. A batch of 32 native paths needs one pool submission instead of up to 96. Each path is still opened and closed individually. Single mapped reads were roughly flat. These synthetic tests include checksum time and do not predict cold disk latency or application throughput.

To run these workloads on the current tree, repeat the first command with `-workers` set to 1, 4 and 8. Run both commands from the repository root. The second command uses the compiler named by `ODIN`.

```sh
scripts/with-nasm.sh odin run benchmarks/scaling -o:speed -- -workers:4 -jobs:20000 -samples:5
OPS=16384 PASSES=4 REPS=5 VARIANTS=native_at32,read_files_at32,file_pool_per_op python3 -I benchmarks/random_io/run.py
```

## Whole-file reads and duplicate requests

The [VFS harness](../benchmarks/vfs/README.md) compared two revisions in sessions of 16 and 64 pairs, alternating which ran first. All 160 timed processes passed their checksums. The inputs were synthetic.

| Weave workload | Median before | Median after | Faster pairs |
|---|---:|---:|---:|
| 512 whole-file tasks | 11.021 ms | 9.748 ms | 66/80 |
| 512 checksum jobs | 2.557 ms | 2.253 ms | 68/80 |
| 512 asset loader calls | 11.386 ms | 11.581 ms | 31/80 |
| 64 duplicate requests | 2.269 ms | 2.307 ms | 40/80 |

Whole-file and checksum jobs improved. Asset loading and duplicate reads showed no consistent gain. The SDK job queue ran the same asset loader in 10.430 ms in the later revision. Direct file reads took about 11 ms in these sessions and 4.26 ms in the [VFS comparison](../benchmarks/vfs/README.md), so do not compare absolute times between them.

## Other comparisons

- [VFS comparison](../benchmarks/vfs/README.md)
- [Scheduler slots and wakeups](../benchmarks/scheduler/README.md)
- [Random reads](../benchmarks/random_io/README.md). Batching 32 reads per worker-pool trip reduced the mapped filesystem path from 17.05 times the copy control to 2.30 times with a hand-written loop and 2.88 times with the batch API.
- [Worker scaling](../benchmarks/scaling/README.md). Tiny jobs ran slower with more workers. With 4,096 task slots, four workers reached 0.38 times the throughput of one worker.

## Single-worker runtime measurements

These figures come from [`examples/bench`](../examples/bench/README.md) on an earlier revision. The host had 16 logical cores, ran Linux and carried a load average of 28.6 to 36.5. The compiler was Odin `dev-2026-12-nightly:709b1cf` with `-o:speed`. Treat the numbers as rough.

To run the same modes, use the repository root.

```sh
mkdir -p build
scripts/with-nasm.sh odin build examples/bench -o:speed -out:build/bench
build/bench yield 10000
build/bench joins 10000
build/bench parked 10000
build/bench yields 1000000
build/bench timer 5000
build/bench cycles 50
build/bench cycles 200
MALLOC_ARENA_MAX=1 build/bench cycles 200
```

Each row is the median of three runs.

| Mode | Sample | Total time | Per unit | Range | Peak RSS |
|------|--------|------------|----------|-------|----------|
| `yield` | 10,000 channel round trips | 16.0 ms | about 1.6 µs per round trip | 15.8 to 22.7 ms | 2.8 MB |
| `joins` | 10,000 spawns and joins | 286 ms | about 29 µs per child | 273 to 313 ms | 8.2 MB |
| `parked` | 10,000 children parked at once | 522 ms | about 52 µs per child | 511 to 559 ms | 49 MB |
| `yields` | 1,000,000 `yield()` calls | 578 ms | about 0.58 µs per call | 476 to 653 ms | 6.9 MB |

The timer mode measured a 1 ms sleep while 64 busy-yielding tasks shared the worker.

| Run | p50 | p99 | min | max |
|-----|-----|-----|-----|-----|
| 1 | 36.2 µs | 1.26 ms | 35.0 µs | 21.8 ms |
| 2 | 36.2 µs | 0.97 ms | 35.1 µs | 15.0 ms |
| 3 | 38.4 µs | 1.45 ms | 36.9 µs | 41.2 ms |

These values are sleep overshoot. No idle-scheduler baseline was taken.

Three runs of 50 startup and shutdown cycles and one run of 200 returned file descriptors and threads to baseline, with no mapping growth after 10 warm-up cycles. The first cycle mapped about 360 MiB, or about 41 MiB with `MALLOC_ARENA_MAX=1`. Per-thread glibc arenas are the likely cause, though this was not confirmed with `malloc_stats`.
