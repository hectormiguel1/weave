# Benchmarks

Start with the [current Linux sample](../benchmarks/sample/README.md) for commands, charts and measurements. The experiments below record earlier stages of development. The optional VFS and view comparisons require an external checkout.

## Borrowing mapped and decoded ranges

The [view benchmark](../benchmarks/views/README.md) compares Weave against the sibling FF13 Studio SDK using the same synthetic file. Direct slices of a held buffer cost about 1 ns in both libraries. For queued ranges the Weave ring took 144 ns per request and FF13 VFS took 722 ns in the median run. Weave borrows a path and returns a lease. FF13 clones a path and constructs an asset. These timings sample two bytes from a warm range and exclude first inflation. The full-transfer benchmarks below use a different workload.

## Scheduler and native range reads

Each number is the median of 20 timed samples on Linux amd64 with the pinned Odin speed build. Four pairs of processes ran in alternating order with one warmup and five timed repetitions per process. Both revisions used the same benchmark sources and all checksums matched. The baseline includes the earlier scheduler and whole-file changes described below.

| Workload | Before | After |
|---|---:|---:|
| Submit and join, 1 worker | 673 ns/job | 289 ns/job |
| Submit and join, 4 workers | 2,548 ns/job | 1,218 ns/job |
| Submit and join, 8 workers | 6,385 ns/job | 3,800 ns/job |
| Native reads, batches of 32 | 254.05 ms | 51.41 ms |
| Mapped reads, batches of 32 | 18.33 ms | 16.55 ms |
| Mapped reads, one at a time | 78.30 ms | 79.28 ms |

The scheduler test submits 20,000 tiny tasks per sample with a window of 128 and 4,096 slots. Leaf tasks skip the implicit drain, workers retire cached stacks and notify joiners under one lock, and awaiting an already complete child takes one critical section. More workers still cost more for jobs this small.

The read test uses 16,384 warm random 4 KiB ranges per sample, one scheduler worker, one blocking worker and no io_uring. A batch of 32 native paths now needs one pool submission instead of up to 96. Each path is still opened and closed individually. Single mapped reads were roughly flat. These synthetic tests include checksum time and do not predict cold disk latency or FF13 application throughput.

To repeat each workload on the current tree, vary `-workers` across 1, 4 and 8 and run the read benchmark from the project root.

```sh
scripts/with-nasm.sh odin run benchmarks/scaling -o:speed -- -workers:4 -jobs:20000 -samples:5
OPS=16384 PASSES=4 REPS=5 VARIANTS=native_at32,read_files_at32,file_pool_per_op python3 -I benchmarks/random_io/run.py
```

## FF13 follow-up

The [VFS harness](../benchmarks/vfs/README.md) ran against the same two revisions in separate sessions of 16 and 64 pairs, alternating which revision ran first. All 160 timed processes passed their checksums. Each job used synthetic input. The asset workload calls the actual FF13 SDK loader. The number of pairs with lower elapsed time helps distinguish consistent changes from noisy medians.

| Weave workload | Median before | Median after | Faster pairs |
|---|---:|---:|---:|
| 512 whole-file tasks | 11.021 ms | 9.748 ms | 66/80 |
| 512 checksum jobs | 2.557 ms | 2.253 ms | 68/80 |
| 512 asset loader calls | 11.386 ms | 11.581 ms | 31/80 |
| 64 duplicate requests | 2.269 ms | 2.307 ms | 40/80 |

Whole-file and checksum jobs improved. Asset loading and duplicate reads showed no consistent gain. The FF13 job queue ran the same asset loader in 10.430 ms in the after runs. Compare within this run only. Even the direct file control took about 11 ms here, compared with about 4.26 ms in the earlier run below.

## Earlier comparative benchmarks

See the workload definitions, commands, samples and limitations in the [VFS comparison](../benchmarks/vfs/README.md), [scheduler comparison](../benchmarks/scheduler/README.md), [random I/O benchmark](../benchmarks/random_io/README.md), and [worker scaling benchmark](../benchmarks/scaling/README.md).

The 512-operation VFS comparison uses 7 paired, interleaved speed-build samples. The recorded medians were 4.26 ms for direct file reads, 3.74 ms for VFS warm-cache loads, and 4.18 ms for Weave file tasks; the same FF13 asset loader takes 6.20 ms serially, 5.02 ms through VFS Jobs, and 4.36 ms through Weave blocking jobs. The direct and VFS results are close controls, while Weave's repeated file-task time improved from 13.10 ms in the captured before source to 4.18 ms after the first round of optimizations. Inputs are synthetic 4 KiB files and checksums matched. The VFS lane explicitly primes its mapping cache, while Weave and direct I/O reopen files against the warm OS page cache; read these as workload-specific API costs, not a uniform caching policy.

For random I/O, 65,536 warm 4 KiB reads are processed per pass. Batching 32 reads per worker-pool trip reduces the mapped FS path from 17.05× the copy control (one pool trip per read) to 2.30× with the hand-written loop or 2.88× with the public batch API. These runs were made under high machine load, so the ratios are indicative and the absolute times should not be generalized.

The scaling results still show a throughput limit for tiny jobs once multiple scheduler workers contend: with zero rounds of per-job CPU work, throughput at four workers was 0.29× (256 task slots) and 0.38× (4096 slots) of one-worker throughput; at eight workers it is 0.24× for both capacities. See the scaling README for the full before/after table and the heavier-job results.

## Historical: `examples/bench` (2026-12-26)

The following measurements are from the earlier `examples/bench` benchmark, captured before the comparative benchmark set above. They used one scheduler worker on a heavily shared host and are retained as historical data. Usage and mode semantics are in [examples/bench/README.md](../examples/bench/README.md). They describe that build and machine at that time, not Weave's performance in general.

## Conditions

- Host: 16 logical cores, Linux `7.3.9-1-cachyos`, shared with other workloads. The 1-minute load average was 28.6 to 36.5 across the sampling window. No idle-host run was taken.
- Compiler: `$WEAVE_ODIN`, `dev-2026-12-nightly:709b1cf`, matching `odin-version.txt`.
- Assembler: NASM 3.02 from `.tools/bin/nasm`.
- Build: `-o:speed` for the timed runs; `-debug` for the functional pass. Both built with no errors.
- Source: a private snapshot of the project taken at 2026-12-26 10:55:52 (excluding `.tools` and `build`). The package and benchmark type-checked in that snapshot.
- Process peak RSS is `VmHWM` from `/proc/self/status`, measured after the benchmark body.

## Commands

From the snapshot root, with `.tools/bin` first on PATH:

```sh
ODIN="${WEAVE_ODIN:-$(command -v odin)}"
$ODIN check . -no-entry-point
$ODIN check examples/bench
$ODIN build examples/bench -debug -out:build/bench_debug
$ODIN build examples/bench -o:speed -out:build/bench_speed
build/bench_speed yield 10000
build/bench_speed joins 10000
build/bench_speed parked 10000
build/bench_speed yields 1000000
build/bench_speed timer 5000
build/bench_speed cycles 50
build/bench_speed cycles 200
MALLOC_ARENA_MAX=1 build/bench_speed cycles 200
```

The timed runs repeated `yield`, `joins`, `parked`, `yields`, `timer` and `cycles 50` three times each. Every mode was also run in the debug build (`yield 10000`, `joins 10000`, `parked 10000`, `tcp 100`, `yields 1000000`, `timer 1000`, `cycles 50`). All exited 0. Usage errors exited 2. The benchmark TCP mode was run at 100 clients as a functional check; a separate 10,000-connection loopback check echoed every client.

## Results

Speed build, median of three runs unless noted.

| Mode | Sample | Total time | Per unit | Range (3 runs) | Peak RSS |
|------|--------|------------|----------|----------------|----------|
| `yield` | 10,000 rendezvous round trips | 16.0 ms | ≈1.6 µs per round trip | 15.8 to 22.7 ms | 2.8 MB |
| `joins` | 10,000 spawn + join | 286 ms | ≈29 µs per child | 273 to 313 ms | 8.2 MB |
| `parked` | 10,000 children parked at once | 522 ms | ≈52 µs per child (park, release, join) | 511 to 559 ms | 49 MB |
| `yields` | 1,000,000 `yield()` calls | 578 ms | ≈0.58 µs per call | 476 to 653 ms | 6.9 MB |

Timer latency (`timer 5000`, 1 ms requested sleep, 64 busy-yielding tasks on the same worker), three runs:

| Run | p50 | p99 | min | max |
|-----|-----|-----|-----|-----|
| 1 | 36.2 µs | 1.26 ms | 35.0 µs | 21.8 ms |
| 2 | 36.2 µs | 0.97 ms | 35.1 µs | 15.0 ms |
| 3 | 38.4 µs | 1.45 ms | 36.9 µs | 41.2 ms |

Cycles (`cycles`, repeated `w.run` in one process):

- Baseline before the first run: 4 fds, 1 thread, 33 mappings, 8,860 KiB mapped.
- Three runs of 50 cycles and one run of 200 cycles: zero violations. The checks apply to cycles after the 10 warm-up cycles: fds and threads matched baseline, and mappings and mapped KiB did not exceed the warm-up level.
- First cycle: 369,324 KiB mapped with 44 mappings; cycle 2: 369,660 KiB; flat through cycle 200.
- With `MALLOC_ARENA_MAX=1`, cycle 1 is 41,644 KiB and the value is flat at 41,984 KiB from cycle 2 through 200.
- One of the earlier 50-cycle runs showed a one-time step of +2 mappings and +64 MiB at cycle 3. That is why the check ignores the first 10 cycles.

## What the numbers mean

- `yield` is a round trip through two unbuffered channels with a peer task. It is not a count of individual scheduler switches.
- `yields` is a count of `yield()` calls from the root task. Each call moves the task to the back of the run queue and switches to the worker loop, which later switches back. The scheduler exposes no switch counter, so switches are not counted separately.
- `parked` checks that the scheduler reports exactly 10,000 tasks `Parked` on `Channel_Receive` before it releases them. The gate reads the scheduler's own state, not a counter the children increment.
- `timer` measures sleep overshoot. The percentiles show that under this load, median wake latency is about 36 µs and the 99th percentile is about 1 ms. The maximum is a single-sample tail, and it varied between 15 and 41 ms across runs.
- `cycles` shows that repeated runtime startup and shutdown in one process returns fds and threads to baseline. Mappings do not grow after warm-up. The warm-up step is consistent with per-thread glibc malloc arenas: `MALLOC_ARENA_MAX=1` cuts the first-cycle mapping from about 360 MiB to about 41 MiB. That attribution is a hypothesis supported by the environment-variable change. It was not confirmed with `malloc_stats`.

## Limitations

- Shared host. The load average was 28 to 37 on 16 cores during sampling, so the numbers include scheduling noise from other processes. Treat them as rough, not as a clean baseline.
- Three runs per mode is a small sample. The ranges above are the honest spread.
- One worker only. Multi-worker scaling was not measured.
- The timer numbers are for 64 busy-yielding tasks sharing the worker. No idle-scheduler timer baseline was taken.
- The benchmark's `tcp` mode was run at 100 clients. A separate 10,000-connection loopback check echoed every client; it was a functional check, not a timing result.
- Error paths were exercised only by one forced case: the `parked` gate was mutated in the snapshot to require one more parked child than exists. It returned `Deadline` after the 30-second limit, exited 1, and all children were released and joined. Other error paths were not exercised.
- The benchmark measures the Odin dev-2026-12-nightly compiler build named above. A different compiler build may change the results.

## Defects found

- Fixed in `examples/bench`: the original `parked` gate counted children by incrementing a counter before `chan_recv`, so it could count a child before the child had parked. It now reads `runtime_snapshot`.
- Fixed in `examples/bench`: the original `parked` mode returned early when a submission failed, leaving submitted children parked on the gate. Submitted children are now released and joined on every path.
- Measurement pitfall, fixed: the first diagnostic gate polled after every yield. That made 10,001 polls, each walking all 10,002 task slots under the scheduler lock, and it ran four times slower (about 2.2 s against 0.5 s). Polling every 64 yields restored the baseline.
