#!/usr/bin/env python3
"""Scaling benchmark runner for benchmarks/scaling/main.odin (current tree only).

Snapshots the weave root package (root-level *.odin and *.asm files, plus
main.odin) into OUT/trees/current, builds it with -o:speed, then runs one
discarded warmup pass plus REPS measured passes over the configuration matrix.
Each process is one configuration: one untimed warm batch and SAMPLES timed
batches. Startup and teardown are outside the timed region. Stdlib only.

Environment overrides:
  WEAVE_ODIN  Odin compiler (default: $HOME/Development/SDK/Odin/odin)
  REPS        measured passes (6)
  SAMPLES     timed batches per process (7)
  JOBS        jobs per batch (20000)
  AFFINITY    CPU list for taskset, e.g. "0-7" (unset: no pinning)
  SKIP_BUILD  set to reuse OUT/bin/scaling-current if it exists
  OUT_DIR     output directory (default: benchmarks/scaling/out)

Run from the repository root (the path works from any directory):
  python3 -I benchmarks/scaling/run.py

Outputs: OUT/logs/raw-<stamp>.tsv, OUT/summary-<stamp>.md, OUT/summary-latest.md.
"""
import datetime
import hashlib
import os
import resource
import shutil
import statistics
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
MAIN_SRC = os.path.join(HERE, "main.odin")
OUT = os.path.abspath(os.environ.get("OUT_DIR") or os.path.join(HERE, "out"))
TREE_DIR = os.path.join(OUT, "trees")
BIN_DIR = os.path.join(OUT, "bin")
LOG_DIR = os.path.join(OUT, "logs")
ODIN = os.environ.get("WEAVE_ODIN") or os.path.join(
    os.path.expanduser("~"), "Development", "SDK", "Odin", "odin")
REPS = int(os.environ.get("REPS", "6"))
SAMPLES = int(os.environ.get("SAMPLES", "7"))
JOBS = int(os.environ.get("JOBS", "20000"))
AFFINITY = os.environ.get("AFFINITY", "")
SKIP_BUILD = bool(os.environ.get("SKIP_BUILD"))
VARIANT = "current"
WINDOW = 128
PROC_TIMEOUT = 300
MAX_TASKS = [256, 4096]
WORKERS = [1, 2, 4, 8]
# Granularity series: pooled throughput at 1 and 4 workers, max_tasks 4096.
GRAN_WORKERS = [1, 4]
GRAN_ROUNDS = [64, 1024, 4096]

ENV = dict(os.environ)
LOCAL_BIN = os.path.join(ROOT, ".tools", "bin")  # nasm, if installed by the project
if os.path.isdir(LOCAL_BIN):
    ENV["PATH"] = LOCAL_BIN + os.pathsep + ENV.get("PATH", "")


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 16), b""):
            h.update(chunk)
    return h.hexdigest()


def check_config():
    if not (1 <= REPS and 1 <= SAMPLES <= 31 and 1 <= JOBS):
        raise SystemExit("REPS must be >= 1, SAMPLES in 1..31, JOBS >= 1")
    if WINDOW > min(MAX_TASKS) // 2:
        raise SystemExit("WINDOW exceeds max_tasks/2 for the smallest max_tasks")
    if not (os.path.isfile(ODIN) and os.access(ODIN, os.X_OK)):
        raise SystemExit(f"Odin compiler not found or not executable: {ODIN}\n"
                         "Set WEAVE_ODIN to the compiler path.")
    if AFFINITY and shutil.which("taskset") is None:
        raise SystemExit("AFFINITY is set but taskset is not on PATH")


def snapshot():
    """Copy the root package and main.odin into a clean tree; hash every file."""
    dst = os.path.join(TREE_DIR, VARIANT)
    shutil.rmtree(dst, ignore_errors=True)
    os.makedirs(os.path.join(dst, "benchmarks", "scaling"))
    manifest = {}
    for entry in sorted(os.listdir(ROOT)):
        p = os.path.join(ROOT, entry)
        if os.path.isfile(p) and entry.endswith((".odin", ".asm")):
            shutil.copy2(p, os.path.join(dst, entry))
            manifest[entry] = sha256_file(p)
    shutil.copy2(MAIN_SRC, os.path.join(dst, "benchmarks", "scaling", "main.odin"))
    manifest["benchmarks/scaling/main.odin"] = sha256_file(MAIN_SRC)
    combined = hashlib.sha256(
        "".join(f"{k} {v}\n" for k, v in sorted(manifest.items())).encode()).hexdigest()
    return dst, manifest, combined


def odin_version():
    try:
        res = subprocess.run([ODIN, "version"], capture_output=True, text=True, timeout=60, env=ENV)
        return res.stdout.strip() or "unknown"
    except (OSError, subprocess.TimeoutExpired):
        return "unknown"


def build(tree, binary):
    os.makedirs(BIN_DIR, exist_ok=True)
    cmd = [ODIN, "build", os.path.join(tree, "benchmarks", "scaling"), f"-out:{binary}", "-o:speed"]
    res = subprocess.run(cmd, env=ENV, capture_output=True, text=True, cwd=tree)
    if res.returncode != 0:
        sys.stderr.write(res.stdout + res.stderr)
        raise SystemExit("build failed")


def governor():
    try:
        with open("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor") as f:
            return f.read().strip()
    except OSError:
        return "unknown"


def run_proc(binary, workers, max_tasks, rounds):
    cmd = [binary, f"-variant:{VARIANT}", f"-workers:{workers}", f"-max-tasks:{max_tasks}",
           f"-jobs:{JOBS}", f"-window:{WINDOW}", f"-rounds:{rounds}", f"-samples:{SAMPLES}"]
    if AFFINITY:
        cmd = ["taskset", "-c", AFFINITY] + cmd
    load_before = os.getloadavg()[0]
    r0 = resource.getrusage(resource.RUSAGE_CHILDREN)
    t0 = time.monotonic()
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=PROC_TIMEOUT, env=ENV)
    wall = time.monotonic() - t0
    r1 = resource.getrusage(resource.RUSAGE_CHILDREN)
    load_after = os.getloadavg()[0]
    meta = {
        "variant": VARIANT, "workers": workers, "max_tasks": max_tasks, "rounds": rounds,
        "returncode": res.returncode, "wall_s": round(wall, 4),
        "utime_s": round(r1.ru_utime - r0.ru_utime, 4), "stime_s": round(r1.ru_stime - r0.ru_stime, 4),
        "nvcsw": r1.ru_nvcsw - r0.ru_nvcsw, "nivcsw": r1.ru_nivcsw - r0.ru_nivcsw,
        "load1_before": f"{load_before:.2f}", "load1_after": f"{load_after:.2f}",
        "affinity": AFFINITY or "none",
    }
    batches = []
    summary = None
    for line in res.stdout.splitlines():
        if line.startswith("BATCH,"):
            batches.append(dict(p.split("=", 1) for p in line.split(",")[1:]))
        elif line.startswith("SUMMARY,"):
            summary = dict(p.split("=", 1) for p in line.split(",")[1:])
    if res.returncode != 0 or summary is None:
        raise SystemExit(f"process failed rc={res.returncode} cmd={' '.join(cmd)}\n{res.stdout}\n{res.stderr}")
    if any(b["checksum_ok"] != "true" for b in batches):
        raise SystemExit(f"checksum mismatch: {' '.join(cmd)}")
    return meta, batches


def main():
    check_config()
    stamp = datetime.datetime.now().strftime("%Y%m%dT%H%M%S")
    os.makedirs(LOG_DIR, exist_ok=True)

    tree, manifest, tree_hash = snapshot()
    binary = os.path.join(BIN_DIR, f"scaling-{VARIANT}")
    if not (SKIP_BUILD and os.path.exists(binary)):
        build(tree, binary)
    bin_sha = sha256_file(binary)

    configs = [(w, m, 0) for m in MAX_TASKS for w in WORKERS]
    configs += [(w, 4096, r) for w in GRAN_WORKERS for r in GRAN_ROUNDS]

    rows, procs = [], []
    passes = [("warmup", -1)] + [("measured", i) for i in range(REPS)]
    for label, rep in passes:
        for w, m, r in configs:
            meta, batches = run_proc(binary, w, m, r)
            meta["pass"] = label
            meta["rep"] = rep
            procs.append(meta)
            for b in batches:
                rows.append({**meta, **b})
        print(f"done pass {label} {rep}", file=sys.stderr, flush=True)

    raw_path = os.path.join(LOG_DIR, f"raw-{stamp}.tsv")
    cols = ["pass", "rep", "variant", "workers", "max_tasks", "rounds", "kind", "index", "ns", "ns_per_job",
            "checksum", "checksum_ok", "jobs", "window", "utime_s", "stime_s", "nvcsw", "nivcsw", "wall_s",
            "load1_before", "load1_after", "affinity", "returncode"]
    with open(raw_path, "w") as f:
        f.write("\t".join(cols) + "\n")
        for r in rows:
            f.write("\t".join(str(r.get(c, "")) for c in cols) + "\n")

    provenance = {
        "stamp": stamp, "odin": ODIN, "odin_version": odin_version(), "tree_hash": tree_hash,
        "sched_sha": manifest["scheduler.odin"], "bin_sha": bin_sha, "raw_path": raw_path,
        "governor": governor(), "ncpu": os.cpu_count(), "tree": tree,
    }
    write_summary(provenance, rows, procs)


def write_summary(prov, rows, procs):
    measured = [r for r in rows if r["pass"] == "measured"]
    measured_procs = [p for p in procs if p["pass"] == "measured"]

    def cfg_rows(w, m, r):
        return [x for x in measured if x["kind"] == "timed" and int(x["workers"]) == w
                and int(x["max_tasks"]) == m and int(x["rounds"]) == r]

    def cfg_procs(w, m, r):
        return [p for p in measured_procs if p["workers"] == w and p["max_tasks"] == m and p["rounds"] == r]

    def ns_list(w, m, r):
        return [float(x["ns_per_job"]) for x in cfg_rows(w, m, r)]

    def jobs_per_s(w, m, r):
        return [1e9 / v for v in ns_list(w, m, r)]

    def cpu_ns(w, m, r):
        # Each process runs SAMPLES timed batches plus one untimed warm batch.
        return [(p["utime_s"] + p["stime_s"]) * 1e9 / (JOBS * (SAMPLES + 1)) for p in cfg_procs(w, m, r)]

    def sys_frac(w, m, r):
        out = []
        for p in cfg_procs(w, m, r):
            tot = p["utime_s"] + p["stime_s"]
            out.append(p["stime_s"] / tot if tot > 0 else 0.0)
        return out

    def ctx(w, m, r):
        return [(p["nvcsw"] + p["nivcsw"]) / (SAMPLES + 1) for p in cfg_procs(w, m, r)]

    def load(w, m, r):
        return [float(p["load1_before"]) for p in cfg_procs(w, m, r)]

    def med(xs):
        return statistics.median(xs) if xs else float("nan")

    def spread(xs):
        if len(xs) < 2:
            return ""
        q = statistics.quantiles(xs, n=4)
        return f"{q[0]:.1f}-{q[2]:.1f}"

    lines = [f"# Scaling benchmark summary ({prov['stamp']})\n", "## Provenance\n"]
    lines.append(f"- scheduler.odin sha256: `{prov['sched_sha']}`")
    lines.append(f"- package tree combined sha256: `{prov['tree_hash']}`")
    lines.append(f"- binary sha256 (scaling-{VARIANT}): `{prov['bin_sha']}`")
    lines.append(f"- Odin: `{prov['odin']}` ({prov['odin_version']})")
    lines.append(f"- jobs/batch={JOBS}, window={WINDOW}, samples/process={SAMPLES} (+1 untimed warm batch), "
                 f"measured passes={REPS}, discarded warmup passes=1")
    lines.append(f"- affinity: {AFFINITY or 'none'}; governor: {prov['governor']}; cpus: {prov['ncpu']}")
    lines.append(f"- raw log: `{prov['raw_path']}`\n")

    lines.append("## Warm typed fanout, rounds=0 (median ns/job; spread = IQR over timed batches)\n")
    lines.append("| max_tasks | workers | ns/job | jobs/s | CPU ns/job | sys frac | ctx/batch | load1 |")
    lines.append("|---|---|---|---|---|---|---|---|")
    for m in MAX_TASKS:
        for w in WORKERS:
            a = ns_list(w, m, 0)
            lines.append(f"| {m} | {w} | {med(a):.1f} ({spread(a)}) | {1e9 / med(a):,.0f} | "
                         f"{med(cpu_ns(w, m, 0)):.1f} | {med(sys_frac(w, m, 0)):.3f} | "
                         f"{med(ctx(w, m, 0)):.1f} | {med(load(w, m, 0)):.2f} |")
    lines.append("")

    lines.append("## Worker scaling vs 1 worker (median jobs/s ratio)\n")
    lines.append("| max_tasks | 2w/1w | 4w/1w | 8w/1w | 8w/4w |")
    lines.append("|---|---|---|---|---|")
    for m in MAX_TASKS:
        base = med(jobs_per_s(1, m, 0))
        r2 = med(jobs_per_s(2, m, 0)) / base
        r4 = med(jobs_per_s(4, m, 0)) / base
        r8 = med(jobs_per_s(8, m, 0)) / base
        lines.append(f"| {m} | {r2:.2f} | {r4:.2f} | {r8:.2f} | {r8 / r4:.2f} |")
    lines.append("")

    lines.append("## Work granularity: throughput at 1 and 4 workers (max_tasks 4096)\n")
    lines.append("`rounds` is synthetic dependent-chain work per job; rounds=0 matches the table above.\n")
    lines.append("| workers | rounds | ns/job | jobs/s | 4w/1w |")
    lines.append("|---|---|---|---|---|")
    for r in [0] + GRAN_ROUNDS:
        for w in GRAN_WORKERS:
            a = ns_list(w, 4096, r)
            scale = ""
            if w == 4:
                scale = f"{med(jobs_per_s(4, 4096, r)) / med(jobs_per_s(1, 4096, r)):.2f}"
            lines.append(f"| {w} | {r} | {med(a):.1f} | {1e9 / med(a):,.0f} | {scale} |")
    lines.append("")

    lines.append("## Caveats\n")
    lines.append("- Shared machine: other processes may run during measurement. loadavg is recorded per row. "
                 "Results are relative evidence, not absolute.")
    lines.append("- CPU ns/job uses process utime+stime across all threads, so it includes spinning in the dispatch path.")
    lines.append("- `ctx/batch` counts voluntary plus involuntary context switches of the whole process per batch. "
                 "It is kernel-side evidence for parking/waking, not a direct sleep counter.")
    lines.append("- Synthetic no-op-style jobs only; the workload issues no cancellations.")

    summary_path = os.path.join(OUT, f"summary-{prov['stamp']}.md")
    os.makedirs(OUT, exist_ok=True)
    with open(summary_path, "w") as f:
        f.write("\n".join(lines) + "\n")
    shutil.copy2(summary_path, os.path.join(OUT, "summary-latest.md"))
    print(summary_path)


if __name__ == "__main__":
    main()
