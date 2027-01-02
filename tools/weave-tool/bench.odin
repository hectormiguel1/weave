package main

import "core:flags"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

_ :: posix // unused on Windows

// ---- shared -----------------------------------------------------------------

median :: proc(values: []f64) -> f64 {
	if len(values) == 0 {
		return math.nan_f64()
	}
	sorted := slice.clone(values)
	slice.sort(sorted)
	middle := len(sorted) / 2
	return sorted[middle] if len(sorted) % 2 == 1 else (sorted[middle - 1] + sorted[middle]) / 2
}

// First and third quartile, as Python's statistics.quantiles(values, n=4).
quartiles :: proc(values: []f64) -> (q1, q3: f64) {
	sorted := slice.clone(values)
	slice.sort(sorted)
	quartile :: proc(sorted: []f64, i: int) -> f64 {
		position := i * (len(sorted) + 1)
		j := clamp(position / 4, 1, len(sorted) - 1)
		delta := f64(position - j * 4)
		return (sorted[j - 1] * (4 - delta) + sorted[j] * delta) / 4
	}
	return quartile(sorted, 1), quartile(sorted, 3)
}

// 1234567.8 -> "1,234,568"
commas :: proc(value: f64) -> string {
	digits := fmt.tprintf("%.0f", value)
	grouped := strings.builder_make()
	for digit, i in digits {
		if i > 0 && (len(digits) - i) % 3 == 0 {
			strings.write_byte(&grouped, ',')
		}
		strings.write_rune(&grouped, digit)
	}
	return strings.to_string(grouped)
}

// Parses "TAG,key=value,key=value".
parse_record :: proc(line: string) -> map[string]string {
	fields := make(map[string]string)
	for part, i in strings.split(line, ",") {
		key, _, value := strings.partition(part, "=")
		if i > 0 {
			fields[key] = value
		}
	}
	return fields
}

records :: proc(output, tag: string) -> []map[string]string {
	found: [dynamic]map[string]string
	rest := output
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, tag) && strings.has_prefix(line[len(tag):], ",") {
			append(&found, parse_record(line))
		}
	}
	return found[:]
}

number :: proc(text: string) -> f64 {
	value, ok := strconv.parse_f64(text)
	if !ok {
		die("not a number: '%s'", text, code = 1)
	}
	return value
}

utc_stamp :: proc() -> string {
	now := time.now()
	year, month, day := time.date(now)
	hour, minute, second := time.clock(now)
	return fmt.aprintf("%04d%02d%02d-%02d%02d%02dZ", year, int(month), day, hour, minute, second)
}

bench_compiler :: proc() -> string {
	if env("WEAVE_ODIN") == "" && env("ODIN") != "" {
		os.set_env("WEAVE_ODIN", env("ODIN"))
	}
	return compiler_path()
}

bench_build :: proc(odin, pkg, binary: string) {
	use_nasm()
	make_dir(os.dir(binary))
	out, err, code := capture({odin, "build", pkg, "-o:speed", fmt.tprintf("-out:%s", binary)}, 600, repo_root)
	if code != 0 {
		fmt.eprint(out, err, sep = "")
		die("build failed: %s", pkg, code = 1)
	}
}

// Runs a benchmark program and returns its stdout. Any failure ends the command.
bench_output :: proc(cmd: []string, seconds: int) -> string {
	out, err, code := capture(cmd, seconds)
	if code != 0 {
		die("exit %d: %s\n%s%s", code, strings.join(cmd, " "), out, err, code = 1)
	}
	return out
}

compiler_version :: proc(odin: string) -> string {
	out, _, _ := capture({odin, "version"})
	return strings.trim_space(out)
}

// First line of a small Linux status file, or "unknown" elsewhere.
system_value :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.allocator)
	return first_line(string(data)) if err == nil else "unknown"
}

cpu_model :: proc() -> string {
	data, _ := os.read_entire_file("/proc/cpuinfo", context.allocator)
	_, _, after := strings.partition(string(data), "model name")
	_, _, model := strings.partition(first_line(after), ":")
	return strings.trim_space(model) if model != "" else fmt.tprint(ODIN_ARCH)
}

// 1, 5 and 15 minute load; zeros where /proc is missing.
load_average :: proc() -> (load: [3]f64) {
	fields := strings.fields(system_value("/proc/loadavg"))
	if len(fields) >= 3 {
		for &value, i in load {
			value = number(fields[i])
		}
	}
	return
}

// ---- bench-vfs --------------------------------------------------------------

VFS_METRICS :: []string{
	"file_direct_ns", "file_vfs_warm_ns", "file_weave_ns", "job_direct_ns", "job_vfs_ns", "job_weave_ns",
	"asset_direct_ns", "asset_vfs_job_ns", "asset_weave_blocking_ns", "dup_direct_ns", "dup_vfs_cold_ns", "dup_weave_ns",
}

Vfs_Args :: struct {
	samples: int `args:"pos=0" usage:"Timed samples per revision (default 7)."`,
}

parse_vfs_args :: proc(args: []string) -> (opts: Vfs_Args, err: flags.Error) {
	opts.samples = 7
	err = flags.parse(&opts, args, .Unix)
	if err == nil && opts.samples < 1 {
		err = flags.Validation_Error{"samples must be at least 1."}
	}
	return
}

// WEAVE_BEFORE_ARCHIVE: earlier source to compare with. FF13_STUDIO: SDK checkout.
bench_vfs :: proc(args: []string) -> int {
	parsed, err := parse_vfs_args(args)
	if err != nil {
		handle_flag_error(Vfs_Args, err)
	}
	samples := parsed.samples
	perf := repo(".tools/perf")
	archive := env("WEAVE_BEFORE_ARCHIVE", join(perf, "before/project.tar.gz"))
	odin := bench_compiler()
	bench_build(odin, repo("benchmarks/vfs"), join(perf, "vfs-after"))

	revisions := []string{"after"}
	if os.is_file(archive) {
		src := join(perf, "vfs-before-src")
		os.remove_all(src)
		make_dir(src)
		must({"tar", "-xzf", archive, "-C", src, "--strip-components=1"}, "cannot unpack the before archive")
		make_dir(join(src, "benchmarks/vfs"))
		if err := os.copy_file(join(src, "benchmarks/vfs/main.odin"), repo("benchmarks/vfs/main.odin")); err != nil {
			die("cannot copy the benchmark source: %v", err)
		}
		// The benchmark imports the SDK through this relative path.
		link := join(perf, "ff13-studio")
		os.remove(link)
		if err := os.symlink(env("FF13_STUDIO", join(env("HOME"), "Development/Odin/ff13-studio")), link); err != nil {
			die("cannot link %s: %v", link, err)
		}
		bench_build(odin, join(src, "benchmarks/vfs"), join(perf, "vfs-before"))
		revisions = {"before", "after"}
	}

	for revision in revisions {
		bench_output({join(perf, fmt.tprintf("vfs-%s", revision))}, 90) // discarded warmup
	}
	raw := strings.builder_make()
	strings.write_string(&raw, "revision\trun\toutput\n")
	values: map[string][dynamic]f64 // "<revision> <metric>"
	for run_number in 1..=samples {
		for revision in revisions {
			line := strings.trim_space(bench_output({join(perf, fmt.tprintf("vfs-%s", revision))}, 90))
			fmt.sbprintfln(&raw, "%s\t%d\t%s", revision, run_number, line)
			fields := make(map[string]string)
			for field in strings.fields(line) {
				key, _, value := strings.partition(field, "=")
				fields[key] = value
			}
			for metric in VFS_METRICS {
				if metric not_in fields {
					die("missing %s in: %s", metric, line, code = 1)
				}
				key := fmt.aprintf("%s %s", revision, metric)
				list := values[key]
				append(&list, number(fields[metric]))
				values[key] = list
			}
		}
	}
	write_text(join(perf, "vfs-samples.tsv"), strings.to_string(raw))

	summary := strings.builder_make()
	strings.write_string(&summary, "# VFS comparative benchmark\n\n")
	strings.write_string(&summary, "Median wall time in nanoseconds. Raw lines and checksums: `vfs-samples.tsv`. One discarded warmup is run per revision. Source revisions alternate when a before archive is present. The benchmark exits on checksum mismatch.\n\n")
	fmt.sbprintfln(&summary, "| revision | %s |", strings.join(VFS_METRICS, " | "))
	fmt.sbprintfln(&summary, "|---|%s", strings.repeat("---:|", len(VFS_METRICS)))
	for revision in revisions {
		fmt.sbprintf(&summary, "| %s |", revision)
		for metric in VFS_METRICS {
			fmt.sbprintf(&summary, " %d |", int(median(values[fmt.tprintf("%s %s", revision, metric)][:])))
		}
		strings.write_byte(&summary, '\n')
	}
	path := join(perf, "vfs-summary.md")
	write_text(path, strings.to_string(summary))
	fmt.printfln("%s\n%s", path, strings.to_string(summary))
	return 0
}

// ---- bench-io ---------------------------------------------------------------

IO_OPERATIONS :: []string{"whole", "async_whole", "read_at", "literal", "pipe_roundtrip"}

Io_Args :: struct {
	before: string `args:"pos=0,required" usage:"Baseline benchmarks/io executable."`,
	after:  string `args:"pos=1,required" usage:"Candidate benchmarks/io executable."`,
	pairs:  int    `usage:"Alternating pairs to run (default 8)."`,
}

parse_io_args :: proc(args: []string) -> (parsed: Io_Args, err: flags.Error) {
	parsed.pairs = 8
	err = flags.parse(&parsed, args, .Unix)
	if err == nil && parsed.pairs < 1 {
		err = flags.Validation_Error{"--pairs must be at least 1."}
	}
	return
}

// Alternates two builds of benchmarks/io. CSV goes to stdout, medians to stderr.
bench_io :: proc(args: []string) -> int {
	parsed, err := parse_io_args(args)
	if err != nil {
		handle_flag_error(Io_Args, err)
	}
	names := [2]string{"before", "after"}
	programs := [2]string{absolute(parsed.before), absolute(parsed.after)}
	samples: [2]map[string][dynamic]f64

	fmt.println("pair,build,operation,ns_per_op")
	for pair in 0..<parsed.pairs {
		for turn in 0..<2 {
			build := turn if pair % 2 == 0 else 1 - turn
			output := bench_output({programs[build]}, 45)
			seen := 0
			rest := output
			for line in strings.split_lines_iterator(&rest) {
				fields := strings.fields(line)
				if len(fields) != 2 || !slice.contains(IO_OPERATIONS, fields[0]) ||
				   len(samples[build][fields[0]]) != pair || !(number(fields[1]) > 0) {
					die("unexpected benchmark line: %s", line, code = 1)
				}
				list := samples[build][fields[0]]
				append(&list, number(fields[1]))
				samples[build][fields[0]] = list
				seen += 1
				fmt.printfln("%d,%s,%s,%s", pair + 1, names[build], fields[0], fields[1])
			}
			if seen != len(IO_OPERATIONS) {
				die("missing operations in: %s", output, code = 1)
			}
		}
	}
	for operation in IO_OPERATIONS {
		before, after := median(samples[0][operation][:]), median(samples[1][operation][:])
		fmt.eprintfln("%-16s %10.1f → %10.1f ns/op   %7.2fx", operation, before, after, before / after)
	}
	return 0
}

// ---- bench-random-io --------------------------------------------------------

// Rotates the variants by one per pass and reverses every second pass.
pass_order :: proc(variants: []string, pass_number: int) -> []string {
	order := slice.clone(variants)
	slice.rotate_left(order, pass_number % len(order))
	if pass_number % 2 == 1 {
		slice.reverse(order)
	}
	return order
}

// PASSES (3) processes per variant, REPS (7, minimum 5) timed repetitions per process,
// OPS (65536) reads per repetition, VARIANTS comma list, SKIP_BUILD=1 reuses the binary.
bench_random_io :: proc() -> int {
	passes, reps, ops := env_int("PASSES", 3), env_int("REPS", 7), env_int("OPS", 65536)
	variants := strings.split(env("VARIANTS", "copy,copy_mapped,read_at,blocking_os32,file_pool_per_op,blocking_fs32,read_files_at32,native_at32"), ",")
	if reps < 5 {
		die("REPS must be at least 5")
	}
	out := repo(".tools/perf/random_io")
	binary := join(out, "bin", fmt.tprintf("random_io%s", EXE))
	data := join(out, "data")
	make_dir(data)
	odin := bench_compiler()
	if env("SKIP_BUILD") != "1" {
		bench_build(odin, repo("benchmarks/random_io"), binary)
	}

	stamp := utc_stamp()
	raw := strings.builder_make()
	strings.write_string(&raw, "pass\tvariant\trep\tops\tbytes\tns\tchecksum\texpected\tstatus\n")
	setup, problems: [dynamic]string
	// samples[variant][pass] holds the nanoseconds of each repetition.
	samples := make([][][dynamic]f64, len(variants))
	for &passes_of in samples {
		passes_of = make([][dynamic]f64, passes)
	}
	for p in 0..<passes {
		for variant in pass_order(variants, p) {
			v, _ := slice.linear_search(variants, variant)
			stdout, stderr, code := capture({
				binary, fmt.tprintf("-variant:%s", variant), fmt.tprintf("-ops:%d", ops), fmt.tprintf("-reps:%d", reps), fmt.tprintf("-dir:%s", data),
			}, 3600, repo_root)
			if code != 0 {
				append(&problems, fmt.aprintf("pass %d variant %s: exit %d: %s", p, variant, code, strings.trim_space(stderr)))
				continue
			}
			if p == 0 {
				rest := stdout
				for line in strings.split_lines_iterator(&rest) {
					if strings.has_prefix(line, "SETUP,") {
						append(&setup, line)
					}
				}
			}
			rows := records(stdout, "RESULT")
			if len(rows) != reps {
				append(&problems, fmt.aprintf("pass %d variant %s: got %d results, want %d", p, variant, len(rows), reps))
			}
			for r in rows {
				if r["status"] != "ok" || r["checksum"] != r["expected"] {
					append(&problems, fmt.aprintf("pass %d variant %s rep %s: checksum %s expected %s", p, variant, r["rep"], r["checksum"], r["expected"]))
				}
				append(&samples[v][p], number(r["ns"]))
				fmt.sbprintfln(&raw, "%d\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s", p, variant, r["rep"], r["ops"], r["bytes"], r["ns"], r["checksum"], r["expected"], r["status"])
			}
		}
	}
	raw_path := join(out, fmt.tprintf("raw-%s.tsv", stamp))
	write_text(raw_path, strings.to_string(raw))

	all := make([][]f64, len(variants))
	base := math.nan_f64()
	for variant, v in variants {
		joined: [dynamic]f64
		for list in samples[v] {
			append(&joined, ..list[:])
		}
		all[v] = joined[:]
		if variant == "copy" {
			base = median(all[v])
		}
	}

	load := load_average()
	mib := f64(ops) * 4096 / (1 << 20)
	s := strings.builder_make()
	fmt.sbprintfln(&s, "# random_io summary %s\n", stamp)
	fmt.sbprintfln(&s, "- Compiler: `%s` at `%s`, built with `-o:speed`", compiler_version(odin), odin)
	fmt.sbprintfln(&s, "- Host: %s (%d logical CPUs), %v %s", cpu_model(), os.get_processor_core_count(), ODIN_OS, system_value("/proc/sys/kernel/osrelease"))
	fmt.sbprintfln(&s, "- Load average at end of run (1/5/15 min): %.2f / %.2f / %.2f; other work on the machine adds noise, see the spread columns", load[0], load[1], load[2])
	fmt.sbprintfln(&s, "- Ops per rep: %d reads of 4096 bytes (%.0f MiB), warm; %d timed reps per process after one untimed warm pass; %d processes per variant, order alternating", ops, mib, reps, passes)
	strings.write_string(&s, "- Checksum: every byte of every read is folded into a four-lane hash; each rep must equal the expected value from the in-memory copy.\n\n## Setup (not timed)\n\n")
	for line in setup {
		fmt.sbprintfln(&s, "- `%s`", line)
	}
	strings.write_string(&s, "\n## Execution, median over all timed reps\n\n")
	strings.write_string(&s, "| Variant | Samples | Median ms/rep | Median ns/op | MiB/s | vs copy | min ms | max ms |\n|---|---:|---:|---:|---:|---:|---:|---:|\n")
	for variant, v in variants {
		if len(all[v]) == 0 {
			fmt.sbprintfln(&s, "| %s | 0 | - | - | - | - | - | - |", variant)
			continue
		}
		mid := median(all[v])
		ratio := "-" if math.is_nan(base) else fmt.tprintf("%.2fx", mid / base)
		fmt.sbprintfln(&s, "| %s | %d | %.3f | %.1f | %.0f | %s | %.3f | %.3f |", variant, len(all[v]), mid / 1e6, mid / f64(ops),
			mib / (mid / 1e9), ratio, slice.min(all[v]) / 1e6, slice.max(all[v]) / 1e6)
	}
	strings.write_string(&s, "\n## Per-process medians (ms per rep)\n\n| Variant |")
	for p in 0..<passes {
		fmt.sbprintf(&s, " pass %d |", p)
	}
	fmt.sbprintfln(&s, "\n|---|%s", strings.repeat("---:|", passes))
	for variant, v in variants {
		fmt.sbprintf(&s, "| %s |", variant)
		for list in samples[v] {
			cell := fmt.tprintf("%.3f", median(list[:]) / 1e6) if len(list) == reps else "-"
			fmt.sbprintf(&s, " %s |", cell)
		}
		strings.write_byte(&s, '\n')
	}
	strings.write_string(&s, "\n## Checksum status\n\n")
	strings.write_string(&s, "All repetitions matched the expected checksum.\n" if len(problems) == 0 else "FAILURES:\n")
	for problem in problems {
		fmt.sbprintfln(&s, "- %s", problem)
	}
	fmt.sbprintfln(&s, "\nRaw data: `%s`", raw_path)

	write_text(join(out, fmt.tprintf("summary-%s.md", stamp)), strings.to_string(s))
	write_text(join(out, "summary-latest.md"), strings.to_string(s))
	fmt.println(strings.to_string(s))
	return 1 if len(problems) > 0 else 0
}

// ---- bench-scaling ----------------------------------------------------------

SCALING_WINDOW       :: 128
SCALING_SLOTS        :: []int{256, 4096}
SCALING_WORKERS      :: []int{1, 2, 4, 8}
// Work per job, measured with 4096 slots and 1 or 4 workers.
SCALING_ROUNDS       :: []int{64, 1024, 4096}
SCALING_WORK_WORKERS :: []int{1, 4}

Scaling_Config :: struct {
	workers, slots, rounds: int,
}

Usage :: struct {
	user, system:           f64, // seconds
	voluntary, involuntary: int, // context switches
}

Scaling_Sample :: struct {
	ns_per_job, cpu_ns, system_share, switches, load: [dynamic]f64,
}

children_usage :: proc() -> (usage: Usage) {
	when ODIN_OS != .Windows {
		r: posix.rusage
		posix.getrusage(.CHILDREN, &r)
		usage.user = f64(r.ru_utime.tv_sec) + f64(r.ru_utime.tv_usec) / 1e6
		usage.system = f64(r.ru_stime.tv_sec) + f64(r.ru_stime.tv_usec) / 1e6
		usage.voluntary, usage.involuntary = int(r.ru_nvcsw), int(r.ru_nivcsw)
	}
	return
}

// REPS (6) measured passes, SAMPLES (7, at most 31) batches per process, JOBS (20000) per
// batch, AFFINITY taskset CPU list, SKIP_BUILD reuses the binary, OUT_DIR output directory.
bench_scaling :: proc() -> int {
	if ODIN_OS == .Windows {
		die("bench-scaling needs getrusage, which Windows lacks")
	}
	reps, samples, jobs := env_int("REPS", 6), env_int("SAMPLES", 7), env_int("JOBS", 20000)
	affinity := env("AFFINITY")
	if samples > 31 {
		die("SAMPLES must be in 1..31")
	}
	if affinity != "" {
		require_programs("taskset")
	}
	odin := bench_compiler()
	out := env("OUT_DIR", repo("benchmarks/scaling/out"))
	make_dir(out)
	out = absolute(out)
	make_dir(join(out, "logs"))

	tree := join(out, "trees/current")
	tree_sha, scheduler_sha := scaling_snapshot(tree)
	binary := join(out, "bin/scaling-current")
	if env("SKIP_BUILD") == "" || !os.exists(binary) {
		bench_build(odin, join(tree, "benchmarks/scaling"), binary)
	}

	configs: [dynamic]Scaling_Config
	for slots in SCALING_SLOTS {
		for workers in SCALING_WORKERS {
			append(&configs, Scaling_Config{workers, slots, 0})
		}
	}
	for workers in SCALING_WORK_WORKERS {
		for rounds in SCALING_ROUNDS {
			append(&configs, Scaling_Config{workers, 4096, rounds})
		}
	}

	stamp := utc_stamp()
	raw := strings.builder_make()
	strings.write_string(&raw, "pass\trep\tvariant\tworkers\tmax_tasks\trounds\tkind\tindex\tns\tns_per_job\tchecksum\tchecksum_ok\tjobs\twindow\tutime_s\tstime_s\tnvcsw\tnivcsw\twall_s\tload1_before\tload1_after\taffinity\treturncode\n")
	measured: map[Scaling_Config]Scaling_Sample
	for rep in -1..<reps {
		label := "warmup" if rep < 0 else "measured"
		for config in configs {
			cmd := []string{
				"taskset", "-c", affinity,
				binary, "-variant:current", fmt.tprintf("-workers:%d", config.workers), fmt.tprintf("-max-tasks:%d", config.slots),
				fmt.tprintf("-jobs:%d", jobs), fmt.tprintf("-window:%d", SCALING_WINDOW), fmt.tprintf("-rounds:%d", config.rounds),
				fmt.tprintf("-samples:%d", samples),
			}
			if affinity == "" {
				cmd = cmd[3:]
			}
			load_before, before, start := load_average()[0], children_usage(), time.tick_now()
			output := bench_output(cmd, 300)
			wall := time.duration_seconds(time.tick_since(start))
			after, load_after := children_usage(), load_average()[0]
			user, system := after.user - before.user, after.system - before.system
			voluntary, involuntary := after.voluntary - before.voluntary, after.involuntary - before.involuntary
			if len(records(output, "SUMMARY")) == 0 {
				die("no SUMMARY line from: %s\n%s", strings.join(cmd, " "), output, code = 1)
			}

			sample := measured[config]
			for b in records(output, "BATCH") {
				if b["checksum_ok"] != "true" {
					die("checksum mismatch: %s", strings.join(cmd, " "), code = 1)
				}
				if b["kind"] == "timed" {
					append(&sample.ns_per_job, number(b["ns_per_job"]))
				}
				fmt.sbprintf(&raw, "%s\t%d\tcurrent\t%d\t%d\t%d\t", label, rep, config.workers, config.slots, config.rounds)
				fmt.sbprintf(&raw, "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t", b["kind"], b["index"], b["ns"], b["ns_per_job"], b["checksum"], b["checksum_ok"], b["jobs"], b["window"])
				fmt.sbprintfln(&raw, "%.4f\t%.4f\t%d\t%d\t%.4f\t%.2f\t%.2f\t%s\t0", user, system, voluntary, involuntary, wall, load_before, load_after, affinity if affinity != "" else "none")
			}
			if rep < 0 {
				continue
			}
			// Each process also runs one untimed warm batch.
			batches, cpu := f64(samples + 1), user + system
			append(&sample.cpu_ns, cpu * 1e9 / (f64(jobs) * batches))
			append(&sample.system_share, system / cpu if cpu > 0 else 0)
			append(&sample.switches, f64(voluntary + involuntary) / batches)
			append(&sample.load, load_before)
			measured[config] = sample
		}
		fmt.eprintfln("done pass %s %d", label, rep)
	}
	raw_path := join(out, fmt.tprintf("logs/raw-%s.tsv", stamp))
	write_text(raw_path, strings.to_string(raw))

	s := strings.builder_make()
	fmt.sbprintfln(&s, "# Scaling benchmark summary (%s)\n\n## Provenance\n", stamp)
	fmt.sbprintfln(&s, "- scheduler.odin sha256: `%s`", scheduler_sha)
	fmt.sbprintfln(&s, "- package tree combined sha256: `%s`", tree_sha)
	fmt.sbprintfln(&s, "- binary sha256 (scaling-current): `%s`", sha256_file(binary))
	fmt.sbprintfln(&s, "- Odin: `%s` (%s)", odin, compiler_version(odin))
	fmt.sbprintfln(&s, "- jobs/batch=%d, window=%d, samples/process=%d (+1 untimed warm batch), measured passes=%d, discarded warmup passes=1", jobs, SCALING_WINDOW, samples, reps)
	fmt.sbprintfln(&s, "- affinity: %s; governor: %s; cpus: %d", affinity if affinity != "" else "none",
		system_value("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor"), os.get_processor_core_count())
	fmt.sbprintfln(&s, "- raw log: `%s`\n", raw_path)
	write_scaling_tables(&s, measured)
	strings.write_string(&s, SCALING_CAVEATS)

	path := join(out, fmt.tprintf("summary-%s.md", stamp))
	write_text(path, strings.to_string(s))
	write_text(join(out, "summary-latest.md"), strings.to_string(s))
	fmt.println(path)
	return 0
}

// Copies the root package, the packages it imports and the benchmark into a clean tree, and
// hashes the manifest.
scaling_snapshot :: proc(tree: string) -> (tree_sha, scheduler_sha: string) {
	os.remove_all(tree)
	files: [dynamic]string
	append(&files, "benchmarks/scaling/main.odin")
	for dir in ([]string{"", "common", "fsmodel", "memory"}) {
		for suffix in ([]string{".odin", ".asm"}) {
			for path in files_in(repo(dir), suffix = suffix) {
				append(&files, join(dir, os.base(path)))
			}
		}
	}
	slice.sort(files[:])
	manifest := strings.builder_make()
	for file in files {
		make_dir(os.dir(join(tree, file)))
		if err := os.copy_file(join(tree, file), repo(file)); err != nil {
			die("snapshot copy failed: %s: %v", file, err)
		}
		sha := sha256_file(join(tree, file))
		fmt.sbprintf(&manifest, "%s %s\n", file, sha)
		if file == "scheduler.odin" {
			scheduler_sha = sha
		}
	}
	return sha256_hex(strings.to_string(manifest)), scheduler_sha
}

write_scaling_tables :: proc(s: ^strings.Builder, measured: map[Scaling_Config]Scaling_Sample) {
	jobs_per_second :: proc(measured: map[Scaling_Config]Scaling_Sample, config: Scaling_Config) -> f64 {
		rates: [dynamic]f64
		for ns in measured[config].ns_per_job {
			append(&rates, 1e9 / ns)
		}
		return median(rates[:])
	}

	strings.write_string(s, "## Warm typed fanout, rounds=0 (median ns/job; spread = IQR over timed batches)\n\n")
	strings.write_string(s, "| max_tasks | workers | ns/job | jobs/s | CPU ns/job | sys frac | ctx/batch | load1 |\n|---|---|---|---|---|---|---|---|\n")
	for slots in SCALING_SLOTS {
		for workers in SCALING_WORKERS {
			m := measured[{workers, slots, 0}]
			ns, spread := median(m.ns_per_job[:]), ""
			if len(m.ns_per_job) > 1 {
				q1, q3 := quartiles(m.ns_per_job[:])
				spread = fmt.tprintf("%.1f-%.1f", q1, q3)
			}
			fmt.sbprintfln(s, "| %d | %d | %.1f (%s) | %s | %.1f | %.3f | %.1f | %.2f |", slots, workers, ns, spread, commas(1e9 / ns),
				median(m.cpu_ns[:]), median(m.system_share[:]), median(m.switches[:]), median(m.load[:]))
		}
	}

	strings.write_string(s, "\n## Worker scaling vs 1 worker (median jobs/s ratio)\n\n| max_tasks | 2w/1w | 4w/1w | 8w/1w | 8w/4w |\n|---|---|---|---|---|\n")
	for slots in SCALING_SLOTS {
		rate: [4]f64
		for workers, i in SCALING_WORKERS {
			rate[i] = jobs_per_second(measured, {workers, slots, 0})
		}
		fmt.sbprintfln(s, "| %d | %.2f | %.2f | %.2f | %.2f |", slots, rate[1] / rate[0], rate[2] / rate[0], rate[3] / rate[0], rate[3] / rate[2])
	}

	strings.write_string(s, "\n## Work granularity: throughput at 1 and 4 workers (max_tasks 4096)\n\n")
	strings.write_string(s, "`rounds` is synthetic dependent-chain work per job; rounds=0 matches the table above.\n\n| workers | rounds | ns/job | jobs/s | 4w/1w |\n|---|---|---|---|---|\n")
	for rounds in ([]int{0, 64, 1024, 4096}) {
		for workers in SCALING_WORK_WORKERS {
			ns, scale := median(measured[{workers, 4096, rounds}].ns_per_job[:]), ""
			if workers == 4 {
				scale = fmt.tprintf("%.2f", jobs_per_second(measured, {4, 4096, rounds}) / jobs_per_second(measured, {1, 4096, rounds}))
			}
			fmt.sbprintfln(s, "| %d | %d | %.1f | %s | %s |", workers, rounds, ns, commas(1e9 / ns), scale)
		}
	}
}

SCALING_CAVEATS :: `
## Caveats

- Shared machine: other processes may run during measurement. loadavg is recorded per row. Results are relative evidence, not absolute.
- CPU ns/job uses process utime+stime across all threads, so it includes spinning in the dispatch path.
- ` + "`ctx/batch`" + ` counts voluntary plus involuntary context switches of the whole process per batch. It is kernel-side evidence for parking/waking, not a direct sleep counter.
- Synthetic no-op-style jobs only; the workload issues no cancellations.
`
