# Scheduler slot and wakeup benchmark

These results compare the scheduler before and after adding a slot free list, child lists and conditional wakeups. Both builds used the same pinned Odin compiler. The baseline source is not included in the repository, so only the later side can be run again.

## Design under test

`Runtime.free_head` points to an intrusive free list of task slots. Submission pops its head in constant time. Slot release, detached auto-reap, and failed explicit-scope admission return a slot to the list. Initialization links slots in reverse order so the first allocation remains slot 2, matching the former lowest-free-slot behavior.

Each task record also has a doubly linked list of its direct children. Submission links a child. Release and detached auto-reap unlink it. `task_scope_drain` visits the owner's child list rather than rescanning every task slot for each child. Subtree cancellation walks only linked descendants, and child unlink is constant time. Scope-engine child records remain authoritative for explicit-scope outcomes and generation checks.

Worker threads track whether they are asleep in the scheduler condition variable. Queue publication wakes workers only when a relevant worker is asleep, and timer insertion wakes sleepers only when it advances the earliest deadline. Shutdown and startup broadcasts remain explicit.

## Run the benchmark

Run from the repository root with the pinned compiler on `PATH`. The modes come from [`examples/bench`](../../examples/bench/README.md) and each uses one scheduler worker.

```sh
mkdir -p build
scripts/with-nasm.sh odin build examples/bench -o:speed -out:build/bench
build/bench joins 10000
build/bench parked 10000
build/bench yields 1000000
```

`joins` submits, joins and releases 10,000 tasks. `parked` holds 10,000 children in channel receive at once. `yields` times one million yield calls.

## Measurements

The table lists elapsed nanoseconds from three alternating rounds.

| Mode | Count | Baseline runs | Changed runs |
|---|---:|---:|---:|
| joins | 10,000 | 444,245,272 / 389,275,723 / 337,807,409 | 16,342,806 / 14,164,097 / 12,827,135 |
| parked | 10,000 | 797,267,252 / 690,934,393 / 436,745,026 | 214,882,396 / 194,290,588 / 149,005,728 |
| yields | 1,000,000 | 493,782,386 / 479,171,386 / 484,775,081 | 372,351,159 / 330,579,305 / 310,073,311 |

The host was shared with other test and build processes, and the wide spread for `parked` shows that contention affected absolute times. All three modes were faster in every changed run.
