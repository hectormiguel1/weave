# Scheduler cancellation and join costs

The cancellation benchmark starts one worker and submits a batch of children from a parent that returns `.IO`. The worker cannot start any child until the parent parks to drain its scope. Every child must be cancelled before entry. The program checks the admission count and parent error, and aborts if any child body runs. Timing includes submission, cancellation, scope cleanup and the outer join. It excludes runtime startup.

The baseline implicit scope walked the remaining subtree on every unobserved error, including each sibling's cancellation. The later revision records the cause and triggers one cancellation pass. Explicit scopes keep their own result policies and use the same list of live children for cleanup.

## Reproduce

From the repository root with the pinned compiler on PATH, run the following. To compare two revisions, run it in each with identical benchmark sources.

```sh
scripts/with-nasm.sh odin build benchmarks/scope_drain -o:speed -out:/tmp/weave-drain
scripts/with-nasm.sh odin build benchmarks/scaling -o:speed -out:/tmp/weave-scaling
taskset -c 4 /tmp/weave-drain
for workers in 1 4; do
    for window in 1 128; do
        taskset -c 4-7 /tmp/weave-scaling -workers:$workers -window:$window -jobs:12000 -samples:5
    done
done
```

The first program prints child count and nanoseconds per batch. The [scaling benchmark](../scaling/main.odin) verifies checksums for tiny successful jobs. A window of one immediately awaits each task. A window of 128 keeps up to 128 in flight and awaits the oldest first.

## Linux amd64 sample

Each row compares the baseline scheduler with the revised one on the same shared machine, using Odin `dev-2026-12-nightly:709b1cf`. The programs ran 13 times per build in alternating order. Each process discarded one warmup, then reported the median of five samples. The tables give the median across processes. Raw process medians are in [drain.csv](drain.csv) and [scaling.csv](scaling.csv).

| Cancelled children | Before, µs per batch | After, µs per batch |
| ---: | ---: | ---: |
| 64 | 34.14 | 17.71 |
| 512 | 1,305.00 | 139.74 |
| 2,048 | 14,257.44 | 564.93 |

| Workers | Window | Before, ns per job | After, ns per job |
| ---: | ---: | ---: | ---: |
| 1 | 1 | 442.5 | 341.8 |
| 1 | 128 | 449.9 | 354.0 |
| 4 | 1 | 1,106.0 | 740.4 |
| 4 | 128 | 767.7 | 764.3 |

All 13 pairs improved at each cancellation size. Four workers with 128 jobs in flight showed little change. CPU frequency and other workloads varied during these runs. These figures do not measure cancellation latency for already running jobs, file I/O or network traffic.
