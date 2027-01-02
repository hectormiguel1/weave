# Scheduler modes

The runtime examples executable contains scheduler microbenchmarks. Each mode uses one scheduler worker. See [Runtime benchmark modes](../../examples/bench/README.md) for units, limits and output details.

Build and run from the repository root with the pinned compiler.

```sh
mkdir -p build
odin run tools/weave-tool -- nasm -- odin build examples/bench -o:speed -out:build/bench
build/bench joins 10000
build/bench parked 10000
build/bench yields 1000000
```

Use [worker scaling](../scaling/README.md) to vary worker count and computation per child.
