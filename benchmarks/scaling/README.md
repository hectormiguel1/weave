# Scaling benchmark: warm typed async fanout

Synthetic benchmark of the scheduler's spawn/join path. It measures how warm,
typed `w.async` / `w.await` fanout scales across worker counts and `max_tasks`
sizes. There is no I/O, no sockets, and no application code.

## Files

- `main.odin`: the benchmark. One configuration per process.
- `run.py`: runner. Stdlib Python 3. Measures the current tree only.
- `out/`: generated output, gitignored. Holds `trees/`, `bin/`, `logs/`,
  `summary-<stamp>.md`, and `summary-latest.md`.

## Requirements

- Odin compiler. The runner defaults to `$HOME/Development/SDK/Odin/odin`.
  Override with `WEAVE_ODIN=/path/to/odin`.
- Python 3.
- Linux or macOS (the runner uses `resource.getrusage`). `AFFINITY` needs
  `taskset`, which is Linux only.
- Optional: `nasm` in `<repo>/.tools/bin`. The runner prepends that directory to
  `PATH` when it exists.

## What is measured

- Workload: `w.async(fanout_job, u64(i))` returning `w.Future(u64)`, awaited
  through a bounded sliding window of 128 in-flight futures. `fanout_job` is a
  deterministic mix function. `rounds` adds synthetic dependent-chain work per
  job. `rounds=0` is the no-op-style case.
- Checksum: the sum of all job results is compared to a serial reference
  computed outside the timed region. A mismatch exits nonzero. The reference
  does not depend on worker count.
- Timing: each process runs one `w.run` containing one untimed warm batch and
  7 timed batches of 20,000 jobs. Runtime creation and teardown are outside the
  timed region.
- Matrix: workers 1/2/4/8 × `max_tasks` 256/4096 at `rounds=0`. Plus a
  granularity series at `max_tasks` 4096, workers 1 and 4, `rounds` 64/1024/4096.
- Passes: one discarded warmup pass over the whole matrix, then `REPS` measured
  passes (default 6). Reported values are medians over all timed batches.
  Spread is the interquartile range.

## Run

The commands below assume the repository root as the working directory. The
runner finds the repository from its own path, so the path to `run.py` works
from anywhere.

```sh
python3 -I benchmarks/scaling/run.py
```

Shorter runs and other options:

```sh
REPS=1 python3 -I benchmarks/scaling/run.py                  # 1 measured pass (plus warmup)
SKIP_BUILD=1 python3 -I benchmarks/scaling/run.py            # reuse out/bin/scaling-current
AFFINITY=0-7 python3 -I benchmarks/scaling/run.py            # taskset -c 0-7 for each process
WEAVE_ODIN=/path/to/odin python3 -I benchmarks/scaling/run.py
OUT_DIR="$HOME/scaling-out" python3 -I benchmarks/scaling/run.py   # write output elsewhere
```

Environment variables: `REPS` (6), `SAMPLES` (7), `JOBS` (20000), `AFFINITY`
(unset), `SKIP_BUILD` (unset), `OUT_DIR` (`benchmarks/scaling/out`),
`WEAVE_ODIN` (`$HOME/Development/SDK/Odin/odin`).

The runner snapshots the root package and `main.odin` into
`out/trees/current` before it builds, so edits made during the run do not
change the measured binary. It writes:

- `out/logs/raw-<stamp>.tsv`: every batch, with process rusage (user/sys time,
  voluntary and involuntary context switches), load average at start and end,
  and checksum status.
- `out/summary-<stamp>.md` and `out/summary-latest.md`: provenance (scheduler
  and tree hashes, binary hash, Odin version), tables, and caveats.

## Direct CLI (single configuration, no runner)

Build from the repository root, then run one configuration:

```sh
ODIN="${WEAVE_ODIN:-$HOME/Development/SDK/Odin/odin}"
mkdir -p benchmarks/scaling/out/bin
"$ODIN" build benchmarks/scaling -out:benchmarks/scaling/out/bin/scaling-direct -o:speed
benchmarks/scaling/out/bin/scaling-direct -variant:direct -workers:4 -max-tasks:256 \
    -jobs:20000 -window:128 -rounds:0 -samples:7
```

Arguments: `-variant`, `-workers` (1..64), `-max-tasks` (2..2^20), `-jobs`
(1..2^24), `-window` (1..128, at most `max-tasks/2`), `-rounds` (0..2^20),
`-samples` (1..31). Output is one `BATCH,...` line per batch, then one
`SUMMARY,...` line with the median.

Exit codes: 0 pass; 1 runtime error or batch checksum mismatch; 2 bad arguments.

A single process is noisy. Use the runner for comparisons.

## Recorded result (2026-12-26)

Source: `summary-20261226T200601.md`, with the raw log in
`logs/raw-20261226T200601.tsv` in the original run directory. That run
compared two variants:

- `before`: the scheduler snapshot from `.tools/perf/before` (sha256
  `00be8b2f…`). That snapshot is not part of this directory, so the current
  runner cannot reproduce the `before` columns.
- `after`: the scheduler as measured (sha256 `74ea621d…`). See Limitations for
  how it differs from the current tree.

Both variants ran with 20,000 jobs per batch, window 128, 7 timed batches per
process, 6 measured passes, and one warmup pass. Affinity was off and the
governor was `powersave`.

### Warm typed fanout, rounds=0 (median ns/job; spread = IQR)

| max_tasks | workers | before ns/job | after ns/job | after/before | before jobs/s | after jobs/s | before CPU ns/job | after CPU ns/job | after sys frac | after ctx/batch | before ctx/batch | load1 (b/a) |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 256 | 1 | 1983.8 (1903.2-2019.0) | 1012.3 (981.6-1063.7) | 0.510 | 504,083 | 987,849 | 2039.7 | 1031.6 | 0.298 | 6.2 | 5.1 | 29.26/29.26 |
| 256 | 2 | 3014.6 (2519.9-3729.4) | 1726.7 (1502.4-1935.6) | 0.573 | 331,724 | 579,156 | 4828.8 | 3134.1 | 0.071 | 115.7 | 162.2 | 29.26/29.26 |
| 256 | 4 | 4274.0 (3591.0-5348.1) | 3530.9 (2632.8-4297.1) | 0.826 | 233,973 | 283,214 | 7595.6 | 9192.8 | 0.064 | 2333.2 | 2407.2 | 29.29/29.26 |
| 256 | 8 | 5514.1 (3969.2-8629.8) | 4251.8 (2657.8-6185.4) | 0.771 | 181,352 | 235,197 | 6471.9 | 7835.0 | 0.119 | 2884.8 | 2177.4 | 29.29/29.29 |
| 4096 | 1 | 7303.1 (7101.9-7493.7) | 1077.9 (1043.6-1169.9) | 0.148 | 136,927 | 927,687 | 7322.2 | 1082.2 | 0.285 | 8.2 | 22.2 | 29.29/29.16 |
| 4096 | 2 | 8875.3 (7860.8-12067.3) | 1977.2 (1741.9-2098.6) | 0.223 | 112,672 | 505,753 | 13171.2 | 2655.0 | 0.080 | 99.0 | 1990.5 | 29.16/29.27 |
| 4096 | 4 | 11856.6 (10837.8-13394.5) | 2840.1 (2423.6-3865.9) | 0.240 | 84,341 | 352,100 | 17653.4 | 3655.6 | 0.133 | 966.8 | 5765.5 | 29.27/29.55 |
| 4096 | 8 | 14868.3 (12879.0-16857.9) | 4461.7 (2938.6-6583.2) | 0.300 | 67,257 | 224,130 | 31155.6 | 14254.7 | 0.132 | 8168.4 | 22041.9 | 29.55/29.09 |

### Worker scaling vs 1 worker (median jobs/s ratio)

| max_tasks | variant | 2w/1w | 4w/1w | 8w/1w | 8w/4w |
|---|---|---|---|---|---|
| 256 | before | 0.66 | 0.46 | 0.36 | 0.78 |
| 256 | after | 0.59 | 0.29 | 0.24 | 0.83 |
| 4096 | before | 0.82 | 0.62 | 0.49 | 0.80 |
| 4096 | after | 0.55 | 0.38 | 0.24 | 0.64 |

### Work granularity: pooled CPU throughput at 1 and 4 workers (max_tasks 4096)

`rounds` is synthetic dependent-chain work per job. `rounds=0` matches the first table.

| workers | rounds | before ns/job | after ns/job | after/before | before jobs/s | after jobs/s | 4w/1w after |
|---|---|---|---|---|---|---|---|
| 1 | 0 | 7303.1 | 1077.9 | 0.148 | 136,927 | 927,687 |  |
| 4 | 0 | 11856.6 | 2840.1 | 0.240 | 84,341 | 352,100 | 0.38 |
| 1 | 64 | 7081.6 | 1149.1 | 0.162 | 141,212 | 870,246 |  |
| 4 | 64 | 10095.3 | 3978.1 | 0.394 | 99,056 | 251,379 | 0.29 |
| 1 | 1024 | 9066.2 | 3300.2 | 0.364 | 110,300 | 303,007 |  |
| 4 | 1024 | 10999.0 | 4666.7 | 0.424 | 90,917 | 214,284 | 0.71 |
| 1 | 4096 | 16422.4 | 10079.1 | 0.614 | 60,892 | 99,215 |  |
| 4 | 4096 | 13769.5 | 8102.9 | 0.588 | 72,625 | 123,412 | 1.24 |

## Limitations

- **Scheduler differs from the measured one.** The recorded `after` scheduler
  (sha256 `74ea621d…`) is not the current `scheduler.odin` (sha256
  `a207ffb1…`). The current file has two differences:
  1. A one-line change in the loop of `task_cancel_subtree_locked`: the loop
     condition is `for slot != 0 && slot != owner.slot` (recorded:
     `for slot != 0`).
  2. The unused helper `task_is_descendant_locked` is removed. The recorded
     tree defines it, and nothing calls it.
- **No cancellations in the workload.** The cancellation traversal change is
  not exercised by this benchmark. The recorded numbers say nothing about
  cancellation performance or correctness.
- **Before numbers are not reproducible here.** The `before` snapshot is
  outside this directory. The runner measures the current tree only.
- **Synthetic workload.** Jobs are no-op-style or dependent-chain arithmetic. No
  I/O, no real task bodies, no wakeups from external events.
- **Shared machine.** Other processes were running during the recorded
  measurement. Load averages are recorded per row. Treat the results as relative
  evidence, not absolute figures.
- **Frequency and placement.** The recorded run used the `powersave` governor,
  no frequency pinning, and no CPU affinity.
- **CPU ns/job includes spinning.** It is process utime+stime across all threads,
  so it counts time spent spinning in the dispatch path.
- **Context switches are indirect.** `ctx/batch` counts voluntary plus involuntary
  switches. It is evidence of parking and waking, not a count of scheduler sleeps.
- **Single-process runs are noisy.** Two runs of the same configuration can
  differ by 20% or more. Compare configurations with the full runner, not one
  direct invocation.
