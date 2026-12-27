# Mapped entry lookup

How much does case and slash normalization cost when many entries share a long path prefix?
The hit cases time a successful `try_view`, a pointer check and `release_view`. It compares exact keys with archive queries that have a leading separator, backslashes and mixed ASCII case. Each query must point at its own byte in the mapped file. The miss case changes the first directory from `SHARED` to `ABSENT` and checks for `.Invalid`. The benchmark does not read the payload.

Build from the repository root with the pinned Odin compiler.

```sh
scripts/with-nasm.sh odin build benchmarks/lookup -o:speed -out:/tmp/weave-lookup
/tmp/weave-lookup
```

Each line gives the mode, number of entries and nanoseconds per lookup. Each case warms up for 100,000 queries, then records three more passes of 100,000 each. A fixed seed generates the same index sequence for each pass. Mounting and building strings happen outside the timer.

## Linux amd64 sample

The baseline revision folded each archive query again at every binary search step. The revision checks the first byte against the range of the index, then folds queries up to 256 bytes once on the stack and compares canonical keys. Longer paths retain the streaming comparison. Both edited and immutable indexes use the same search.

| Entries | Case | Before (ns) | After (ns) |
| ---: | --- | ---: | ---: |
| 2 | Archive hit | 81.89 | 51.50 |
| 128 | Archive hit | 257.13 | 91.20 |
| 16,384 | Archive hit | 603.78 | 296.94 |
| 2 | Archive miss | 25.76 | 26.75 |
| 128 | Archive miss | 47.43 | 26.80 |
| 16,384 | Archive miss | 106.40 | 26.06 |
| 2 | Exact hit | 34.59 | 33.16 |
| 128 | Exact hit | 87.00 | 82.37 |
| 16,384 | Exact hit | 289.37 | 291.93 |

The [paired results](linux-amd64.csv) record the median of three passes per process. The table gives the median of nine such results per build, alternating launch order with CPU affinity set to one logical CPU. Both builds used Odin `dev-2026-12-nightly:709b1cf` and the same benchmark. Archive hits improved in every pair for all three sizes. Two-entry misses took 0.99 ns longer. Exact mode was mixed. The 16,384-entry exact median rose 0.9%.

The host was shared and CPU frequency varied. This measures hot lookups on an unedited index. The miss case falls outside the index’s first-byte range. Misses inside that range still pay to fold the query. Results do not predict cold disk access, decompression or long-path behavior.

## I/O checks for the same change

The [I/O benchmark](../io/README.md) checked whether sharing async job cleanup, part of the same change, affected general I/O latency. An initial 15 pairs on CPUs 0–3 had high variance. Whole-file reads went from 4.92 to 8.31 µs, while the async variant went from 5.04 to 4.14 µs. Repeating with 60 pairs on CPUs 4–7 gave 4.42 to 4.39 µs for whole files and 4.61 to 4.58 µs for async reads. Positional reads went from 1.02 to 1.05 µs. The evidence supports a speedup for archive lookup only.
