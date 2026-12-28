# Scheduler cancellation and join costs

The cancellation benchmark starts one worker and submits a batch of children from a parent that returns `.IO`. The worker cannot start any child until the parent parks to drain its scope. Every child must be cancelled before entry. The program checks the admission count and parent error, and aborts if any child body runs. Timing includes submission, cancellation, scope cleanup and the outer join. It excludes runtime startup.

## Reproduce

From the repository root with the pinned compiler on PATH, run the following. To compare two revisions, run it in each with identical benchmark sources.

```sh
mkdir -p build
scripts/with-nasm.sh odin build benchmarks/scope_drain -o:speed -out:build/weave-drain
scripts/with-nasm.sh odin build benchmarks/scaling -o:speed -out:build/weave-scaling
taskset -c 4 build/weave-drain
for workers in 1 4; do
    for window in 1 128; do
        taskset -c 4-7 build/weave-scaling -workers:$workers -window:$window -jobs:12000 -samples:5
    done
done
```

The first program prints child count and nanoseconds per batch. The [scaling benchmark](../scaling/main.odin) verifies checksums for tiny successful jobs. A window of one immediately awaits each task. A window of 128 keeps up to 128 in flight and awaits the oldest first.

[Linux sample and raw measurements](../sample/README.md)
