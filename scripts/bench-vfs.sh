#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ODIN="${WEAVE_ODIN:-$HOME/Development/SDK/Odin/odin}"
PERF="$ROOT/.tools/perf"
BEFORE_ARCHIVE="${WEAVE_BEFORE_ARCHIVE:-$PERF/before/project.tar.gz}"
FF13_STUDIO="${FF13_STUDIO:-$HOME/Development/Odin/ff13-studio}"
SAMPLES="${1:-7}"
mkdir -p "$PERF"
cd "$ROOT"
export PATH="$ROOT/.tools/bin:$PATH"

AFTER_BIN="$PERF/vfs-after"
"$ODIN" build "$ROOT/benchmarks/vfs" -o:speed -out:"$AFTER_BIN"

revisions=(after)
if [[ -f "$BEFORE_ARCHIVE" ]]; then
  BEFORE_SRC="$PERF/vfs-before-src"
  rm -rf "$BEFORE_SRC"
  mkdir -p "$BEFORE_SRC"
  tar -xzf "$BEFORE_ARCHIVE" -C "$BEFORE_SRC" --strip-components=1
  mkdir -p "$BEFORE_SRC/benchmarks/vfs"
  cp "$ROOT/benchmarks/vfs/main.odin" "$BEFORE_SRC/benchmarks/vfs/main.odin"
  # Relative import used by the benchmark points to this read-only SDK checkout.
  ln -sfn "$FF13_STUDIO" "$PERF/ff13-studio"
  BEFORE_BIN="$PERF/vfs-before"
  "$ODIN" build "$BEFORE_SRC/benchmarks/vfs" -o:speed -out:"$BEFORE_BIN"
  revisions=(before after)
fi

RAW="$PERF/vfs-samples.tsv"
: > "$RAW"
printf 'revision\trun\t%s\n' 'output' > "$RAW"
for revision in "${revisions[@]}"; do
  timeout 90s "$PERF/vfs-$revision" >/dev/null
done
for ((i=1; i<=SAMPLES; i++)); do
  for revision in "${revisions[@]}"; do
    printf '%s\t%d\t' "$revision" "$i" >> "$RAW"
    timeout 90s "$PERF/vfs-$revision" >> "$RAW"
  done
done

python3 - "$RAW" "$PERF/vfs-summary.md" <<'PY'
import re, statistics, sys
raw, summary = sys.argv[1:]
keys = ["file_direct_ns", "file_vfs_warm_ns", "file_weave_ns", "job_direct_ns", "job_vfs_ns", "job_weave_ns", "asset_direct_ns", "asset_vfs_job_ns", "asset_weave_blocking_ns", "dup_direct_ns", "dup_vfs_cold_ns", "dup_weave_ns"]
rows = {}
with open(raw, encoding="utf-8") as f:
    next(f)
    for line in f:
        revision, run, output = line.rstrip("\n").split("\t", 2)
        values = dict((k, int(v)) for k, v in re.findall(r"(\w+_ns)=(\d+)", output))
        if any(k not in values for k in keys):
            raise SystemExit(f"missing metrics in: {output}")
        rows.setdefault(revision, []).append((int(run), values, output))
with open(summary, "w", encoding="utf-8") as f:
    f.write("# VFS comparative benchmark\n\n")
    f.write("Median wall time in nanoseconds. Raw lines and checksums: `vfs-samples.tsv`. One discarded warmup is run per revision. Source revisions alternate when a before archive is present. The benchmark exits on checksum mismatch.\n\n")
    f.write("| revision | " + " | ".join(keys) + " |\n")
    f.write("|---|" + "---:|" * len(keys) + "\n")
    for revision in sorted(rows):
        medians = [int(statistics.median(row[1][k] for row in rows[revision])) for k in keys]
        f.write("| " + revision + " | " + " | ".join(map(str, medians)) + " |\n")
print(summary)
PY
cat "$PERF/vfs-summary.md"
