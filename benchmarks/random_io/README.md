# Random 4 KiB reads from a packed file

Synthetic-only benchmark. It reads warm, random 4 KiB ranges from one deterministic 33 MiB packed file, indexed as 64 virtual entries through [`containerfs`](../../containerfs). The benchmark uses no application assets and does not drop caches. Every variant reads the same offset stream and must reproduce the same full-byte checksum.

## What is measured

- **Fixture.** `packed.bin`, 34,603,008 bytes (33 MiB), generated from a fixed SplitMix64 seed. It is 64 entries of 540,672 bytes at offsets `i * 540672`. Entry `i` has the path `virtual/entry_%02d.bin`. The file is regenerated and read back at the start of every process.
- **Offset stream.** 65,536 operations, each one a 4096-byte read at a random offset inside a random entry, from a fixed seed. The stream is generated once in setup and shared by all variants.
- **Checksum.** Every byte of every read is folded into a four-lane multiplicative hash. Each repetition must equal the expected value, which is computed from a heap copy of the file before any timing starts. A mismatch fails the run.
- **Setup versus execution.** Fixture generation, reference load, mount, stream generation, runtime start and initial file setup are outside the timed region. The native path benchmark includes each per-request open and close. A warm pass over the full stream runs first and is not reported. Each process then times 7 full passes. The reported value is the median over all timed passes.
- **Processes.** Each variant runs in 3 separate processes. The order of variants alternates between passes, so drift affects every variant equally.

## Variants

All runtime variants run with `workers = 1`, `blocking_workers = 1` and `enable_uring = false`, so every positional read uses the blocking pool. The batched variants use batches of 32 reads.

| Variant | Path | Pool trips per 65,536 reads | What it measures |
|---|---|---:|---|
| `copy` | heap copy of the file, no runtime | 0 | Copy and verification hash control |
| `copy_mapped` | `containerfs` direct `read_at` on the mapped file, no runtime, no pool | 0 | Control for the mapped path |
| `read_at` | `w.read_at` on one already-open `w.File` | 65,536 | One pool trip per read |
| `blocking_os32` | one `w.blocking` job per 32 reads, each a loop of `os.read_at` on one handle | 2,048 | Batched positional OS reads, same batch size |
| `file_pool_per_op` | `w.read_file_at(path, dst, offset, fs)` with the mapped FS | 65,536 | The mapped read through the public one-read API |
| `blocking_fs32` | one `w.blocking` job per 32 reads, each a loop of `fs.read_at(fs.data, path, dst, offset)` | 2,048 | Positional loop control for the batch with a mapped filesystem |
| `read_files_at32` | `w.read_files_at(requests[32], results[32], fs)` | 2,048 | The public batch API for the mapped FS |
| `native_at32` | `w.read_files_at` with a zero FS and absolute offsets | 2,048 | One open, read and close per request on the same worker per batch |

`blocking_fs32` and `read_files_at32` do the same positional work. The difference is the public API's dispatch, which checks cancellation and the deadline between requests on the worker.

## Reproduce

Run from the repository root with the pinned compiler. The runner uses `scripts/with-nasm.sh` to find NASM.

```sh
export ODIN="${WEAVE_ODIN:-$(command -v odin)}"
python3 -I benchmarks/random_io/run.py
```

The runner builds `.tools/perf/random_io/bin/random_io` with `-o:speed`, runs the variants and writes a raw TSV file and a summary.

### Environment variables

- `ODIN` sets the compiler path. The default is `$HOME/Development/SDK/Odin/odin`.
- `PASSES` sets processes per variant. The default is 3.
- `REPS` sets timed passes per process. The default is 7 and the minimum is 5.
- `OPS` sets reads per pass. The default is 65536.
- `VARIANTS` is a comma-separated list. The default is all eight.
- `SKIP_BUILD=1` reuses the existing binary.

### Run one variant by hand

```sh
mkdir -p .tools/perf/random_io/{bin,data}
scripts/with-nasm.sh "$ODIN" build benchmarks/random_io -o:speed -out:.tools/perf/random_io/bin/random_io
.tools/perf/random_io/bin/random_io -variant:read_files_at32 -ops:65536 -reps:7 -dir:.tools/perf/random_io/data
```

The program prints one `SETUP,...` line per process, then one `RESULT,variant=...,rep=...,ops=...,bytes=...,ns=...,checksum=...,expected=...,status=...` line per timed pass.

## Limitations

- Every variant includes the four-lane hash, which sets the floor measured by `copy`.
- Each batched variant uses 32 requests.
- `blocking_os32` reads the packed file through the OS without the entry index, so it is not equivalent to the filesystem variants.
