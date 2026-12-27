package main

// Scaling benchmark: warm, typed async fanout spawn/join through a bounded
// sliding window. Synthetic no-op-style jobs only. One process runs one
// configuration: a single run() that contains one untimed warmup batch followed
// by `samples` timed batches. Runtime startup and teardown happen outside the
// timed region. Every batch's checksum is compared to a serial reference, so a
// wrong result fails the process with a nonzero exit.
//
// Usage (one configuration per process):
//   main -variant:after -workers:4 -max-tasks:256 -jobs:20000 -window:128 -rounds:0 -samples:7
// Output: one CSV line per batch, then one SUMMARY line with the median.

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import w "../.."

MAX_SAMPLES :: 32
WINDOW_MAX :: 128

Config :: struct {
	variant:   string,
	workers:   int,
	max_tasks: int,
	jobs:      int,
	window:    int,
	rounds:    int, // synthetic CPU work per job (0 = pure no-op style)
	samples:   int,
}

g_cfg: Config
g_expected: u64
// Index 0 is the warmup batch and is never reported in the median.
g_batch_ns: [MAX_SAMPLES]i64
g_batch_sum: [MAX_SAMPLES]u64
g_batches_done: int

// Pure function of x and rounds. Jobs read g_cfg, which is written only before run().
mix_rounds :: proc(x: u64, rounds: int) -> u64 {
	h := x*0x9E3779B97F4A7C15 + 0x632BE59BD9B4E019
	for _ in 0..<rounds {
		h ~= h >> 33
		h *= 0xFF51AFD7ED558CCD
	}
	return h
}

fanout_job :: proc(x: u64) -> u64 {
	return mix_rounds(x, g_cfg.rounds)
}

// Bounded sliding window: at most `window` futures are in flight. The oldest is
// awaited before a new one is spawned once the window is full.
run_batch :: proc(jobs, window: int) -> (sum: u64, err: w.Error) {
	ring: [WINDOW_MAX]w.Future(u64)
	head, pending := 0, 0
	for i in 0..<jobs {
		if pending == window {
			v, e := w.await(ring[head])
			if e != .None { return sum, e }
			sum += v
			head = (head + 1) % window
			pending -= 1
		}
		ring[(head + pending) % window] = w.async(fanout_job, u64(i))
		pending += 1
	}
	for pending > 0 {
		v, e := w.await(ring[head])
		if e != .None { return sum, e }
		sum += v
		head = (head + 1) % window
		pending -= 1
	}
	return sum, .None
}

bench_app :: proc() -> w.Error {
	for b in 0..=g_cfg.samples {
		start := time.tick_now()
		sum, err := run_batch(g_cfg.jobs, g_cfg.window)
		elapsed := time.tick_diff(start, time.tick_now())
		if err != .None { return err }
		if sum != g_expected { return .Invalid }
		g_batch_ns[b] = time.duration_nanoseconds(elapsed)
		g_batch_sum[b] = sum
		g_batches_done = b + 1
	}
	return .None
}

parse_int_arg :: proc(v: string, lo, hi: int, name: string) -> (int, bool) {
	n, ok := strconv.parse_int(v, 10)
	if !ok || n < lo || n > hi {
		fmt.eprintfln("invalid -%s:%s (want %d..%d)", name, v, lo, hi)
		return 0, false
	}
	return n, true
}

main :: proc() {
	cfg := Config{variant = "unset", workers = 1, max_tasks = 4096, jobs = 20000, window = WINDOW_MAX, rounds = 0, samples = 7}
	for arg in os.args[1:] {
		key, _, val := strings.partition(strings.trim_prefix(arg, "-"), ":")
		ok := true
		switch key {
		case "variant":   cfg.variant = val
		case "workers":   cfg.workers, ok = parse_int_arg(val, 1, 64, key)
		case "max-tasks": cfg.max_tasks, ok = parse_int_arg(val, 2, 1 << 20, key)
		case "jobs":      cfg.jobs, ok = parse_int_arg(val, 1, 1 << 24, key)
		case "window":    cfg.window, ok = parse_int_arg(val, 1, WINDOW_MAX, key)
		case "rounds":    cfg.rounds, ok = parse_int_arg(val, 0, 1 << 20, key)
		case "samples":   cfg.samples, ok = parse_int_arg(val, 1, MAX_SAMPLES-1, key)
		case:
			fmt.eprintfln("unknown argument: %s", arg)
			os.exit(2)
		}
		if !ok { os.exit(2) }
	}
	if cfg.window > cfg.max_tasks/2 {
		// Keep slots available for the root task and any transient bookkeeping.
		fmt.eprintfln("window %d exceeds max_tasks/2 for max_tasks %d", cfg.window, cfg.max_tasks)
		os.exit(2)
	}
	g_cfg = cfg

	// Serial reference checksum, computed outside any timed region.
	for i in 0..<cfg.jobs { g_expected += mix_rounds(u64(i), cfg.rounds) }

	err := w.run(bench_app, w.Options{workers = cfg.workers, max_tasks = cfg.max_tasks})
	if err != .None {
		fmt.eprintfln("run failed: %v (batches completed: %d)", err, g_batches_done)
		os.exit(1)
	}

	timed := make([]i64, cfg.samples)
	defer delete(timed)
	for b in 0..=cfg.samples {
		kind := "timed"
		if b == 0 { kind = "warm" } else { timed[b-1] = g_batch_ns[b] }
		ns_per_job := f64(g_batch_ns[b]) / f64(cfg.jobs)
		fmt.printfln("BATCH,variant=%s,workers=%d,max_tasks=%d,window=%d,rounds=%d,jobs=%d,kind=%s,index=%d,ns=%d,ns_per_job=%.1f,checksum=%d,checksum_ok=%t",
			cfg.variant, cfg.workers, cfg.max_tasks, cfg.window, cfg.rounds, cfg.jobs, kind, b, g_batch_ns[b], ns_per_job, g_batch_sum[b], g_batch_sum[b] == g_expected)
	}
	slice.sort(timed)
	median_ns := timed[len(timed)/2]
	if len(timed)%2 == 0 { median_ns = (timed[len(timed)/2-1] + timed[len(timed)/2]) / 2 }
	fmt.printfln("SUMMARY,variant=%s,workers=%d,max_tasks=%d,window=%d,rounds=%d,jobs=%d,samples=%d,median_ns=%d,median_ns_per_job=%.1f,jobs_per_s=%.0f",
		cfg.variant, cfg.workers, cfg.max_tasks, cfg.window, cfg.rounds, cfg.jobs, cfg.samples, median_ns,
		f64(median_ns)/f64(cfg.jobs), f64(cfg.jobs)*1e9/f64(median_ns))
}
