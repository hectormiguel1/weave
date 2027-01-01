# File I/O latency

This benchmark compares warm 4 KiB reads from an open file, opening and closing the file for each read, and the same whole-file read through a future. It also measures numeric endpoint parsing and one-byte pipe round trips.

Build from the repository root with the pinned Odin compiler and NASM.

```sh
mkdir -p build
odin run tools/weave-tool -- nasm -- odin build benchmarks/io -o:speed -out:build/weave-io
build/weave-io
```

The program creates a 4 KiB file, starts one scheduler worker and two blocking workers, then warms each path. File and endpoint cases run 3,000 times. The pipe case runs 250 one-byte round trips through two streams and a second task. Startup, fixture creation, connection setup and teardown are outside timing. Whole-file timings include freeing returned bytes. Each async read is joined before the next, so these timings measure latency rather than throughput with requests in flight.

To compare two builds, create `build/weave-io-before` and `build/weave-io` from the respective trees. The runner alternates launch order and prints one row per operation to stdout, with median and ratio summaries on stderr.

```sh
odin run tools/weave-tool -- bench-io build/weave-io-before build/weave-io --pairs 12 > build/weave-io.csv
```

See [Linux sample measurements](../sample/README.md) for process medians and raw results.
