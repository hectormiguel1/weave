# I/O latency

Run from the repository root with the pinned Odin compiler and NASM.

```sh
scripts/with-nasm.sh odin build benchmarks/io -o:speed -out:/tmp/weave-io
/tmp/weave-io
```

Each result is elapsed nanoseconds per operation. The program creates a 4 KiB file, starts one scheduler worker and two blocking workers, warms each path, then checks return codes, lengths and sample bytes in the timed loops. Each file case and numeric endpoint case runs 3,000 times. The pipe case runs 250 one-byte round trips through a pair of streams and a second task. Startup, fixture creation, connection setup and teardown are outside timing. Whole-file timings include freeing the returned bytes. Each async read is joined before starting the next.

To compare two trees, build this same benchmark against both and supply the executable paths. The runner alternates launch order and prints the median of each build and the ratio of the two medians. It fails on missing rows or a failed or stalled process.

```sh
python3 -I benchmarks/io/compare.py /tmp/weave-io-before /tmp/weave-io --pairs 12 > /tmp/weave-io.csv
```


[Linux sample and raw measurements](../sample/README.md)
