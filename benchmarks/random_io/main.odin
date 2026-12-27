package random_io

// Warm random 4 KiB reads from a deterministic 33 MiB packed file indexed as 64 virtual entries.
// One process runs one variant. See README.md for the variant list and how to reproduce.
//
// Every variant reads the same offset stream in the same order and folds every returned byte into a
// four-lane hash. Each repetition must equal the expected value computed from the heap copy of the
// file. Setup (fixture write, reference load, stream, container mount, runtime start, file open) is
// outside the timed region. A warm pass runs first and is not reported.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import cf "../../containerfs"
import w "../.."

ENTRY_COUNT :: 64
ENTRY_SIZE  :: 528 * 1024               // 540672 bytes per virtual entry
PACKED_SIZE :: ENTRY_COUNT * ENTRY_SIZE // 34603008 bytes = 33 MiB
READ_SIZE   :: 4096
BATCH       :: 32
SEED        :: u64(0x5745415645494f31)  // changing it changes every byte and every offset
PRIME       :: u64(0x100000001B3)
GOLDEN      :: u64(0x9E3779B97F4A7C15)
LANE_SEED   :: [4]u64{1, 2, 3, 4}

Variant :: enum {
	Copy,
	Copy_Mapped,
	Read_At,
	Blocking_OS_32,
	File_Pool_Per_Op,
	Blocking_FS_32,
	Read_Files_At_32,
	Native_At_32,
}

variant_name :: proc(v: Variant) -> string {
	switch v {
	case .Copy:             return "copy"
	case .Copy_Mapped:      return "copy_mapped"
	case .Read_At:          return "read_at"
	case .Blocking_OS_32:   return "blocking_os32"
	case .File_Pool_Per_Op: return "file_pool_per_op"
	case .Blocking_FS_32:   return "blocking_fs32"
	case .Native_At_32:     return "native_at32"
	case .Read_Files_At_32: return "read_files_at32"
	}
	return ""
}

parse_variant :: proc(s: string) -> (Variant, bool) {
	for v in Variant {
		if variant_name(v) == s do return v, true
	}
	return .Copy, false
}

is_host :: proc(v: Variant) -> bool {
	return v == .Copy || v == .Copy_Mapped
}

Config :: struct {
	variant: Variant,
	ops:     int,
	reps:    int,
	dir:     string,
}

App :: struct {
	cfg:      Config,
	path:     string,
	fs:       w.FS,
	abs:      []i64,          // absolute offset in the packed file, per op
	reqs:     []w.Read_Range, // path, offset within the entry, and dst slot (op % BATCH), per op
	results:  []w.Transfer,   // BATCH
	ref:      []u8,
	dst:      []u8,           // BATCH*READ_SIZE, 8-byte aligned
	expected: [4]u64,
	failed:   string,
}

Fs_Batch :: struct {
	fs:   w.FS,
	reqs: []w.Read_Range,
}

Batch_Arg :: struct {
	handle: ^os.File,
	abs:    []i64,
	buf:    []u8,
}

splitmix :: proc(s: ^u64) -> u64 {
	s^ += GOLDEN
	z := s^
	z = (z ~ (z >> 30)) * u64(0xBF58476D1CE4E5B9)
	z = (z ~ (z >> 27)) * u64(0x94D049BB133111EB)
	return z ~ (z >> 31)
}

fill_packed :: proc(buf: []u8) {
	for block := 0; block < len(buf)/8; block += 1 {
		s := SEED + u64(block)*GOLDEN
		v := splitmix(&s)
		for k in 0..<8 do buf[block*8+k] = u8(v >> uint(8*k))
	}
}

make_stream :: proc(ops: int) -> []i64 {
	abs := make([]i64, ops)
	s := SEED ~ 0xC0FFEE
	for i in 0..<ops {
		r := splitmix(&s)
		entry := i64(r % ENTRY_COUNT)
		within := i64((r >> 20) % u64(ENTRY_SIZE-READ_SIZE+1))
		abs[i] = entry*ENTRY_SIZE + within
	}
	return abs
}

// hash_block folds one 4 KiB block into four independent lanes. Every byte contributes.
hash_block :: proc(lanes: ^[4]u64, block: []u8) {
	words := mem.slice_data_cast([]u64, block)
	for i := 0; i < len(words); i += 4 {
		lanes[0] = (lanes[0] ~ words[i])   * PRIME
		lanes[1] = (lanes[1] ~ words[i+1]) * PRIME
		lanes[2] = (lanes[2] ~ words[i+2]) * PRIME
		lanes[3] = (lanes[3] ~ words[i+3]) * PRIME
	}
}

fold_lanes :: proc(lanes: [4]u64) -> u64 {
	x := lanes[0]
	x = (x ~ lanes[1]) * PRIME
	x = (x ~ lanes[2]) * PRIME
	x = (x ~ lanes[3]) * PRIME
	return x
}

// ---- Host variants: no runtime, no pool ----------------------------------------------------------

// copy: heap copy of the whole file, read with the same stream.
run_copy :: proc(ref: []u8, abs: []i64, dst: []u8) -> ([4]u64, time.Duration) {
	lanes := LANE_SEED
	start := time.tick_now()
	for off in abs {
		copy(dst[:READ_SIZE], ref[off:off+READ_SIZE])
		hash_block(&lanes, dst[:READ_SIZE])
	}
	return lanes, time.tick_diff(start, time.tick_now())
}

// copy_mapped: the same stream through the container's direct read_at, on the mapped file. No pool.
run_copy_mapped :: proc(fs: w.FS, reqs: []w.Read_Range, dst: []u8) -> ([4]u64, time.Duration, bool) {
	lanes := LANE_SEED
	start := time.tick_now()
	for r in reqs {
		t := fs.read_at(fs.data, r.path, dst[:READ_SIZE], r.offset)
		if t.err != .None || t.n != READ_SIZE do return lanes, 0, false
		hash_block(&lanes, dst[:READ_SIZE])
	}
	return lanes, time.tick_diff(start, time.tick_now()), true
}

// ---- Runtime variants: called inside w.run ---------------------------------------------------------

// read_at: w.read_at on one already-open File. One blocking-pool trip per read.
run_read_at :: proc(f: ^w.File, abs: []i64, dst: []u8) -> ([4]u64, time.Duration, bool) {
	lanes := LANE_SEED
	start := time.tick_now()
	for off in abs {
		t := w.read_at(f, dst[:READ_SIZE], off)
		if t.err != .None || t.n != READ_SIZE do return lanes, 0, false
		hash_block(&lanes, dst[:READ_SIZE])
	}
	return lanes, time.tick_diff(start, time.tick_now()), true
}

// blocking_os32: one w.blocking job per 32 reads; the job loops os.read_at on one handle.
batch_os_read :: proc(a: Batch_Arg) -> bool {
	for i in 0..<len(a.abs) {
		n, err := os.read_at(a.handle, a.buf[i*READ_SIZE:(i+1)*READ_SIZE], a.abs[i])
		if err != nil || n != READ_SIZE do return false
	}
	return true
}

run_blocking_os32 :: proc(handle: ^os.File, abs: []i64, dst: []u8) -> ([4]u64, time.Duration, bool) {
	lanes := LANE_SEED
	start := time.tick_now()
	for base := 0; base < len(abs); base += BATCH {
		end := min(base+BATCH, len(abs))
		n := end - base
		ok, err := w.blocking(batch_os_read, Batch_Arg{handle = handle, abs = abs[base:end], buf = dst[:n*READ_SIZE]})
		if err != .None || !ok do return lanes, 0, false
		for i in 0..<n do hash_block(&lanes, dst[i*READ_SIZE:(i+1)*READ_SIZE])
	}
	return lanes, time.tick_diff(start, time.tick_now()), true
}

// file_pool_per_op: w.read_file_at with the mapped FS. One blocking-pool trip per read.
run_file_pool_per_op :: proc(fs: w.FS, reqs: []w.Read_Range, dst: []u8) -> ([4]u64, time.Duration, bool) {
	lanes := LANE_SEED
	start := time.tick_now()
	for r in reqs {
		t := w.read_file_at(r.path, dst[:READ_SIZE], r.offset, fs)
		if t.err != .None || t.n != READ_SIZE do return lanes, 0, false
		hash_block(&lanes, dst[:READ_SIZE])
	}
	return lanes, time.tick_diff(start, time.tick_now()), true
}

// blocking_fs32: control for the batch. One w.blocking job per 32 requests; the job loops
// fs.read_at(fs.data, path, dst, offset) in order, the same positional work as read_files_at.
fs_batch_read :: proc(a: Fs_Batch) -> bool {
	for r in a.reqs {
		t := a.fs.read_at(a.fs.data, r.path, r.dst, r.offset)
		if t.err != .None || t.n != READ_SIZE do return false
	}
	return true
}

run_blocking_fs32 :: proc(fs: w.FS, reqs: []w.Read_Range, dst: []u8) -> ([4]u64, time.Duration, bool) {
	lanes := LANE_SEED
	start := time.tick_now()
	for base := 0; base < len(reqs); base += BATCH {
		end := min(base+BATCH, len(reqs))
		n := end - base
		ok, err := w.blocking(fs_batch_read, Fs_Batch{fs = fs, reqs = reqs[base:end]})
		if err != .None || !ok do return lanes, 0, false
		for i in 0..<n do hash_block(&lanes, dst[i*READ_SIZE:(i+1)*READ_SIZE])
	}
	return lanes, time.tick_diff(start, time.tick_now()), true
}

// read_files_at32: the public batch API, w.read_files_at, 32 requests per call, one pool trip each.
run_read_files_at32 :: proc(fs: w.FS, reqs: []w.Read_Range, results: []w.Transfer, dst: []u8) -> ([4]u64, time.Duration, bool) {
	lanes := LANE_SEED
	start := time.tick_now()
	for base := 0; base < len(reqs); base += BATCH {
		end := min(base+BATCH, len(reqs))
		n := end - base
		completed, err := w.read_files_at(reqs[base:end], results[:n], fs)
		if err != .None || completed != n do return lanes, 0, false
		for i in 0..<n {
			if results[i].err != .None || results[i].n != READ_SIZE do return lanes, 0, false
		}
		for i in 0..<n do hash_block(&lanes, dst[i*READ_SIZE:(i+1)*READ_SIZE])
	}
	return lanes, time.tick_diff(start, time.tick_now()), true
}

// app runs inside w.run. Setup happens here, before the first timed pass.
app :: proc(d: ^App) -> w.Error {
	setup_start := time.tick_now()
	f: w.File
	handle: ^os.File
	if d.cfg.variant == .Read_At || d.cfg.variant == .Blocking_OS_32 {
		opened, open_err := w.open_file(d.path)
		if open_err != .None {
			d.failed = "open failed"
			return .None
		}
		f = opened
		handle = opened.handle
	}
	defer w.close_file(&f)
	dst1 := d.dst[:READ_SIZE]
	setup_ns := time.tick_diff(setup_start, time.tick_now())
	fmt.printfln("SETUP,variant=%s,runtime_setup_ns=%d", variant_name(d.cfg.variant), i64(setup_ns))

	// Warm pass, not reported. It primes the page cache for every entry the stream touches.
	for rep := 0; rep <= d.cfg.reps; rep += 1 {
		lanes: [4]u64
		dur: time.Duration
		ok := true
		switch d.cfg.variant {
		case .Copy, .Copy_Mapped:
			d.failed = "host variant inside runtime"
			return .None
		case .Read_At:
			lanes, dur, ok = run_read_at(&f, d.abs, dst1)
		case .Blocking_OS_32:
			lanes, dur, ok = run_blocking_os32(handle, d.abs, d.dst)
		case .File_Pool_Per_Op:
			lanes, dur, ok = run_file_pool_per_op(d.fs, d.reqs, dst1)
		case .Blocking_FS_32:
			lanes, dur, ok = run_blocking_fs32(d.fs, d.reqs, d.dst)
		case .Read_Files_At_32, .Native_At_32:
			lanes, dur, ok = run_read_files_at32(d.fs, d.reqs, d.results, d.dst)
		}
		if !ok {
			d.failed = "read failed"
			return .None
		}
		if rep == 0 do continue
		if !report_rep(d.cfg.variant, rep, len(d.abs), lanes, dur, d.expected) {
			d.failed = "checksum mismatch"
			return .None
		}
	}
	return .None
}

// report_rep prints one RESULT line and reports whether the checksum matches the expected value.
report_rep :: proc(v: Variant, rep, ops: int, lanes: [4]u64, dur: time.Duration, expected: [4]u64) -> bool {
	sum := fold_lanes(lanes)
	exp := fold_lanes(expected)
	status := "ok"
	if sum != exp do status = "MISMATCH"
	fmt.printfln("RESULT,variant=%s,rep=%d,ops=%d,bytes=%d,ns=%d,checksum=%016x,expected=%016x,status=%s",
		variant_name(v), rep, ops, ops*READ_SIZE, i64(dur), sum, exp, status)
	return sum == exp
}

parse_config :: proc() -> (cfg: Config, ok: bool) {
	cfg = Config{variant = .Copy, ops = 65536, reps = 7, dir = ".tools/perf/random_io"}
	ok = true
	for arg in os.args[1:] {
		switch {
		case strings.has_prefix(arg, "-variant:"):
			v, parsed := parse_variant(arg[len("-variant:"):])
			cfg.variant = v
			ok = ok && parsed
		case strings.has_prefix(arg, "-ops:"):
			n, parsed := strconv.parse_int(arg[len("-ops:"):])
			cfg.ops = n
			ok = ok && parsed && cfg.ops > 0
		case strings.has_prefix(arg, "-reps:"):
			n, parsed := strconv.parse_int(arg[len("-reps:"):])
			cfg.reps = n
			ok = ok && parsed && cfg.reps >= 5
		case strings.has_prefix(arg, "-dir:"):
			cfg.dir = arg[len("-dir:"):]
		case:
			ok = false
		}
	}
	return
}

usage :: proc() {
	fmt.eprintln("usage: random_io -variant:copy|copy_mapped|read_at|blocking_os32|file_pool_per_op|blocking_fs32|read_files_at32|native_at32 [-ops:N] [-reps:N>=5] [-dir:PATH]")
	os.exit(2)
}

main :: proc() {
	cfg, ok := parse_config()
	if !ok do usage()

	// Setup, outside every timed region.
	setup_start := time.tick_now()
	_ = os.make_directory(cfg.dir)
	path, _ := strings.concatenate({cfg.dir, "/packed.bin"})
	packed := make([]u8, PACKED_SIZE)
	defer delete(packed)
	fill_packed(packed)
	if err := os.write_entire_file(path, packed); err != nil {
		fmt.eprintln("fixture write failed")
		os.exit(1)
	}
	ref, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil || len(ref) != PACKED_SIZE {
		fmt.eprintln("fixture readback failed")
		os.exit(1)
	}
	defer delete(ref)

	abs := make_stream(cfg.ops)
	defer delete(abs)
	dst := make([]u64, BATCH*READ_SIZE/8)
	defer delete(dst)
	dst_bytes := mem.slice_data_cast([]u8, dst)
	dst1 := dst_bytes[:READ_SIZE]

	expected_lanes, _ := run_copy(ref, abs, dst_bytes)

	entry_paths := make([]string, ENTRY_COUNT)
	defer {
		for p in entry_paths do delete(p)
		delete(entry_paths)
	}
	entries := make([]cf.Entry, ENTRY_COUNT)
	defer delete(entries)
	for i in 0..<ENTRY_COUNT {
		entry_paths[i] = fmt.aprintf("virtual/entry_%02d.bin", i)
		entries[i] = cf.Entry{path = entry_paths[i], offset = i64(i)*ENTRY_SIZE, size = ENTRY_SIZE}
	}
	reqs := make([]w.Read_Range, cfg.ops)
	defer delete(reqs)
	for i in 0..<cfg.ops {
		entry := abs[i] / ENTRY_SIZE
		reqs[i] = w.Read_Range{
			path   = entry_paths[entry],
			dst    = dst_bytes[(i % BATCH)*READ_SIZE:(i % BATCH + 1)*READ_SIZE],
			offset = abs[i] % ENTRY_SIZE,
		}
	}
	results := make([]w.Transfer, BATCH)
	defer delete(results)

	container: cf.Container
	if err := cf.mount(&container, path, entries); err != .None {
		fmt.eprintfln("mount failed: %v", err)
		os.exit(1)
	}
	defer {
		if err := cf.unmount(&container); err != .None {
			fmt.eprintfln("unmount failed: %v", err)
		}
	}
	fs := cf.filesystem(&container)
	if cfg.variant == .Native_At_32 {
		// The OS path takes absolute offsets into the same backing file.
		fs = {}
		for &r, i in reqs {
			r.path, r.offset = path, abs[i]
		}
	}
	setup_ns := time.tick_diff(setup_start, time.tick_now())
	fmt.printfln("SETUP,variant=host,fixture_mount_reference_ns=%d,packed_bytes=%d,entries=%d,entry_bytes=%d,read_bytes=%d,ops=%d,batch=%d,seed=%016x,expected=%016x",
		i64(setup_ns), PACKED_SIZE, ENTRY_COUNT, ENTRY_SIZE, READ_SIZE, cfg.ops, BATCH, SEED, fold_lanes(expected_lanes))

	if is_host(cfg.variant) {
		for rep := 0; rep <= cfg.reps; rep += 1 {
			lanes: [4]u64
			dur: time.Duration
			good := true
			switch cfg.variant {
			case .Copy:
				lanes, dur = run_copy(ref, abs, dst_bytes)
			case .Copy_Mapped:
				lanes, dur, good = run_copy_mapped(fs, reqs, dst1)
			case .Read_At, .Blocking_OS_32, .File_Pool_Per_Op, .Blocking_FS_32, .Read_Files_At_32, .Native_At_32:
			}
			if !good {
				fmt.eprintln("read failed")
				os.exit(1)
			}
			if rep == 0 do continue
			if !report_rep(cfg.variant, rep, len(abs), lanes, dur, expected_lanes) {
				fmt.eprintln("checksum mismatch")
				os.exit(1)
			}
		}
		return
	}

	d := App{cfg = cfg, path = path, fs = fs, abs = abs, reqs = reqs, results = results, ref = ref, dst = dst_bytes, expected = expected_lanes}
	opts := w.Options{workers = 1, blocking_workers = 1, enable_uring = false}
	if err := w.run_with_data(app, &d, opts); err != .None {
		fmt.eprintfln("weave run failed: %v", err)
		os.exit(1)
	}
	if d.failed != "" {
		fmt.eprintfln("benchmark failed: %s", d.failed)
		os.exit(1)
	}
}
