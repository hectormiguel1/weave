# I/O latency

Run from the repository root with the pinned Odin compiler and NASM.

```sh
mkdir -p build
scripts/with-nasm.sh odin build benchmarks/io -o:speed -out:build/weave-io
build/weave-io
```

Each result is elapsed nanoseconds per operation. The program creates a 4 KiB file, starts one scheduler worker and two blocking workers, warms each path, then checks return codes, lengths and sample bytes in the timed loops. Each file case and numeric endpoint case runs 3,000 times. The pipe case runs 250 one-byte round trips through a pair of streams and a second task. Startup, fixture creation, connection setup and teardown are outside timing. Whole-file timings include freeing the returned bytes. Each async read is joined before starting the next.

To compare two trees, build this same benchmark from each tree. Put the earlier build at `build/weave-io-before` and the current one at `build/weave-io`. The runner alternates launch order. It writes one row per measured operation to stdout and prints the median of each build and the ratio of the two medians to stderr. It fails on missing rows or a process that fails or runs longer than 45 seconds.

```sh
python3 -I benchmarks/io/compare.py build/weave-io-before build/weave-io --pairs 12 > build/weave-io.csv
```

[Linux sample and raw measurements](../sample/README.md)
