# Warm typed async fanout scaling

Synthetic benchmark of the scheduler's spawn/join path. It measures how warm,
typed `w.async` / `w.await` fanout scales across worker counts and `max_tasks`
sizes. There is no I/O, no sockets, and no application code.

## Files

- `main.odin` is the benchmark. Each process runs one configuration.
- `run.py` is the runner. It measures the current tree.
- `out/` holds generated output and is gitignored.

## Requirements

- An Odin compiler. The runner defaults to `$HOME/Development/SDK/Odin/odin`. Set `WEAVE_ODIN` to use another path.
- Python 3.
- Linux or macOS, because the runner uses `resource.getrusage`. `AFFINITY` needs `taskset` on Linux.
- NASM on `PATH` or in `.tools/bin`. The runner prepends that directory when it exists.

## What is measured

- **Workload.** `w.async(fanout_job, u64(i))` returning `w.Future(u64)`, awaited
  through a bounded sliding window of 128 in-flight futures. `fanout_job` is a
  deterministic mix function. `rounds` adds synthetic dependent-chain work per
  job. `rounds=0` is the no-op-style case.
- **Checksum.** The sum of all job results is compared to a serial reference
  computed outside the timed region. A mismatch exits nonzero. The reference
  does not depend on worker count.
- **Timing.** Each process runs one `w.run` containing one untimed warm batch and
  seven timed batches of 20,000 jobs. Runtime creation and teardown are outside the
  timed region.
- **Matrix.** Workers 1/2/4/8 × `max_tasks` 256/4096 at `rounds=0`. Plus a
  granularity series at `max_tasks` 4096, workers 1 and 4, `rounds` 64/1024/4096.
- **Passes.** One discarded warmup pass over the whole matrix, then `REPS` measured
  passes (default 6). Reported values are medians over all timed batches.
  Spread is the interquartile range.

## Run

Run these commands from the repository root. The runner locates the repository from its own path.

```sh
python3 -I benchmarks/scaling/run.py
```

Shorter runs and other options are shown below.

```sh
REPS=1 python3 -I benchmarks/scaling/run.py                  # 1 measured pass (plus warmup)
SKIP_BUILD=1 python3 -I benchmarks/scaling/run.py            # reuse out/bin/scaling-current
AFFINITY=0-7 python3 -I benchmarks/scaling/run.py            # taskset -c 0-7 for each process
WEAVE_ODIN=/path/to/odin python3 -I benchmarks/scaling/run.py
OUT_DIR="$HOME/scaling-out" python3 -I benchmarks/scaling/run.py   # write output elsewhere
```

The environment variables and their defaults are `REPS` (6), `SAMPLES` (7), `JOBS` (20000), `AFFINITY`
(unset), `SKIP_BUILD` (unset), `OUT_DIR` (`benchmarks/scaling/out`),
`WEAVE_ODIN` (`$HOME/Development/SDK/Odin/odin`).

The runner snapshots the root package and `main.odin` into
`out/trees/current` before it builds, so edits made during the run do not
change the measured binary. It writes the following files.

- `out/logs/raw-<stamp>.tsv` contains every batch, with process rusage (user and system time,
  voluntary and involuntary context switches), load average at start and end,
  and checksum status.
- `out/summary-<stamp>.md` and `out/summary-latest.md` contain provenance (scheduler
  and tree hashes, binary hash, Odin version), tables, and caveats.

## Direct CLI (single configuration, no runner)

Build from the repository root, then run one configuration.

```sh
ODIN="${WEAVE_ODIN:-$HOME/Development/SDK/Odin/odin}"
mkdir -p benchmarks/scaling/out/bin
"$ODIN" build benchmarks/scaling -out:benchmarks/scaling/out/bin/scaling-direct -o:speed
benchmarks/scaling/out/bin/scaling-direct -variant:direct -workers:4 -max-tasks:256 \
    -jobs:20000 -window:128 -rounds:0 -samples:7
```

The arguments are `-variant`, `-workers` (1..64), `-max-tasks` (2..2^20), `-jobs`
(1..2^24), `-window` (1..128, at most `max-tasks/2`), `-rounds` (0..2^20),
`-samples` (1..31). The program prints one `BATCH,...` line per batch, then one
`SUMMARY,...` line with the median.

Exit code 0 means success, 1 means a runtime error or checksum mismatch, and 2 means bad arguments.

A single process is noisy. Use the runner for comparisons.

## Linux amd64 sample

This run used 20,000 jobs per batch, a window of 128, seven timed batches per process, six measured passes and one warmup pass. It had no CPU affinity and used the `powersave` governor. Load average was about 29. The raw log is not committed.

### Warm typed fanout with zero rounds

Times are medians with the interquartile range in parentheses.

| max_tasks | workers | ns/job | jobs/s | CPU ns/job | sys frac | ctx/batch |
|---|---|---|---|---|---|---|
| 256 | 1 | 1012.3 (981.6-1063.7) | 987,849 | 1031.6 | 0.298 | 6.2 |
| 256 | 2 | 1726.7 (1502.4-1935.6) | 579,156 | 3134.1 | 0.071 | 115.7 |
| 256 | 4 | 3530.9 (2632.8-4297.1) | 283,214 | 9192.8 | 0.064 | 2333.2 |
| 256 | 8 | 4251.8 (2657.8-6185.4) | 235,197 | 7835.0 | 0.119 | 2884.8 |
| 4096 | 1 | 1077.9 (1043.6-1169.9) | 927,687 | 1082.2 | 0.285 | 8.2 |
| 4096 | 2 | 1977.2 (1741.9-2098.6) | 505,753 | 2655.0 | 0.080 | 99.0 |
| 4096 | 4 | 2840.1 (2423.6-3865.9) | 352,100 | 3655.6 | 0.133 | 966.8 |
| 4096 | 8 | 4461.7 (2938.6-6583.2) | 224,130 | 14254.7 | 0.132 | 8168.4 |

### Throughput relative to one worker

| max_tasks | 2w/1w | 4w/1w | 8w/1w | 8w/4w |
|---|---|---|---|---|
| 256 | 0.59 | 0.29 | 0.24 | 0.83 |
| 4096 | 0.55 | 0.38 | 0.24 | 0.64 |

### Added work per job with 4,096 task slots

| workers | rounds | ns/job | jobs/s | 4w/1w |
|---|---|---|---|---|
| 1 | 0 | 1077.9 | 927,687 |  |
| 4 | 0 | 2840.1 | 352,100 | 0.38 |
| 1 | 64 | 1149.1 | 870,246 |  |
| 4 | 64 | 3978.1 | 251,379 | 0.29 |
| 1 | 1024 | 3300.2 | 303,007 |  |
| 4 | 1024 | 4666.7 | 214,284 | 0.71 |
| 1 | 4096 | 10079.1 | 99,215 |  |
| 4 | 4096 | 8102.9 | 123,412 | 1.24 |

## Limitations

- The measured scheduler is an earlier revision. The cancellation traversal in the current code differs.
- The workload issues no cancellations, so it says nothing about cancellation cost.
- Jobs are synthetic arithmetic with no I/O or external wakeups.
- Other processes were running. Treat the results as relative evidence.
- CPU time per job includes spinning in the dispatch path.
- Context switches include voluntary and involuntary switches. They do not count scheduler sleeps.
- Separate runs of one configuration can differ by 20% or more. Use the full runner for comparisons.
