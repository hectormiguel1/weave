# Task throughput by worker count

Use `rounds` to vary how much computation each task performs. Start at zero to measure scheduling overhead. Then increase it to find the point where extra workers help.

The benchmark keeps up to 128 futures in flight. It checks results against a serial calculation outside the timer. Each process runs one warm batch and seven timed batches of 20,000 jobs by default.

You'll need Odin, Python 3 and NASM on Linux amd64. The Python driver uses `resource.getrusage`. Setting CPU affinity also requires Linux and `taskset`.

## Run the matrix

The driver compares one, two, four and eight workers with 256 or 4,096 task slots, then increases the work per child for one and four workers. It writes raw batches and summaries to `benchmarks/scaling/out/`.

```sh
export WEAVE_ODIN="$(command -v odin)"
python3 -I benchmarks/scaling/run.py
```

Defaults are `REPS=6`, `SAMPLES=7`, `JOBS=20000`, `AFFINITY` unset, and `OUT_DIR=benchmarks/scaling/out`. Set `AFFINITY=0-7` to run each process under `taskset -c 0-7`. Set `OUT_DIR` to write results elsewhere. `SKIP_BUILD=1` reuses `out/bin/scaling-current`.

## Run one configuration

```sh
ODIN="${WEAVE_ODIN:-$(command -v odin)}"
mkdir -p benchmarks/scaling/out/bin
"$ODIN" build benchmarks/scaling -out:benchmarks/scaling/out/bin/scaling-direct -o:speed
benchmarks/scaling/out/bin/scaling-direct -variant:direct -workers:4 -max-tasks:256 \
    -jobs:20000 -window:128 -rounds:0 -samples:7
```

The executable accepts `-workers` (1..64), `-max-tasks` (2..2^20), `-jobs` (1..2^24), `-window` (1..128 and at most half of `max_tasks`), `-rounds` (0..2^20) and `-samples` (1..31). `-variant` labels output and defaults to `unset`. It prints one `BATCH,...` row per batch and a `SUMMARY,...` row with the median. Exit 0 means success, 1 means a runtime error or checksum mismatch, and 2 means invalid arguments.
