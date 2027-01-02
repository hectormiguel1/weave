# VFS comparison

This comparison needs the `ff13-studio` SDK beside the Weave checkout. From the Weave root, point the script at Odin and the SDK.

```sh
export WEAVE_ODIN="$(command -v odin)"
export FF13_STUDIO="$(cd ../ff13-studio && pwd)"
odin run tools/weave-tool -- bench-vfs 7
```

The argument sets the sample count. The script adds `.tools/bin` to `PATH`, builds with `-o:speed`, discards one warm-up run per revision and gives each run 90 seconds. It builds 64 synthetic 4 KiB files and submits 512 operations per pass with the same file selection and FNV-1a checksum. Checksums are validated across all paths. Raw measurements and checksums go to `.tools/perf/vfs-samples.tsv`. `.tools/perf/vfs-summary.md` reports medians in nanoseconds.

## Workloads

- `file_*` compares serial Odin `os.read_entire_file`, SDK VFS `Load` warm-cache hits and Weave `read_entire_file` through tasks. The VFS worker and cache start before timing, and all entries are primed. VFS verifies file identity on hits and coalesces repeated requests per path, retaining one backing map per path. Odin and Weave reopen and read each operation, so their caching policies differ.
- `job_*` computes the same checksum of a 4 KiB buffer serially, through VFS `Job` and through Weave async tasks. VFS and Weave each use four workers and 512 jobs.
- `asset_*` loads an SDK asset blob, checksums all bytes and destroys it serially, through VFS `Job` and through Weave blocking pool calls. Both use four workers, and the VFS cache is not reused.

To compare revisions, place an archive of the earlier source at `.tools/perf/before/project.tar.gz` or set `WEAVE_BEFORE_ARCHIVE`. The script builds it with the current benchmark source and links the SDK checkout named by `FF13_STUDIO`. Without an archive, it measures only the current tree.
