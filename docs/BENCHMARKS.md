# Benchmarking Weave

Choose a workload that matches the question you need to answer. The [Linux sample](../benchmarks/sample/README.md) includes the file-read and cancellation measurements, raw data and commands. Use the [pinned compiler](../odin-version.txt) and an optimized build.

| Question | Benchmark | What the timer includes |
| --- | --- | --- |
| Should I keep this file open? | [File I/O](../benchmarks/io/README.md) | Warm 4 KiB reads, with and without a fresh open and close |
| What does a scope cost to cancel? | [Scope drain](../benchmarks/scope_drain/README.md) | Admission, cancellation and joining children before first dispatch |
| How should I collect many results? | [Completions](../benchmarks/completion/README.md) | A barrier, repeated winner selection or a completion queue |
| Does batching help these offsets? | [Random reads](../benchmarks/random_io/README.md) | Seeded 4 KiB transfers and verification of every byte |
| How much does path normalization cost? | [Entry lookup](../benchmarks/lookup/README.md) | Hit or miss, lease acquisition and release on a hit |
| How much work belongs in one task? | [Worker scaling](../benchmarks/scaling/README.md) | Submission, computation and collection at different worker counts |
| What does the scheduler spend on a switch? | [Scheduler](../benchmarks/scheduler/README.md) | Yields, joins or parking many children |
| How late can a timer fire? | [Runtime examples](../examples/bench/README.md) | Sleep overshoot and process resource checks |

## Reading a result

A single future followed immediately by a join measures latency. Use a window of outstanding requests to measure throughput. Report the window size, scheduler and pool worker counts, data size and cache state alongside the timing.

A warm mapped view can expose a slice without touching most of its pages. A benchmark that checks two bytes measures access overhead. A benchmark that hashes the whole slice also pays for memory bandwidth and the hash. Keep those results separate.

For Linux tests that use `taskset`, choose CPUs available to your process. Run on a quiet machine and repeat each workload in a fresh process. Keep the raw output so you can distinguish variation between runs from the distribution of individual operation times.

## Optional external SDK

The [VFS comparison](../benchmarks/vfs/README.md) and [mapped view comparison](../benchmarks/views/README.md) require a separate `ff13-studio` SDK checkout. All other benchmarks above run with Weave and its ordinary build tools.
