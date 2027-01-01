# Scheduler cancellation and join costs

This benchmark starts one worker and submits children from a parent that returns `.IO`. The worker cannot start a child until the parent parks to drain its scope, so each child should be cancelled before entry. The program checks the admission count and parent error, then aborts if any child body ran.

Timing includes submission, cancellation, scope cleanup and the outer join. Runtime startup is outside timing. Build and run from the repository root with the pinned compiler.

```sh
mkdir -p build
odin run tools/weave-tool -- nasm -- odin build benchmarks/scope_drain -o:speed -out:build/weave-drain
build/weave-drain
```

The program prints child count and nanoseconds per batch. See the [Linux sample measurements](../sample/README.md) for medians and reproduction commands.
