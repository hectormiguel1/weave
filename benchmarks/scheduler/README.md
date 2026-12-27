# Scheduler slot and wakeup benchmark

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


Use [worker scaling](../scaling/README.md) to vary the worker count and amount of computation per child.
