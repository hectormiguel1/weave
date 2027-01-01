# Random 4 KiB reads from a packed file

Compare one read per pool trip with batches of 32. Each variant reads the same 65,536 random 4 KiB ranges from a 33 MiB file split into 64 [container entries](../../containerfs). The benchmark checks every byte against a checksum calculated before timing.

Each process warms the file and reports the median of seven timed passes. The driver runs each variant in three processes by default, alternating their order. Setup and mounting happen outside the timer.

## Variants

Runtime variants use one scheduler worker, one blocking worker and disable io_uring. Batched variants group 32 reads.

| Variant | Path | Pool trips per 65,536 reads | Measures |
|---|---|---:|---|
| `copy` | Heap copy, no runtime | 0 | Copy and checksum control |
| `copy_mapped` | `containerfs` direct `read_at` on the mapped file | 0 | Control for the mapped path |
| `read_at` | `w.read_at` on one open `w.File` | 65,536 | One pool trip per read |
| `blocking_os32` | One `w.blocking` job per 32 positional `os.read_at` calls | 2,048 | Batched OS reads on one handle |
| `file_pool_per_op` | `w.read_file_at(path, dst, offset, fs)` | 65,536 | Public one-read API on mapped FS |
| `blocking_fs32` | One `w.blocking` job per 32 `fs.read_at` calls | 2,048 | Positional loop control on mapped FS |
| `read_files_at32` | `w.read_files_at` with batches of 32 | 2,048 | Public batch API on mapped FS |
| `native_at32` | `w.read_files_at` with a zero FS and absolute offsets | 2,048 | One open, read and close per request on the worker |

`blocking_fs32` and `read_files_at32` perform the same positional reads. Their difference is public API dispatch, which checks cancellation and deadlines between requests on the worker. `blocking_os32` reads the packed file without the entry index, so it is not equivalent to the filesystem variants. Every variant includes the checksum, whose cost is shown by `copy`.

## Run

From the repository root, set `WEAVE_ODIN` to the pinned compiler path and run the benchmark command. It resolves NASM via `tools/weave-tool`, builds an optimized executable, and writes raw TSV and summary files under `.tools/perf/random_io/`.

```sh
export WEAVE_ODIN="$(command -v odin)"
odin run tools/weave-tool -- bench-random-io
```

The command accepts `PASSES` for process count (3), `REPS` for timed passes per process (7, minimum 5), `OPS` for reads per pass (65536), `VARIANTS` for a comma-separated subset, and `SKIP_BUILD=1` to reuse the existing executable.

To isolate one variant, run it directly.

```sh
mkdir -p .tools/perf/random_io/{bin,data}
odin run tools/weave-tool -- nasm -- "${WEAVE_ODIN:-$(command -v odin)}" build benchmarks/random_io -o:speed -out:.tools/perf/random_io/bin/random_io
.tools/perf/random_io/bin/random_io -variant:read_files_at32 -ops:65536 -reps:7 -dir:.tools/perf/random_io/data
```

The program prints one `SETUP,...` row per process and one `RESULT,...` row per timed pass, including operations, bytes, elapsed nanoseconds, checksum, expected value and status.
