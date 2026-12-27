# Collecting typed results

From the repository root, run the optimized benchmark in both modes. Set `WEAVE_ODIN` to the pinned compiler.

```sh
mkdir -p build
scripts/with-nasm.sh "$WEAVE_ODIN" build benchmarks/completion -o:speed -out:build/completion
build/completion
build/completion pending
```

Each row gives child count, method number and elapsed nanoseconds. Method 0 uses one `await_all`, method 1 repeatedly calls `await_any` and swap-removes its winner, and method 2 creates a queue, registers every child, consumes all results and destroys the queue. Every timed pass checks the result sum. Queue results also match the original indices.

One worker launches identity functions before timing starts. In the default mode all results are already complete. In pending mode the timing includes executing the children after the owner's first park. No disk, socket or blocking work runs. A warm-up round is excluded and method order rotates across nine measured rounds.

## Linux amd64 sample

Median microseconds per complete batch on a shared host with the pinned SDK. The two modes were run separately, under different background load. Compare methods within a row.

| Initial state | Children | One await_all | Repeated await_any | Completion queue |
|---|---:|---:|---:|---:|
| Ready | 16 | 2.47 | 10.37 | 1.14 |
| Ready | 64 | 9.67 | 118.19 | 4.77 |
| Ready | 256 | 39.35 | 1,875.07 | 19.33 |
| Ready | 1,024 | 155.67 | 27,678.58 | 81.80 |
| Pending | 16 | 10.87 | 20.76 | 10.24 |
| Pending | 64 | 42.78 | 173.71 | 40.65 |
| Pending | 256 | 175.69 | 3,262.14 | 173.35 |
| Pending | 1,024 | 715.84 | 31,928.72 | 659.96 |

Repeatedly asking for a winner validates the shrinking set on each call. Queue admission validates each child once. Use a single `await_all` when input-ordered results at a barrier are sufficient.

The [raw completion samples](samples.csv) and [paired I/O samples](io-pairs.csv) use nanoseconds. The latter came from [compare.py](../io/compare.py) with 11 alternating pairs, against an earlier revision. The median 4 KiB async whole-file read was 6.73 µs before and 6.80 µs after. Positional reads measured 2.08 µs and 2.30 µs. Pipe round trips measured 69.41 µs and 74.63 µs. These results do not establish a general I/O speedup.

## Group validation and ready results

The [paired group samples](group-validation.csv) compare an earlier implementation with the slot bitmap and ready-result checks. Each cell is the median of 27 batches in microseconds, from three process pairs with nine measured rounds each. The starting build alternated by pair. This used Linux amd64, the pinned compiler, `-o:speed`, and affinity to CPUs 0–3 on a loaded host.

| Initial state, 1,024 children | Before | After |
|---|---:|---:|
| Ready, one await_all | 178.29 | 75.19 |
| Ready, repeated await_any | 31,691.96 | 2,393.28 |
| Ready, completion queue | 95.68 | 94.36 |
| Pending, one await_all | 622.12 | 535.68 |
| Pending, repeated await_any | 27,398.75 | 7,705.75 |
| Pending, completion queue | 568.93 | 579.21 |

Validation uses a 512-byte stack bitmap for slots 0–4095 and a sparse map for higher slots. This run fits entirely in the bitmap. Repeated `await_any` still does quadratic work across a complete drain. Use a completion queue for a large stream of winners.
