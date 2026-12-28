# Linux amd64 sample

[Weave](../../README.md) · [I/O source](../io/main.odin) · [Cancellation source](../scope_drain/main.odin)

These measurements use [Weave fcfbf88](https://github.com/hectormiguel1/weave/tree/fcfbf88ba906515ce8c40790ed01ed010292633e) on a shared Intel Core Ultra 9 386H running Linux amd64. Both binaries used the [pinned Odin SDK](../../odin-version.txt) with `-o:speed`. Timing excludes runtime startup. The raw files contain one summary per process and workload. They do not contain the latency of each operation.

## Warm file reads

![Elapsed microseconds per 4 KiB read](../../docs/assets/reads.svg)

| Operation | Median of 51 process means |
| --- | ---: |
| Read at an offset on an open file | 1.03 µs |
| Open, read and close | 3.28 µs |
| Open, read and close through a future | 3.27 µs |

Each process uses one scheduler worker and two blocking workers. The file is in the OS cache. Each loop warms up for 64 calls and times 3,000 operations. Whole-file calls include releasing their result. Each future is joined before the next launch. The difference between the two whole-file medians is small compared with run-to-run variation. This test does not measure throughput with multiple requests in flight.

[Per-process times in nanoseconds](reads.csv) · [Other I/O workloads](../io/README.md)

## Cancellation before dispatch

![Microseconds per group including admission, cancellation and the final join](../../docs/assets/drain.svg)

| Children | Median of 13 process medians |
| ---: | ---: |
| 64 | 13.22 µs |
| 512 | 103.22 µs |
| 2,048 | 423.70 µs |

One scheduler worker admits each group. The parent returns an error before any child runs. A child that starts would fail the benchmark. Timing includes creating the parent, admitting the children, cancelling them, draining the scope and joining the parent. Each process discards its first sample at each size and reports five more. The chart takes the median of each set of five, then the median across processes.

[Group times in nanoseconds](drain.csv)

## Repeat the measurements

Run from the repository root with the pinned compiler on `PATH`. The published samples used CPU affinity to four logical CPUs for I/O and one for cancellation. Choose available CPUs on your host or run without affinity. CPU availability, power management, kernel version and contention all affect the result.

```sh
mkdir -p build
scripts/with-nasm.sh odin build benchmarks/io -o:speed -out:build/io
scripts/with-nasm.sh odin build benchmarks/scope_drain -o:speed -out:build/drain
for i in $(seq 51); do taskset -c 0-3 ./build/io; done > build/io.txt
for i in $(seq 13); do taskset -c 0 ./build/drain; done > build/drain.txt
```

The I/O binary also measures numeric endpoint parsing and pipe round trips. Use the rows named `read_at`, `whole` and `async_whole` to compare with the chart. Both programs print nanoseconds. Divide by 1,000 for microseconds.
