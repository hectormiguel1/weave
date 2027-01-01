# Collecting typed results

This benchmark compares `await_all`, repeated `await_any` and a completion queue for batches of typed child results. It runs each method on one worker with either all children ready before timing or children pending until the owner first parks. Each timed pass checks the result sum, and queue results also check their original indices. A warm-up pass is excluded and method order rotates over nine measured rounds.

Build and run both states from the repository root with the pinned compiler.

```sh
mkdir -p build
odin run tools/weave-tool -- nasm -- odin build benchmarks/completion -o:speed -out:build/completion
build/completion
build/completion pending
```

Each output row gives the child count, method number and elapsed nanoseconds. Method 0 calls `await_all` once, method 1 repeatedly calls `await_any` and swap-removes each winner, and method 2 registers every child with a queue and consumes all results. Ready mode launches identity functions before timing. Pending mode includes running the children after the owner's first park. Neither mode performs disk, socket or blocking work.

## Linux amd64 sample

Median microseconds per batch across nine timed rounds on [Weave fcfbf88](https://github.com/hectormiguel1/weave/tree/fcfbf88ba906515ce8c40790ed01ed010292633e), using the pinned SDK. Ready and pending modes ran in separate processes. Each row compares the three methods on the same workload.

| Initial state | Children | One `await_all` | Repeated `await_any` | Completion queue |
|---|---:|---:|---:|---:|
| Ready | 16 | 0.92 | 2.23 | 1.22 |
| Ready | 64 | 3.97 | 19.66 | 4.88 |
| Ready | 256 | 15.48 | 242.06 | 19.67 |
| Ready | 1024 | 64.78 | 3,746.94 | 77.22 |
| Pending | 16 | 6.22 | 7.47 | 6.59 |
| Pending | 64 | 24.43 | 44.37 | 26.13 |
| Pending | 256 | 97.10 | 424.58 | 101.81 |
| Pending | 1024 | 394.72 | 6,318.20 | 407.33 |

Repeated winner selection validates the shrinking set on each call. The queue validates each child once. Choose `await_all` when all results are needed in input order. [Raw samples in nanoseconds](samples.csv)
