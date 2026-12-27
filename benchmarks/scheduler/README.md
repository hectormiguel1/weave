# Scheduler slot and wakeup benchmark

This note records the scheduler optimization measured on 2026-12-26. The comparison uses the project snapshot captured before the scheduler edits in `.tools/perf/before/` and the working tree after them. Both were built with the same pinned Odin compiler and the project NASM path.

## What changed

`Runtime.free_head` points to an intrusive free list of task slots. Submission pops its head in constant time. Slot release, detached auto-reap, and failed explicit-scope admission return a slot to the list. Initialization links slots in reverse order so the first allocation remains slot 2, matching the former lowest-free-slot behavior.

Each task record also has a doubly linked list of its direct children. Submission links a child; release and detached auto-reap unlink it. `task_scope_drain` visits the owner's child list rather than rescanning every task slot for each child. Subtree cancellation walks only linked descendants, and child unlink is constant time. Scope-engine child records remain authoritative for explicit-scope outcomes and generation checks.

Worker threads now track whether they are asleep in the scheduler condition variable. Queue publication wakes workers only when a relevant worker is asleep, and timer insertion wakes sleepers only when it advances the earliest deadline. Shutdown and startup broadcasts remain explicit.

## Commands

Run from the repository root. The snapshot is already expanded under `.tools/perf/before/`.

```sh
export PATH="$PWD/.tools/bin:$PATH"
ODIN="${WEAVE_ODIN:-$(command -v odin)}"

"$ODIN" build .tools/perf/before/examples/bench -o:speed -out:.tools/perf/bench-before
"$ODIN" build examples/bench -o:speed -out:.tools/perf/bench-after

for round in 1 2 3; do
  echo "ROUND $round baseline"
  timeout 60s .tools/perf/bench-before joins 10000
  timeout 60s .tools/perf/bench-before parked 10000
  timeout 60s .tools/perf/bench-before yields 1000000
  echo "ROUND $round changed"
  timeout 60s .tools/perf/bench-after joins 10000
  timeout 60s .tools/perf/bench-after parked 10000
  timeout 60s .tools/perf/bench-after yields 1000000
done

"$ODIN" check . -no-entry-point
"$ODIN" test . -debug -out:.tools/perf/scheduler-full-debug
"$ODIN" test . -o:speed -out:.tools/perf/scheduler-full-speed
```

For comparison, alternate baseline and changed runs three times for each mode. The `joins` benchmark measures repeated submit/join/release at 10,000 tasks. `parked` holds 10,000 children in channel receive concurrently. `yields` measures one million yield calls. Each benchmark uses one scheduler worker.

## Measurements

Elapsed nanoseconds from three alternating baseline/changed rounds:

| Mode | Count | Baseline runs | Changed runs |
|---|---:|---:|---:|
| joins | 10,000 | 444,245,272; 389,275,723; 337,807,409 | 16,342,806; 14,164,097; 12,827,135 |
| parked | 10,000 | 797,267,252; 690,934,393; 436,745,026 | 214,882,396; 194,290,588; 149,005,728 |
| yields | 1,000,000 | 493,782,386; 479,171,386; 484,775,081 | 372,351,159; 330,579,305; 310,073,311 |

The host was shared with other test and build processes during the runs; the broad spread, especially for `parked`, shows that contention affected absolute times. All three modes were faster in every recorded changed run. The original standalone pre-edit benchmark reported 200,674,908 ns for joins and 369,901,994 ns for parked, which also shows the scale of host variation.

The added regressions run with one child slot (`max_tasks = 3`). They verify capacity rejection, slot reuse with a new generation, and 64 detached launches through automatic reaping. Validation completed with `odin check`, full debug and speed test suites (206 tests each), and three additional full debug runs (206 tests each).
