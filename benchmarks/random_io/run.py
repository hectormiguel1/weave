#!/usr/bin/env python3
"""Build and run the random_io benchmark, then write a median summary.

Run from the weave root:

    python3 -I benchmarks/random_io/run.py

Environment overrides:
    ODIN       pinned compiler (default: $HOME/Development/SDK/Odin/odin)
    PASSES     processes per variant, run in alternating order (default 3)
    REPS       timed repetitions per process, after one warm pass (default 7, minimum 5)
    OPS        reads per repetition (default 65536 of 4 KiB = 256 MiB per rep)
    VARIANTS   comma list (default: all eight, see README.md)
    SKIP_BUILD=1 reuse the existing binary

Output (under .tools/perf/random_io/):
    raw-<stamp>.tsv        every timed repetition
    summary-<stamp>.md     medians, checksum status, environment (also copied to summary-latest.md)
"""

import datetime
import os
import platform
import statistics
import subprocess
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
OUT = os.path.join(ROOT, ".tools", "perf", "random_io")
BIN = os.path.join(OUT, "bin", "random_io")
DATA = os.path.join(OUT, "data")
ODIN = os.environ.get("ODIN", os.path.join(os.path.expanduser("~"), "Development", "SDK", "Odin", "odin"))
PASSES = int(os.environ.get("PASSES", "3"))
REPS = int(os.environ.get("REPS", "7"))
OPS = int(os.environ.get("OPS", "65536"))
VARIANTS = os.environ.get("VARIANTS", "copy,copy_mapped,read_at,blocking_os32,file_pool_per_op,blocking_fs32,read_files_at32,native_at32").split(",")


def run(cmd, env=None):
    return subprocess.run(cmd, cwd=ROOT, env=env, text=True, capture_output=True)


def build():
    os.makedirs(os.path.dirname(BIN), exist_ok=True)
    cmd = [os.path.join(ROOT, "scripts", "with-nasm.sh"), ODIN, "build", "benchmarks/random_io",
           "-o:speed", f"-out:{BIN}"]
    res = run(cmd)
    if res.returncode != 0:
        sys.stderr.write(res.stdout + res.stderr)
        sys.exit("build failed")


def parse(stdout):
    rows = []
    setup = []
    for line in stdout.splitlines():
        if line.startswith("RESULT,"):
            kv = dict(p.split("=", 1) for p in line.split(",")[1:])
            rows.append(kv)
        elif line.startswith("SETUP,"):
            setup.append(line)
    return rows, setup


def main():
    if os.environ.get("SKIP_BUILD") != "1":
        build()
    if REPS < 5:
        sys.exit("REPS must be at least 5")
    os.makedirs(DATA, exist_ok=True)
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    raw_lines = ["pass\tvariant\trep\tops\tbytes\tns\tchecksum\texpected\tstatus"]
    samples = {v: [] for v in VARIANTS}
    per_pass = {v: [] for v in VARIANTS}
    setup_lines = []
    failures = []
    for p in range(PASSES):
        order = VARIANTS[p % len(VARIANTS):] + VARIANTS[:p % len(VARIANTS)]
        if p % 2 == 1:
            order = list(reversed(order))
        for v in order:
            res = run([BIN, f"-variant:{v}", f"-ops:{OPS}", f"-reps:{REPS}", f"-dir:{DATA}"])
            if res.returncode != 0:
                failures.append(f"pass {p} variant {v}: exit {res.returncode}: {res.stderr.strip()}")
                continue
            rows, setup = parse(res.stdout)
            if p == 0:
                setup_lines.extend(setup)
            if len(rows) != REPS:
                failures.append(f"pass {p} variant {v}: got {len(rows)} results, want {REPS}")
            for r in rows:
                if r["status"] != "ok" or r["checksum"] != r["expected"]:
                    failures.append(f"pass {p} variant {v} rep {r['rep']}: checksum {r['checksum']} expected {r['expected']}")
                ns = int(r["ns"])
                samples[v].append(ns)
                per_pass[v].append(ns)
                raw_lines.append("\t".join([str(p), v, r["rep"], r["ops"], r["bytes"], r["ns"],
                                            r["checksum"], r["expected"], r["status"]]))

    raw_path = os.path.join(OUT, f"raw-{stamp}.tsv")
    with open(raw_path, "w") as f:
        f.write("\n".join(raw_lines) + "\n")

    cpu = platform.processor() or platform.machine()
    try:
        with open("/proc/cpuinfo") as f:
            for line in f:
                if line.startswith("model name"):
                    cpu = line.split(":", 1)[1].strip()
                    break
    except OSError:
        pass
    odin_version = run([ODIN, "version"]).stdout.strip()
    kernel = platform.release()
    load_end = os.getloadavg()

    base = statistics.median(samples["copy"]) if samples.get("copy") else None
    lines = [
        f"# random_io summary {stamp}",
        "",
        f"- Compiler: `{odin_version}` at `{ODIN}`, built with `-o:speed`",
        f"- Host: {cpu} ({os.cpu_count()} logical CPUs), Linux {kernel}",
        f"- Load average at end of run (1/5/15 min): {load_end[0]:.2f} / {load_end[1]:.2f} / {load_end[2]:.2f}; other work on the machine adds noise, see the spread columns",
        f"- Ops per rep: {OPS} reads of 4096 bytes ({OPS*4096/2**20:.0f} MiB), warm; {REPS} timed reps per process after one untimed warm pass; {PASSES} processes per variant, order alternating",
        "- Checksum: every byte of every read is folded into a four-lane hash; each rep must equal the expected value from the in-memory copy.",
        "",
        "## Setup (not timed)",
        "",
    ]
    lines += [f"- `{s}`" for s in setup_lines]
    lines += [
        "",
        "## Execution, median over all timed reps",
        "",
        "| Variant | Samples | Median ms/rep | Median ns/op | MiB/s | vs copy | min ms | max ms |",
        "|---|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for v in VARIANTS:
        s = samples[v]
        if not s:
            lines.append(f"| {v} | 0 | - | - | - | - | - | - |")
            continue
        med = statistics.median(s)
        ops_per = med / OPS
        mibs = (OPS * 4096 / 2**20) / (med / 1e9)
        ratio = f"{med/base:.2f}x" if base else "-"
        lines.append(f"| {v} | {len(s)} | {med/1e6:.3f} | {ops_per:.1f} | {mibs:.0f} | {ratio} | {min(s)/1e6:.3f} | {max(s)/1e6:.3f} |")
    lines += ["", "## Per-process medians (ms per rep)", "", "| Variant | " + " | ".join(f"pass {i}" for i in range(PASSES)) + " |",
              "|---|" + "---:|" * PASSES]
    for v in VARIANTS:
        vals = per_pass[v]
        cells = []
        for i in range(PASSES):
            chunk = vals[i*REPS:(i+1)*REPS]
            cells.append(f"{statistics.median(chunk)/1e6:.3f}" if len(chunk) == REPS else "-")
        lines.append(f"| {v} | " + " | ".join(cells) + " |")
    lines += ["", "## Checksum status", ""]
    lines.append("All repetitions matched the expected checksum." if not failures else "FAILURES:")
    lines += [f"- {x}" for x in failures]
    lines += ["", f"Raw data: `{raw_path}`"]

    summary = "\n".join(lines) + "\n"
    with open(os.path.join(OUT, f"summary-{stamp}.md"), "w") as f:
        f.write(summary)
    with open(os.path.join(OUT, "summary-latest.md"), "w") as f:
        f.write(summary)
    print(summary)
    if failures:
        sys.exit(1)


if __name__ == "__main__":
    main()
