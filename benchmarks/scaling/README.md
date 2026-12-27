# Warm typed async fanout scaling

Synthetic benchmark of the scheduler's spawn/join path. It measures how warm,
typed `w.async` / `w.await` fanout scales across worker counts and `max_tasks`
sizes. There is no I/O, no sockets, and no application code.

## Files

- `main.odin` is the benchmark. Each process runs one configuration.
- `run.py` is the runner. It measures the current tree.
- `out/` holds generated output and is gitignored.

## Requirements

- An Odin compiler. Set `WEAVE_ODIN` to the path of the compiler executable.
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
export WEAVE_ODIN="$(command -v odin)"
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
`WEAVE_ODIN` (`$(command -v odin)`).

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
ODIN="${WEAVE_ODIN:-$(command -v odin)}"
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
