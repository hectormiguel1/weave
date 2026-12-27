# I/O latency

Run from the Weave root with the pinned Odin compiler and NASM.

```sh
scripts/with-nasm.sh odin build benchmarks/io -o:speed -out:/tmp/weave-io
/tmp/weave-io
```

Each result is elapsed nanoseconds per operation. The program creates a 4 KiB file, starts one scheduler worker and two blocking workers, warms each path, then checks return codes, lengths and sample bytes in the timed loops. Each file case and numeric endpoint case runs 3,000 times. The pipe case runs 250 one-byte round trips through a pair of streams and a second task. Startup, fixture creation, connection setup and teardown are outside timing. Whole-file timings include freeing the returned bytes. Each async read is joined before starting the next.

To compare two trees, build this same benchmark against both and supply the executable paths. The runner alternates launch order and prints the median of each build and the ratio of the two medians. It fails on missing rows or a failed or stalled process.

```sh
python3 -I benchmarks/io/compare.py /tmp/weave-io-before /tmp/weave-io --pairs 12 > /tmp/weave-io.csv
```

## Linux amd64 sample

Twelve paired runs on a shared host, using Odin dev-2026-12-nightly:709b1cf and the default pool backend. The baseline predates the scheduler, pool, reactor and file changes in the initial I/O experiment. Each row is the median of 12 process means. [Raw measurements](linux-amd64.csv) include all pairs.

| Operation | Before µs | After µs |
| --- | ---: | ---: |
| Open, read 4 KiB, close | 14.29 | 6.73 |
| Whole file through a future | 17.77 | 5.48 |
| Positional read on an open handle | 6.28 | 1.84 |
| Parse numeric IPv4 address and port | 15.91 | 0.081 |
| Pipe round trip | 1075.01 | 14.02 |

Host load, scheduler wakeups and CPU frequency varied across processes. The two whole-file measurements are separate loops. Their relative ranking can change with load. This measures warm-cache handoff latency. It cannot predict cold disk throughput, real DNS latency, remote network performance or the latency of an arbitrary blocking callback. Numeric IP parsing stays local. Pipe waits previously used a millisecond timer. Short waits now trade some CPU time for latency on multicore hosts. Build with `-define:WEAVE_IDLE_SPIN=false` to disable that tradeoff.

## Local pipe retry and pool wakeups

The [21 alternating process pairs](local-retry.csv) compare the immediately preceding runtime with this round on Linux amd64, using the pinned compiler, `-o:speed` and affinity to CPUs 0–3. For each pair, divide the baseline time by the updated time, then take the median across pairs. This limits the influence of changes in host load between pairs.

| Operation | Before µs | After µs | Median paired speedup | Faster pairs |
|---|---:|---:|---:|---:|
| Pipe round trip | 9.69 | 3.28 | 2.93× | 21/21 |
| Open-handle read | 1.29 | 1.13 | 1.14× | 15/21 |
| Whole file | 4.44 | 3.31 | 1.33× | 21/21 |
| Async whole file | 4.37 | 3.68 | 1.20× | 21/21 |
| Numeric endpoint | 0.068 | 0.069 | 0.99× | 7/21 |

The time columns are separate medians of process means. Their ratio can differ from the median paired speedup. The single-worker pipe can now hand control to the echo task before involving the reactor. A second miss takes the normal wait path. An external writer may still require reactor registration. The host was shared and under variable load. An earlier run at higher load showed little consistent improvement for files. Numeric endpoint parsing does not exercise the changed pool or pipe code.

The [four-worker check](four-workers.csv) used the same comparison with `workers=4`, 1,000 timed round trips per process, 100 iterations of the other operations, and unrestricted CPU affinity. A preliminary trial of local retry on multiple workers showed a possible slowdown. The final implementation goes straight to the reactor with multiple workers. Four-worker pipe latency was roughly unchanged at 1.02× median paired speedup, with 12 of 21 pairs faster. No general multiworker throughput gain is implied.
