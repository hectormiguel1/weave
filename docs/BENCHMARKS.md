# Weave benchmarks

For an example of how to read the results, see the [file read and cancellation measurements](https://github.com/hectormiguel1/weave/blob/main/benchmarks/sample/README.md) with the raw data. To measure your own machine, use the [pinned Odin SDK](https://github.com/hectormiguel1/weave/blob/main/odin-version.txt) and build with `-o:speed` from the repository root.

| Workload | What varies |
| --- | --- |
| [File reads](https://github.com/hectormiguel1/weave/blob/main/benchmarks/io/README.md) | Reusing an open handle versus opening and closing a file per read |
| [Random reads](https://github.com/hectormiguel1/weave/blob/main/benchmarks/random_io/README.md) | Single reads and batches of 32 over the same packed file |
| [Entry lookup](https://github.com/hectormiguel1/weave/blob/main/benchmarks/lookup/README.md) | Exact paths, normalized paths and misses at different index sizes |
| [Collecting results](https://github.com/hectormiguel1/weave/blob/main/benchmarks/completion/README.md) | `await_all`, repeated `await_any` and a completion queue |
| [Cancellation](https://github.com/hectormiguel1/weave/blob/main/benchmarks/scope_drain/README.md) | Number of children waiting to start when their parent fails |
| [Worker scaling](https://github.com/hectormiguel1/weave/blob/main/benchmarks/scaling/README.md) | Worker count, task capacity and computation per job |
| [Scheduling](https://github.com/hectormiguel1/weave/blob/main/benchmarks/scheduler/README.md) and [timers](https://github.com/hectormiguel1/weave/blob/main/examples/bench/README.md) | Yields, joins, parked tasks and sleep overshoot |
| [Virtual filesystems](https://github.com/hectormiguel1/weave/blob/main/benchmarks/vfs/README.md) and [mapped ranges](https://github.com/hectormiguel1/weave/blob/main/benchmarks/views/README.md) | Related operations in Weave and the external `ff13-studio` SDK |

## Reading measurements

A future followed immediately by a join measures latency. To measure throughput, keep a window of requests in flight. Record the window size, scheduler and blocking worker counts, data size and cache state with the result.

A mapped view can return a slice without reading most of its pages. Checking two bytes measures access overhead. Hashing the full slice also measures memory bandwidth and hashing, so keep those results distinct.

For comparisons, use the same compiler, build flags and workload on both revisions. Choose CPUs available to the process when using `taskset`, repeat runs in fresh processes, and keep raw output to compare run-to-run variation with per-operation variation.

Only the last two comparisons require an `ff13-studio` checkout beside Weave.
