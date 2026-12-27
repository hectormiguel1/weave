# VFS comparative benchmark

This optional benchmark needs the external `ff13-studio` SDK checked out beside this repository. Run the script with an optional sample count. It uses the compiler at `$WEAVE_ODIN`, adds `.tools/bin` to `PATH`, builds with `-o:speed`, discards one warmup run per revision and limits each run to 90 seconds.

```sh
scripts/bench-vfs.sh 7
```

The benchmark builds 64 synthetic 4 KiB files. Each pass submits 512 operations, using the same file selection and FNV-1a checksum. It validates the checksum across all paths and exits on a mismatch. Each line in `.tools/perf/vfs-samples.tsv` includes the run's raw measurements and all checksums. `.tools/perf/vfs-summary.md` reports medians in nanoseconds.

The workloads separate three kinds of cost. A fourth set of columns measures 64 duplicate requests.

- `file_*` compares raw Odin serial `os.read_entire_file`, the SDK VFS `Load` warm-cache hits, and Weave `read_entire_file` through Weave tasks. The VFS worker/cache is initialized and the 64 entries are primed before the timer starts. All file bytes are in the OS page cache after fixture creation. VFS loads verify file identity on hits. Weave and raw Odin reopen and read each operation. The VFS cache intentionally coalesces the eight repeated requests per path within each run and retains one backing map per path. The two therefore follow different caching policies.
- `job_*` computes identical checksums of one 4 KiB buffer, run serially, through VFS `Job`, and through Weave async tasks. VFS and Weave both use four worker threads and each gets 512 jobs with the same payload.
- `asset_*` runs the SDK `asset.load_blob` with a full data checksum and destruction, serially, through VFS `Job`, and through Weave `blocking` pool calls. VFS and Weave use four workers. No VFS cache is reused.

The benchmark's VFS completion consumer uses the VFS wake callback and a condition variable, with a recheck before sleeping so it does not poll or insert sleeps into the measured interval. Assets returned by Load are checksummed and released to VFS's worker-side release queue. Job payloads remain alive until every completion is collected. The benchmark creates and removes only synthetic fixtures under `.tools/perf/vfs-data/`.

To compare two revisions, place an archive of the earlier source at `.tools/perf/before/project.tar.gz` or set `WEAVE_BEFORE_ARCHIVE`. The script builds it with the current benchmark source. Without an archive it measures only the current tree. Output stays under `.tools/perf/`, which is ignored by git.

## Linux amd64 sample

Medians of seven interleaved samples per revision, in nanoseconds. All checksums matched. The baseline revision and raw samples are not committed.

| Workload | Before | After |
|---|---:|---:|
| Direct file read | 4,255,935 | 4,257,327 |
| VFS warm Load | 3,723,039 | 3,738,594 |
| Weave file tasks | 13,095,651 | 4,178,604 |
| Direct checksum jobs | 2,731,224 | 2,710,609 |
| VFS checksum jobs | 1,616,062 | 1,809,117 |
| Weave async checksum jobs | 2,915,547 | 1,121,077 |
| Direct asset load | 6,293,872 | 6,200,253 |
| VFS Job asset load | 4,620,285 | 5,020,574 |
| Weave blocking asset load | 5,667,432 | 4,355,895 |
| Direct duplicate read | 539,501 | 544,956 |
| VFS cold coalesced Load | 1,399,373 | 2,410,561 |
| Weave duplicate reads | 2,248,638 | 1,226,935 |

Weave file tasks and async jobs improved. Direct and warm VFS reads stayed about the same. VFS coalesces the 64 duplicate requests into one miss, but with 4 KiB files that was still slower than repeated direct reads.
