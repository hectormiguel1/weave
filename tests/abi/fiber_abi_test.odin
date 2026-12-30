package fiber_abi_test

// Real-switch ABI tests for Linux amd64 fibers. Run with -define:ODIN_TEST_THREADS=1.

import "base:intrinsics"
import "base:runtime"
import "core:os"
import "core:simd"
import "core:strings"
import "core:sys/linux"
import "core:testing"

import weave "../.."

foreign import abi_helpers "abi_helpers_linux_amd64.asm"

foreign abi_helpers {
	@(link_name = "weave_test_canary_switch")
	canary_switch :: proc "c" (from: ^weave.Fiber_Context, to: weave.Fiber_Context, magic: u64) -> u64 ---
	@(link_name = "weave_test_set_fpu")
	set_fpu :: proc "c" (mxcsr: u32, fcw: u16) ---
	@(link_name = "weave_test_alignment_entry")
	alignment_entry :: proc "c" (record: rawptr) ---
	@(link_name = "weave_fiber_capture_fpu")
	capture_fpu :: proc "c" (out: ^[2]u32) ---
}

STACK_SIZE :: 256 * 1024
MXCSR_DEFAULT :: u32(0x1F80)
FCW_DEFAULT :: u16(0x037F)
MXCSR_RTZ :: u32(0x7F80)
FCW_RTZ :: u16(0x0F7F)
RN_BITS_1_10 :: u64(0x3FB9_9999_9999_999A)
RTZ_BITS_1_10 :: u64(0x3FB9_9999_9999_9999)

mxcsr_control :: proc(v: u32) -> u32 { return v &~ 0x3F }

alloc_stack_or_fail :: proc(t: ^testing.T, size: int = STACK_SIZE) -> []byte {
	stack, ok := weave.fiber_stack_alloc(size)
	testing.expect(t, ok, "fiber_stack_alloc failed")
	return stack
}

Pingpong_Shared :: struct {
	main, fiber: weave.Fiber_Context,
	fib_a, fib_b, x, deep_sum: u64,
	bad_depth, resumes: int,
}

yield_from_depth :: proc(s: ^Pingpong_Shared, depth: int, acc: u64) -> u64 {
	pad: [64]u64
	pad[depth] = acc ~ u64(depth)
	if depth == 0 {
		weave.fiber_switch(&s.fiber, s.main)
		if pad[0] != acc { s.bad_depth += 1 }
		return acc
	}
	r := yield_from_depth(s, depth - 1, acc * 31 + u64(depth))
	if pad[depth] != acc ~ u64(depth) { s.bad_depth += 1 }
	return r + 1
}

@(test)
test_ping_pong_locals_and_nested_yields :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)
	s: Pingpong_Shared
	s.fiber = weave.fiber_prepare(stack, proc "c" (arg: rawptr) {
		context = runtime.default_context()
		s := (^Pingpong_Shared)(arg)
		a, b: u64 = 0, 1
		for {
			a, b = b, a + b
			s.fib_a, s.fib_b, s.x = a, b, a ~ b
			s.deep_sum = yield_from_depth(s, 40, s.x)
		}
	}, &s)
	if !testing.expect(t, s.fiber != nil, "prepare returned nil") { return }
	ea, eb, prev_want: u64 = 0, 1, 0
	bad := 0
	for i in 0..<200_000 {
		weave.fiber_switch(&s.main, s.fiber)
		s.resumes += 1
		ea, eb = eb, ea + eb
		if s.fib_a != ea || s.fib_b != eb || (i > 0 && s.deep_sum != prev_want + 40) { bad += 1 }
		prev_want = s.x
		for d := 40; d > 0; d -= 1 { prev_want = prev_want * 31 + u64(d) }
	}
	testing.expect(t, bad == 0 && s.bad_depth == 0 && s.resumes == 200_000)
}

@(test)
test_three_fibers_interleaved_with_args :: proc(t: ^testing.T) {
	Rr :: struct { ctx: weave.Fiber_Context, sched: ^weave.Fiber_Context, index, acc: u64, arg_bad: int }
	stacks: [3][]byte
	for &st in stacks { st = alloc_stack_or_fail(t) }
	defer for st in stacks { weave.fiber_stack_free(st) }
	for st in stacks { if len(st) == 0 { return } }
	sched: weave.Fiber_Context
	fibs: [3]Rr
	for &f, i in fibs {
		f.index, f.sched = u64(i), &sched
		f.ctx = weave.fiber_prepare(stacks[i], proc "c" (arg: rawptr) {
			context = runtime.default_context()
			f := (^Rr)(arg)
			id := f.index
			for {
				if id != f.index { f.arg_bad += 1 }
				local := id * 7 + 1
				weave.fiber_switch(&f.ctx, f.sched^)
				f.acc = f.acc * 1000003 + local
			}
		}, &f)
		if !testing.expect(t, f.ctx != nil, "prepare returned nil") { return }
	}
	rounds :: 50_000
	for _ in 0..<rounds {
		for &f in fibs { weave.fiber_switch(&sched, f.ctx) }
	}
	for f, i in fibs {
		want: u64
		for _ in 0..<rounds - 1 { want = want * 1000003 + (u64(i) * 7 + 1) }
		testing.expect(t, f.arg_bad == 0 && f.acc == want)
	}
}

@(test)
test_alignment_simd_gpr_fpu_and_context :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	// Misaligned stack start still gives rsp % 16 == 8 on entry.
	Align_Record :: struct { rsp_mod16: u64, self, back: weave.Fiber_Context }
	rec: Align_Record
	af := weave.fiber_prepare(stack[13:], alignment_entry, &rec)
	if !testing.expect(t, af != nil, "prepare returned nil") { return }
	weave.fiber_switch(&rec.back, af)
	testing.expect_value(t, rec.rsp_mod16, u64(8))

	// SIMD locals remain 16-byte aligned and intact across switches.
	Simd_Shared :: struct { main, fiber: weave.Fiber_Context, bad: int, sum: #simd[4]f32 }
	ss: Simd_Shared
	ss.fiber = weave.fiber_prepare(stack, proc "c" (arg: rawptr) {
		context = runtime.default_context()
		s := (^Simd_Shared)(arg)
		for {
			v := #simd[4]f32{1, 2, 3, 4}
			w := v * #simd[4]f32{0.5, 0.5, 0.5, 0.5}
			if uintptr(&v) % 16 != 0 { s.bad += 1 }
			weave.fiber_switch(&s.fiber, s.main)
			s.sum = s.sum + (w + v)
		}
	}, &ss)
	if !testing.expect(t, ss.fiber != nil, "prepare returned nil") { return }
	for _ in 0..<1000 { weave.fiber_switch(&ss.main, ss.fiber) }
	testing.expect(t, ss.bad == 0 && simd.extract(ss.sum, 0) == f32(1.5 * 999) && simd.extract(ss.sum, 3) == f32(6.0 * 999))

	// Callee-saved GPR canaries across scheduler and two fibers.
	s2 := alloc_stack_or_fail(t)
	if len(s2) == 0 { return }
	defer weave.fiber_stack_free(s2)
	Canary :: struct { ctx: weave.Fiber_Context, sched: ^weave.Fiber_Context, magic, mism: u64 }
	sched: weave.Fiber_Context
	fibs: [2]Canary
	stacks := [2][]byte{stack, s2}
	for &f, i in fibs {
		f.sched, f.magic = &sched, 0x1000_0000 + u64(i) * 0x100
		f.ctx = weave.fiber_prepare(stacks[i], proc "c" (arg: rawptr) {
			context = runtime.default_context()
			f := (^Canary)(arg)
			for { f.mism += canary_switch(&f.ctx, f.sched^, f.magic) }
		}, &f)
		if !testing.expect(t, f.ctx != nil, "prepare returned nil") { return }
	}
	sched_mism: u64
	for i in 0..<100_000 { sched_mism += canary_switch(&sched, fibs[i % 2].ctx, 0x5555_0000) }
	for i in 0..<2 { sched_mism += canary_switch(&sched, fibs[i].ctx, 0x5555_0000) }
	testing.expect(t, sched_mism == 0 && fibs[0].mism == 0 && fibs[1].mism == 0)

	// Per-fiber MXCSR and x87 control word, inheriting prepare thread state.
	Fpu :: struct { main, fiber: weave.Fiber_Context, num, den: f64, first: [2]u32, state_bad, float_bad: int }
	set_fpu(MXCSR_DEFAULT, FCW_DEFAULT)
	fp := Fpu{num = 1, den = 10}
	fp.fiber = weave.fiber_prepare(stack, proc "c" (arg: rawptr) {
		context = runtime.default_context()
		s := (^Fpu)(arg)
		capture_fpu(&s.first)
		set_fpu(MXCSR_RTZ, FCW_RTZ)
		acc: f64 = 0.25
		for {
			keep := acc
			weave.fiber_switch(&s.fiber, s.main)
			if acc != keep || transmute(u64)(s.num / s.den) != RTZ_BITS_1_10 { s.float_bad += 1 }
			st: [2]u32
			capture_fpu(&st)
			if mxcsr_control(st[0]) != MXCSR_RTZ || u16(st[1]) != FCW_RTZ { s.state_bad += 1 }
			acc = acc * 1.25 + s.num
		}
	}, &fp)
	if !testing.expect(t, fp.fiber != nil, "prepare returned nil") { return }
	main_bad := 0
	for _ in 0..<10_000 {
		weave.fiber_switch(&fp.main, fp.fiber)
		st: [2]u32
		capture_fpu(&st)
		if transmute(u64)(fp.num / fp.den) != RN_BITS_1_10 || mxcsr_control(st[0]) != MXCSR_DEFAULT || u16(st[1]) != FCW_DEFAULT {
			main_bad += 1
		}
	}
	testing.expect(t, main_bad == 0 && fp.float_bad == 0 && fp.state_bad == 0 &&
		mxcsr_control(fp.first[0]) == MXCSR_DEFAULT && u16(fp.first[1]) == FCW_DEFAULT)

	// Odin context preserved per fiber.
	Ctx :: struct { sched, fiber: weave.Fiber_Context, saw, bad: int }
	context.user_index = 11
	cs: Ctx
	cs.fiber = weave.fiber_prepare(stack, proc "c" (arg: rawptr) {
		context = runtime.default_context()
		s := (^Ctx)(arg)
		context.user_index = 77
		for {
			weave.fiber_switch(&s.fiber, s.sched)
			if context.user_index != 77 { s.bad += 1 }
			s.saw += 1
			context.user_index += 1
		}
	}, &cs)
	if !testing.expect(t, cs.fiber != nil, "prepare returned nil") { return }
	sched_bad := 0
	for _ in 0..<1000 {
		weave.fiber_switch(&cs.sched, cs.fiber)
		if context.user_index != 11 { sched_bad += 1 }
	}
	testing.expect(t, sched_bad == 0 && cs.bad == 0 && cs.saw == 999)
}

g_child_stack: []byte
g_child_main: weave.Fiber_Context
g_maps_chunk: [4096]u8

Child_Result :: struct { ok, signaled: bool, signal, exit: u32 }

run_in_child :: proc(body: proc()) -> Child_Result {
	pid, ferr := linux.fork()
	if ferr != .NONE { return {} }
	if pid == 0 {
		dfl: linux.Sig_Action
		dfl.special = .SIG_DFL
		_ = linux.rt_sigaction(.SIGSEGV, &dfl, nil)
		_ = linux.rt_sigaction(.SIGILL, &dfl, nil)
		body()
		linux.exit(0)
	}
	status: u32
	if _, werr := linux.waitpid(pid, &status, {}, nil); werr != .NONE { return {} }
	if linux.WIFSIGNALED(status) { return {ok = true, signaled = true, signal = linux.WTERMSIG(status)} }
	return {ok = true, exit = linux.WEXITSTATUS(status)}
}

deep_recurse :: proc "contextless" (n: int) -> int {
	buf: [512]u8
	intrinsics.volatile_store(&buf[n % len(buf)], u8(n))
	return deep_recurse(n + 1) + int(buf[(n * 7) % len(buf)])
}

returning_entry :: proc "c" (_: rawptr) {}

maps_line_count_noalloc :: proc "contextless" () -> int {
	fd, oerr := linux.open("/proc/self/maps", {})
	if oerr != .NONE { return -1 }
	defer linux.close(fd)
	lines := 0
	for {
		n, rerr := linux.read(fd, g_maps_chunk[:])
		if rerr != .NONE || n < 0 { return -1 }
		if n == 0 { return lines }
		for c in g_maps_chunk[:n] { if c == '\n' { lines += 1 } }
	}
}

parse_hex :: proc(s: string) -> (value: uintptr, ok: bool) {
	if len(s) == 0 { return 0, false }
	for c in transmute([]u8)s {
		d: uintptr
		switch {
		case c >= '0' && c <= '9': d = uintptr(c - '0')
		case c >= 'a' && c <= 'f': d = uintptr(c - 'a' + 10)
		case c >= 'A' && c <= 'F': d = uintptr(c - 'A' + 10)
		case: return 0, false
		}
		value = value * 16 + d
	}
	return value, true
}

mapping_perms_at :: proc(addr: uintptr) -> string {
	data, err := os.read_entire_file_from_path("/proc/self/maps", context.allocator)
	if err != nil { return "" }
	defer delete(data)
	it := string(data)
	for line in strings.split_lines_iterator(&it) {
		dash := strings.index_byte(line, '-')
		space := strings.index_byte(line, ' ')
		if dash < 0 || space < 0 { continue }
		lo, lok := parse_hex(line[:dash])
		hi, hok := parse_hex(line[dash + 1:space])
		if !lok || !hok || addr < lo || addr >= hi { continue }
		rest := line[space + 1:]
		end := strings.index_byte(rest, ' ')
		return "" if end < 0 else rest[:end]
	}
	return ""
}

@(test)
test_guard_pages_traps_alloc_and_prepare :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)
	testing.expect(t, len(stack) >= STACK_SIZE)
	stack[0], stack[len(stack) - 1] = 0x11, 0x22
	testing.expect(t, stack[0] == 0x11 && stack[len(stack) - 1] == 0x22)
	g_child_stack = stack

	sig_cases := []struct { body: proc(), sig: linux.Signal }{
		{proc() { intrinsics.volatile_store((^u8)(uintptr(raw_data(g_child_stack)) - 1), 0xAA) }, .SIGSEGV},
		{proc() {
			f := weave.fiber_prepare(g_child_stack, proc "c" (_: rawptr) { _ = deep_recurse(0) }, nil)
			weave.fiber_switch(&g_child_main, f)
		}, .SIGSEGV},
		{proc() {
			f := weave.fiber_prepare(g_child_stack, returning_entry, nil)
			weave.fiber_switch(&g_child_main, f)
		}, .SIGILL},
	}
	for c in sig_cases {
		r := run_in_child(c.body)
		testing.expect(t, r.ok && r.signaled && r.signal == u32(c.sig))
	}

	// Mapping leak check and edge sizes in forked children.
	for body in ([2]proc(){
		proc() {
			before := maps_line_count_noalloc()
			if before <= 0 { linux.exit(4) }
			for _ in 0..<1000 {
				st, ok := weave.fiber_stack_alloc(64 * 1024)
				if !ok { linux.exit(2) }
				weave.fiber_stack_free(st)
			}
			if maps_line_count_noalloc() != before { linux.exit(3) }
			linux.exit(0)
		},
		proc() {
			before := maps_line_count_noalloc()
			if before <= 0 { linux.exit(4) }
			for size in ([?]int{0, -1, -4096, min(int), max(int), max(int) - 100, max(int) - 4095}) {
				st, ok := weave.fiber_stack_alloc(size)
				if ok || st != nil { linux.exit(1) }
			}
			if st, ok := weave.fiber_stack_alloc(1 << 50); ok || st != nil { linux.exit(2) }
			weave.fiber_stack_free(nil)
			weave.fiber_stack_free({})
			if maps_line_count_noalloc() != before { linux.exit(3) }
			linux.exit(0)
		},
	}) {
		r := run_in_child(body)
		testing.expect(t, r.ok && !r.signaled && r.exit == 0)
	}

	// Guard mapping is ---p, usable is rw-p.
	small, ok := weave.fiber_stack_alloc(1)
	if !testing.expect(t, ok) { return }
	defer weave.fiber_stack_free(small)
	base := uintptr(raw_data(small))
	testing.expect(t, len(small) == 4096 &&
		mapping_perms_at(base - 1) == "---p" &&
		mapping_perms_at(base - weave.FIBER_STACK_GUARD_SIZE) == "---p" &&
		mapping_perms_at(base) == "rw-p" &&
		mapping_perms_at(base + uintptr(len(small)) - 1) == "rw-p")

	// Prepare edge cases.
	testing.expect(t, weave.fiber_prepare(stack, nil, nil) == nil)
	testing.expect(t, weave.fiber_prepare(stack[:weave.FIBER_MIN_STACK_SIZE - 1], returning_entry, nil) == nil)
	testing.expect(t, weave.fiber_prepare(stack[:weave.FIBER_MIN_STACK_SIZE], returning_entry, nil) != nil)
	testing.expect(t, weave.fiber_prepare(nil, returning_entry, nil) == nil)
}
