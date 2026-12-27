# Random 4 KiB reads from a packed file

Synthetic-only benchmark. It reads warm, random 4 KiB ranges from one deterministic 33 MiB packed file, indexed as 64 virtual entries through `containerfs`. There are no real assets, no application code, and no cache drops. Every variant reads the same offset stream and must reproduce the same full-byte checksum.

## What is measured

- **Fixture**: `packed.bin`, 34,603,008 bytes (33 MiB), generated from a fixed SplitMix64 seed. It is 64 entries of 540,672 bytes at offsets `i * 540672`. Entry `i` has the path `virtual/entry_%02d.bin`. The file is regenerated and read back at the start of every process.
- **Offset stream**: 65,536 operations, each one a 4096-byte read at a random offset inside a random entry, from a fixed seed. The stream is generated once in setup and shared by all variants.
- **Checksum**: every byte of every read is folded into a four-lane multiplicative hash. Each repetition must equal the expected value, which is computed from a heap copy of the file before any timing starts. A mismatch fails the run.
- **Setup versus execution**: fixture generation, reference load, mount, stream generation, runtime start and initial file setup are outside the timed region. The native path benchmark includes each per-request open and close. A warm pass over the full stream runs first and is not reported. Each process then times 7 full passes. The reported value is the median over all timed passes.
- **Processes**: each variant runs in 3 separate processes. The order of variants alternates between passes, so drift affects every variant equally.

## Variants

All runtime variants run with `workers = 1`, `blocking_workers = 1` and `enable_uring = false`, so every positional read uses the blocking pool. The batched variants use batches of 32 reads.

| Variant | Path | Pool trips per 65,536 reads | What it measures |
|---|---|---:|---|
| `copy` | heap copy of the file, no runtime | 0 | Control: copy and verification hash only |
| `copy_mapped` | `containerfs` direct `read_at` on the mapped file, no runtime, no pool | 0 | Control for the mapped path |
| `read_at` | `w.read_at` on one already-open `w.File` | 65,536 | One pool trip per read |
| `blocking_os32` | one `w.blocking` job per 32 reads, each a loop of `os.read_at` on one handle | 2,048 | Batched positional OS reads, same batch size |
| `file_pool_per_op` | `w.read_file_at(path, dst, offset, fs)` with the mapped FS | 65,536 | The mapped read through the public one-read API |
| `blocking_fs32` | one `w.blocking` job per 32 reads, each a loop of `fs.read_at(fs.data, path, dst, offset)` | 2,048 | Positional loop control for the batch, mapped FS, my own loop |
| `read_files_at32` | `w.read_files_at(requests[32], results[32], fs)` | 2,048 | The public batch API for the mapped FS |
| `native_at32` | `w.read_files_at` with a zero FS and absolute offsets | 2,048 | One open, read and close per request on the same worker per batch |

`blocking_fs32` and `read_files_at32` do the same positional work. The difference is the public API's dispatch, which checks cancellation and the deadline between requests on the worker.

## Original seven variants

The [follow-up measurements](../../docs/BENCHMARKS.md#scheduler-and-native-range-reads) include the new native variant.

Machine: Intel Core Ultra 9 386H, 16 logical CPUs, Linux 7.3.9-1-cachyos. Compiler: `dev-2026-12-nightly:709b1cf`, built with `-o:speed`. Run `20261226-201209`, raw data in `.tools/perf/random_io/raw-20261226-201209.tsv`, summary in `.tools/perf/random_io/summary-latest.md`.

Load average ranged from 33 to 41 on a shared 16-CPU host. The spreads are large, especially for the pool-bound variants. Read the ratios as indicative. Do not read them as absolute speeds.

| Variant | Samples | Median ms per 65,536-read pass | Median ns per read | MiB/s | vs `copy` | min ms | max ms |
|---|---:|---:|---:|---:|---:|---:|---:|
| `copy` | 21 | 56.167 | 857 | 4558 | 1.00x | 52.883 | 71.949 |
| `copy_mapped` | 21 | 57.998 | 885 | 4414 | 1.03x | 49.565 | 85.095 |
| `read_at` | 21 | 558.357 | 8520 | 458 | 9.94x | 394.690 | 2545.245 |
| `blocking_os32` | 21 | 113.034 | 1725 | 2265 | 2.01x | 90.281 | 458.928 |
| `file_pool_per_op` | 21 | 957.425 | 14609 | 267 | 17.05x | 398.433 | 3761.595 |
| `blocking_fs32` | 21 | 128.944 | 1968 | 1985 | 2.30x | 63.274 | 389.473 |
| `read_files_at32` | 21 | 161.541 | 2465 | 1585 | 2.88x | 88.676 | 393.364 |

Per-process medians (ms per pass):

| Variant | pass 0 | pass 1 | pass 2 |
|---|---:|---:|---:|
| `copy` | 57.289 | 54.678 | 56.167 |
| `copy_mapped` | 64.855 | 57.998 | 50.343 |
| `read_at` | 962.591 | 567.780 | 451.121 |
| `blocking_os32` | 113.034 | 298.320 | 95.529 |
| `file_pool_per_op` | 821.676 | 1272.066 | 907.346 |
| `blocking_fs32` | 184.633 | 78.716 | 133.632 |
| `read_files_at32` | 208.927 | 156.439 | 138.637 |

Checksums: every timed pass of every variant matched the expected value `20298afcf9932f44`.

### Reading the numbers

- **Control cost.** The `copy` control costs about 0.86 µs per read. That includes the verification hash over all 4096 bytes, which every variant also pays. Subtract it from the other numbers to estimate the runtime's own cost.
- **Mapped vs heap.** `copy_mapped` matches `copy` within noise (1.03x). The container's direct read path costs about as much as a heap copy.
- **Per-read pool trip.** `file_pool_per_op` and `read_at` pay one blocking-pool trip per read. Both are about 9 to 17 times the control.
- **Batching.** Batching 32 reads per pool trip brings the mapped path from 17x (`file_pool_per_op`) to 2.3x (`blocking_fs32`) and 2.9x (`read_files_at32`).
- **Public batch API.** `read_files_at32` is about 25 percent slower than the hand-written loop, `blocking_fs32`. The library's worker loop checks cancellation and the deadline before each request, and this run does not isolate that cost.
- **Raw OS batch.** `blocking_os32` is the fastest runtime variant here. It calls the OS directly and skips the mapped FS dispatch. It is not an FS-equivalent measurement.

## Reproduce

Run from the Weave repository root. The runner needs the pinned compiler. It sets the NASM path itself through `scripts/with-nasm.sh`.

```sh
export ODIN="${WEAVE_ODIN:-$(command -v odin)}"
python3 -I benchmarks/random_io/run.py
```

The runner builds `.tools/perf/random_io/bin/random_io` with `-o:speed`, runs every variant in 3 processes with 7 timed passes each, and writes the raw TSV and the summary. The default process count, pass count and variant list are in the environment overrides below.

Environment overrides:

- `ODIN`: compiler path (default `$HOME/Development/SDK/Odin/odin`)
- `PASSES`: processes per variant (default 3)
- `REPS`: timed passes per process, at least 5 (default 7)
- `OPS`: reads per pass (default 65536)
- `VARIANTS`: comma list (default all seven)
- `SKIP_BUILD=1`: reuse the existing binary

Run one variant by hand after a build:

```sh
scripts/with-nasm.sh "$ODIN" build benchmarks/random_io -o:speed -out:.tools/perf/random_io/bin/random_io
.tools/perf/random_io/bin/random_io -variant:read_files_at32 -ops:65536 -reps:7 -dir:.tools/perf/random_io/data
```

Output: one `SETUP,...` line per process, then one `RESULT,variant=...,rep=...,ns=...,checksum=...,expected=...,status=...` line per timed pass.

## Caveats

- Run on a loaded machine. Repeat the run on a quiet machine before quoting absolute numbers.
- The four-lane hash is part of the execution time for every variant. It is a fixed per-read cost, and it sets the floor that the `copy` control measures.
- The batch size is 32 everywhere. Batch 64 was not measured.
- `blocking_os32` reads the packed file directly through the OS and does not use the entry index, so it is not an FS-equivalent comparison.

## Files

- `main.odin`: fixture, offset stream, variants, checksum, and one process per variant.
- `run.py`: builds the binary, runs the variants in alternating order, verifies checksums and writes the summary.
- Output: `.tools/perf/random_io/` (`bin/`, `data/`, `raw-*.tsv`, `summary-*.md`, `summary-latest.md`).
