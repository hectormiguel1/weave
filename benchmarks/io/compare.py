"""Compare two optimized builds. Save the per-run times on stdout."""
import argparse
import csv
from pathlib import Path
import statistics
import subprocess
import sys

parser = argparse.ArgumentParser()
parser.add_argument("before", type=Path)
parser.add_argument("after", type=Path)
parser.add_argument("--pairs", type=int, default=8)
args = parser.parse_args()
if args.pairs < 1:
    parser.error("pairs must be positive")

rows = csv.writer(sys.stdout)
rows.writerow(["pair", "build", "operation", "ns_per_op"])
samples = {"before": {}, "after": {}}
for pair in range(args.pairs):
    order = list(samples)
    if pair % 2:
        order.reverse()
    for name in order:
        output = subprocess.check_output([getattr(args, name).resolve()], timeout=45, text=True)
        seen = set()
        for line in output.splitlines():
            key, ns = line.split()
            if key in seen or not float(ns) > 0:
                raise ValueError(line)
            seen.add(key)
            samples[name].setdefault(key, []).append(float(ns))
            rows.writerow([pair+1, name, key, ns])
        if seen != {"whole", "async_whole", "read_at", "literal", "pipe_roundtrip"}:
            raise ValueError(output)
        sys.stdout.flush()

for key in samples["before"]:
    a, b = (statistics.median(v[key]) for v in samples.values())
    print(f"{key:16s} {a:10.1f} → {b:10.1f} ns/op   {a/b:7.2f}x", file=sys.stderr)
