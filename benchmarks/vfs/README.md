# VFS comparative benchmark

Run `scripts/bench-vfs.sh [sample-count]` from any directory. It uses the pinned Odin compiler at `$WEAVE_ODIN`, prepends this checkout's `.tools/bin`, builds release speed binaries, runs one discarded warmup per source revision, and alternates source revisions for the recorded samples. Set `WEAVE_ODIN` to use another pinned Odin binary. If `.tools/perf/before/project.tar.gz` is absent, the script records current-source measurements only. Each binary run is time limited to 90 seconds.

The benchmark builds 64 synthetic 4 KiB files. Each pass submits 512 operations, using the same file selection and FNV-1a checksum. It validates the checksum across all paths and exits on a mismatch. Each line in `.tools/perf/vfs-samples.tsv` includes the run's raw measurements and all checksums. `.tools/perf/vfs-summary.md` reports medians in nanoseconds.

Three workloads keep different costs visible:

- `file_*`: raw Odin serial `os.read_entire_file`, actual FF13 VFS `Load` warm-cache hits, and Weave `read_entire_file` through Weave tasks. The VFS worker/cache is initialized and the 64 entries are primed before the timer starts. All file bytes are already in the OS page cache after fixture creation. VFS loads verify file identity on hits; Weave and raw Odin reopen and read each operation. The VFS cache intentionally coalesces the eight repeated requests per path within each run and retains one backing map per path. This reports the benefit and cost of the VFS contract, rather than claiming an equivalent uncached policy.
- `job_*`: identical checksums of one 4 KiB buffer, run serially, through VFS `Job`, and through Weave async tasks. VFS and Weave both use four worker threads; each gets 512 jobs with the same payload.
- `asset_*`: the same FF13 `asset.load_blob` plus full data checksum and destruction, serially, through VFS `Job`, and through Weave `blocking` pool calls. VFS and Weave use four workers. This compares the same real SDK loader call under each work processor without VFS cache reuse.

The benchmark's VFS completion consumer uses the VFS wake callback and a condition variable, with a recheck before sleeping so it does not poll or insert sleeps into the measured interval. Assets returned by Load are checksummed and released to VFS's worker-side release queue. Job payloads remain alive until every completion is collected. The benchmark creates and removes only synthetic fixtures under `.tools/perf/vfs-data/`.

The source `before` archive should be captured before the optimization being measured. The script extracts it to `.tools/perf/vfs-before-src/` and adds this same benchmark source there, so one command compares pre/post revisions under the same compiler and workloads. Raw output and extracted sources remain under ignored `.tools/perf/`.

## Paired speed run

Recorded with 7 interleaved samples per revision after the scheduler edits settled, using the pinned Odin speed build. The exact samples and checksums are in `.tools/perf/vfs-samples.tsv` (the local ignored artifact); the medians below are nanoseconds.

| revision | Direct file read | VFS warm Load | Weave file tasks | Direct CPU | VFS Job CPU | Weave async CPU | Direct asset load | VFS Job asset load | Weave blocking asset load | Direct duplicate read | VFS cold coalesced Load | Weave duplicate reads |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Before | 4,255,935 | 3,723,039 | 13,095,651 | 2,731,224 | 1,616,062 | 2,915,547 | 6,293,872 | 4,620,285 | 5,667,432 | 539,501 | 1,399,373 | 2,248,638 |
| Current | 4,257,327 | 3,738,594 | 4,178,604 | 2,710,609 | 1,809,117 | 1,121,077 | 6,200,253 | 5,020,574 | 4,355,895 | 544,956 | 2,410,561 | 1,226,935 |

The main change is the Weave file-task lane, which fell from 13.1 ms to 4.18 ms. Direct and warm VFS file reads stayed near 4.25 ms and 3.73 ms. VFS Job CPU stayed near 1.6–1.8 ms, while Weave async CPU fell from 2.92 ms to 1.12 ms. The actual SDK asset-load worker lane is 4.62–5.02 ms for VFS and 4.36–5.67 ms for Weave blocking. The 64-way duplicate case shows VFS coalescing one miss, though small 4 KiB files do not make it faster than repeated raw reads here: cold coalesced VFS is 2.41 ms vs 0.54 ms serial direct and 1.23 ms Weave.

All lane checksums matched on every sample. A prior run overlapped QEMU/build activity and produced multi-fold swings across even serial control timings; it is excluded. This paired run had stable serial controls, and the script can be rerun with `scripts/bench-vfs.sh 7` on an idle machine.
