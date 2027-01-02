#+test
package fiber_abi_test

// Real-switch ABI tests for the Linux amd64 fiber primitives. Every test that
// forks or reads /proc/self/maps needs a single runner thread:
//   odin test tests/abi -define:ODIN_TEST_THREADS=1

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

// Default MXCSR (all exceptions masked, round to nearest) and x87 control word.
MXCSR_DEFAULT :: u32(0x1F80)
FCW_DEFAULT   :: u16(0x037F)
// Round toward zero in both units, with the same exception masks and precision.
MXCSR_RTZ :: u32(0x7F80)
FCW_RTZ   :: u16(0x0F7F)

// Sticky exception flags (MXCSR bits 0-5) change with every inexact result, so
// the control checks compare only the rest of MXCSR.
mxcsr_control :: proc(v: u32) -> u32 {
	return v &~ 0x3F
}

// ---------------------------------------------------------------------------
// Stack alloc/free helpers shared by the tests.

// Allocates a stack or fails the test. Callers must defer fiber_stack_free.
alloc_stack_or_fail :: proc(t: ^testing.T, size: int = STACK_SIZE) -> []byte {
	stack, ok := weave.fiber_stack_alloc(size)
	testing.expect(t, ok, "fiber_stack_alloc failed")
	return stack
}

// ---------------------------------------------------------------------------
// 1. Ping-pong with locals across switches, nested yields from depth.

Pingpong_Shared :: struct {
	main:      weave.Fiber_Context,
	fiber:     weave.Fiber_Context,
	fib_a:     u64,
	fib_b:     u64,
	x:         u64,
	deep_sum:  u64,
	bad_depth: int,
	resumes:   int,
}

yield_from_depth :: proc(s: ^Pingpong_Shared, depth: int, acc: u64) -> u64 {
	pad: [64]u64
	pad[depth] = acc ~ u64(depth)
	if depth == 0 {
		weave.fiber_switch(&s.fiber, s.main)
		// acc and pad were live across the switch.
		if pad[0] != acc ~ 0 {
			s.bad_depth += 1
		}
		return acc
	}
	r := yield_from_depth(s, depth - 1, acc * 31 + u64(depth))
	if pad[depth] != acc ~ u64(depth) {
		s.bad_depth += 1
	}
	return r + 1
}

pingpong_entry :: proc "c" (arg: rawptr) {
	context = runtime.default_context()
	s := (^Pingpong_Shared)(arg)
	a, b: u64 = 0, 1
	for {
		a, b = b, a + b
		s.fib_a = a
		s.fib_b = b
		s.x = a ~ b
		s.deep_sum = yield_from_depth(s, 40, s.x)
	}
}

@(test)
test_ping_pong_locals_and_nested_yields :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	s: Pingpong_Shared
	s.fiber = weave.fiber_prepare(stack, pingpong_entry, &s)
	testing.expect(t, s.fiber != nil, "prepare returned nil")
	if s.fiber == nil { return }

	ea, eb: u64 = 0, 1
	bad := 0
	prev_want: u64
	for i in 0 ..< 200_000 {
		weave.fiber_switch(&s.main, s.fiber)
		s.resumes += 1
		ea, eb = eb, ea + eb
		if s.fib_a != ea || s.fib_b != eb { bad += 1 }

		// The deep call yields before it returns, so s.deep_sum still holds the
		// previous iteration's result here. Check it against that iteration's
		// value, computed without any switch: bottom acc plus 40 returns.
		if i > 0 && s.deep_sum != prev_want + 40 { bad += 1 }
		prev_want = s.x
		for d := 40; d > 0; d -= 1 {
			prev_want = prev_want * 31 + u64(d)
		}
	}
	testing.expectf(t, bad == 0, "ping-pong mismatches: %d", bad)
	testing.expectf(t, s.bad_depth == 0, "nested frame locals changed: %d", s.bad_depth)
	testing.expect_value(t, s.resumes, 200_000)
}

// ---------------------------------------------------------------------------
// 2. Three fibers interleaved round-robin, each with its own argument.

Rr_Fiber :: struct {
	ctx:     weave.Fiber_Context,
	sched:   ^weave.Fiber_Context,
	index:   u64,
	acc:     u64,
	arg_bad: int,
}

rr_entry :: proc "c" (arg: rawptr) {
	context = runtime.default_context()
	f := (^Rr_Fiber)(arg)
	id := f.index            // delivered once through arg; must stay stable
	for {
		if id != f.index { f.arg_bad += 1 }
		local := id * 7 + 1  // a value that must survive the switch
		weave.fiber_switch(&f.ctx, f.sched^)
		f.acc = f.acc * 1000003 + local
	}
}

rr_expected :: proc(index: u64, rounds: int) -> u64 {
	acc: u64 = 0
	for _ in 0 ..< rounds {
		acc = acc * 1000003 + (index * 7 + 1)
	}
	return acc
}

@(test)
test_three_fibers_interleaved_with_args :: proc(t: ^testing.T) {
	stacks: [3][]byte
	for i in 0 ..< len(stacks) {
		stacks[i] = alloc_stack_or_fail(t)
	}
	defer for st in stacks {
		weave.fiber_stack_free(st)
	}
	for st in stacks {
		if len(st) == 0 { return }
	}

	sched: weave.Fiber_Context
	fibs: [3]Rr_Fiber
	for i in 0 ..< len(fibs) {
		fibs[i].index = u64(i)
		fibs[i].sched = &sched
		fibs[i].ctx = weave.fiber_prepare(stacks[i], rr_entry, &fibs[i])
		testing.expect(t, fibs[i].ctx != nil, "prepare returned nil")
		if fibs[i].ctx == nil { return }
	}

	rounds := 50_000
	for _ in 0 ..< rounds {
		for i in 0 ..< len(fibs) {
			weave.fiber_switch(&sched, fibs[i].ctx)
		}
	}
	for i in 0 ..< len(fibs) {
		testing.expect_value(t, fibs[i].arg_bad, 0)
		// The first run yields before any update, so there are rounds-1 updates.
		testing.expect_value(t, fibs[i].acc, rr_expected(u64(i), rounds - 1))
	}
}

// ---------------------------------------------------------------------------
// 3. Entry stack alignment with an asm entry (rsp % 16 must be 8 at entry),
// on a misaligned stack start. Plus SIMD locals in an Odin entry.

Align_Record :: struct {
	rsp_mod16: u64,
	self:      weave.Fiber_Context,
	back:      weave.Fiber_Context,
}

@(test)
test_entry_stack_alignment :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	rec: Align_Record
	fiber := weave.fiber_prepare(stack[13:], alignment_entry, &rec)
	testing.expect(t, fiber != nil, "prepare returned nil")
	if fiber == nil { return }
	weave.fiber_switch(&rec.back, fiber)
	testing.expect_value(t, rec.rsp_mod16, u64(8))
}

Simd_Shared :: struct {
	main:  weave.Fiber_Context,
	fiber: weave.Fiber_Context,
	bad:   int,
	sum:   #simd[4]f32,
}

simd_entry :: proc "c" (arg: rawptr) {
	context = runtime.default_context()
	s := (^Simd_Shared)(arg)
	for {
		v := #simd[4]f32{1, 2, 3, 4}
		w := v * #simd[4]f32{0.5, 0.5, 0.5, 0.5}
		if uintptr(&v) % 16 != 0 { s.bad += 1 }
		weave.fiber_switch(&s.fiber, s.main)
		s.sum = s.sum + (w + v)
	}
}

@(test)
test_simd_locals_aligned_in_fiber :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	s: Simd_Shared
	s.fiber = weave.fiber_prepare(stack, simd_entry, &s)
	if s.fiber == nil {
		testing.expect(t, false, "prepare returned nil")
		return
	}
	for _ in 0 ..< 1000 {
		weave.fiber_switch(&s.main, s.fiber)
	}
	testing.expect_value(t, s.bad, 0)
	// Each resume adds w + v = 1.5 * (1,2,3,4) to the sum.
	testing.expect_value(t, simd.extract(s.sum, 0), f32(1.5 * 999))
	testing.expect_value(t, simd.extract(s.sum, 3), f32(6.0 * 999))
}

// ---------------------------------------------------------------------------
// 4. Callee-saved GPR canaries. The scheduler and two fibers each set rbx,
// r12..r15 and rbp to their own magic values before every switch, then check
// them after resume. Each clobbers the others' registers.

Canary_Fiber :: struct {
	ctx:   weave.Fiber_Context,
	sched: ^weave.Fiber_Context,
	magic: u64,
	mism:  u64,
}

canary_entry :: proc "c" (arg: rawptr) {
	context = runtime.default_context()
	f := (^Canary_Fiber)(arg)
	for {
		f.mism += canary_switch(&f.ctx, f.sched^, f.magic)
	}
}

@(test)
test_callee_saved_gpr_canaries :: proc(t: ^testing.T) {
	stacks: [2][]byte
	stacks[0] = alloc_stack_or_fail(t)
	stacks[1] = alloc_stack_or_fail(t)
	defer for st in stacks { weave.fiber_stack_free(st) }
	for st in stacks {
		if len(st) == 0 { return }
	}

	sched: weave.Fiber_Context
	fibs: [2]Canary_Fiber
	for i in 0 ..< 2 {
		fibs[i].sched = &sched
		fibs[i].magic = 0x1000_0000 + u64(i) * 0x100
		fibs[i].ctx = weave.fiber_prepare(stacks[i], canary_entry, &fibs[i])
		if fibs[i].ctx == nil {
			testing.expect(t, false, "prepare returned nil")
			return
		}
	}

	sched_mism: u64
	sched_magic: u64 = 0x5555_0000
	iterations := 100_000
	for i in 0 ..< iterations {
		sched_mism += canary_switch(&sched, fibs[i % 2].ctx, sched_magic)
	}
	// Each fiber's mismatches are only visible after it resumes, so do one
	// final round trip per fiber to collect them.
	for i in 0 ..< 2 {
		sched_mism += canary_switch(&sched, fibs[i].ctx, sched_magic)
	}
	testing.expect_value(t, sched_mism, u64(0))
	testing.expect_value(t, fibs[0].mism, u64(0))
	testing.expect_value(t, fibs[1].mism, u64(0))
}

// ---------------------------------------------------------------------------
// 5. Floating point: live values across switches, MXCSR rounding and x87
// control word saved per fiber. The first run of a new fiber must see the
// preparing thread's control state.

Fpu_Shared :: struct {
	main:        weave.Fiber_Context,
	fiber:       weave.Fiber_Context,
	num, den:    f64,
	first_state: [2]u32,
	state_bad:   int,
	float_bad:   int,
	resumes:     int,
}

// num / den under round-to-nearest and round-toward-zero differ in the last
// bit for 1/10.
RN_BITS_1_10  :: u64(0x3FB9_9999_9999_999A)
RTZ_BITS_1_10 :: u64(0x3FB9_9999_9999_9999)

fpu_entry :: proc "c" (arg: rawptr) {
	context = runtime.default_context()
	s := (^Fpu_Shared)(arg)
	capture_fpu(&s.first_state)
	set_fpu(MXCSR_RTZ, FCW_RTZ)
	acc: f64 = 0.25
	for {
		keep := acc
		weave.fiber_switch(&s.fiber, s.main)
		if acc != keep { s.float_bad += 1 }
		// Under round-toward-zero, the division must give the RTZ result.
		if transmute(u64)(s.num / s.den) != RTZ_BITS_1_10 { s.float_bad += 1 }
		state: [2]u32
		capture_fpu(&state)
		if mxcsr_control(state[0]) != MXCSR_RTZ || u16(state[1]) != FCW_RTZ { s.state_bad += 1 }
		acc = acc * 1.25 + s.num
	}
}

@(test)
test_fpu_state_per_fiber :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	// Main thread state at prepare time: defaults.
	set_fpu(MXCSR_DEFAULT, FCW_DEFAULT)
	s: Fpu_Shared
	s.num = 1
	s.den = 10
	s.fiber = weave.fiber_prepare(stack, fpu_entry, &s)
	if s.fiber == nil {
		testing.expect(t, false, "prepare returned nil")
		return
	}

	main_bad := 0
	for _ in 0 ..< 10_000 {
		weave.fiber_switch(&s.main, s.fiber)
		// Back on the main fiber: its own RN division and default state must hold.
		if transmute(u64)(s.num / s.den) != RN_BITS_1_10 { main_bad += 1 }
		state: [2]u32
		capture_fpu(&state)
		if mxcsr_control(state[0]) != MXCSR_DEFAULT || u16(state[1]) != FCW_DEFAULT { main_bad += 1 }
		s.resumes += 1
	}
	testing.expect_value(t, main_bad, 0)
	testing.expect_value(t, s.float_bad, 0)
	testing.expect_value(t, s.state_bad, 0)
	// A fresh fiber starts with the control state of the thread that prepared it.
	testing.expect_value(t, mxcsr_control(s.first_state[0]), MXCSR_DEFAULT)
	testing.expect_value(t, u16(s.first_state[1]), FCW_DEFAULT)
}

// ---------------------------------------------------------------------------
// 6. Odin context: set in the fiber, preserved across yields, not leaked to the
// scheduler.

Ctx_Shared :: struct {
	sched:      weave.Fiber_Context,
	fiber:      weave.Fiber_Context,
	fiber_saw:  int,
	fiber_bad:  int,
}

ctx_entry :: proc "c" (arg: rawptr) {
	context = runtime.default_context()
	s := (^Ctx_Shared)(arg)
	context.user_index = 77
	for {
		weave.fiber_switch(&s.fiber, s.sched)
		// The fiber's context survives the switch and is not replaced by the scheduler's.
		if context.user_index != 77 { s.fiber_bad += 1 }
		s.fiber_saw += 1
		context.user_index += 1
	}
}

@(test)
test_odin_context_preserved_per_fiber :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	context.user_index = 11
	s: Ctx_Shared
	s.fiber = weave.fiber_prepare(stack, ctx_entry, &s)
	if s.fiber == nil {
		testing.expect(t, false, "prepare returned nil")
		return
	}
	sched_bad := 0
	for _ in 0 ..< 1000 {
		weave.fiber_switch(&s.sched, s.fiber)
		if context.user_index != 11 { sched_bad += 1 }
	}
	testing.expect_value(t, sched_bad, 0)
	testing.expect_value(t, s.fiber_bad, 0)
	// The first switch runs the fiber to its first yield and counts nothing.
	testing.expect_value(t, s.fiber_saw, 999)
}

// ---------------------------------------------------------------------------
// 7. Guard page and usable region, plus subprocess crash checks.

// Stack for the child processes. Set by the parent before fork.
g_child_stack: []byte
g_child_main: weave.Fiber_Context

Child_Result :: struct {
	ok:       bool,      // the fork and wait succeeded
	signaled: bool,
	signal:   u32,
	exit:     u32,
}

// Forks, runs body in the child, and waits for it. body must not return if it
// is expected to crash. A child that falls through exits with status 0.
run_in_child :: proc(body: proc()) -> Child_Result {
	pid, ferr := linux.fork()
	if ferr != .NONE {
		return {}
	}
	if pid == 0 {
		// The runner's handlers may log and take locks that the forked child
		// cannot release. Restore the default action so a crash ends the child.
		dfl: linux.Sig_Action
		dfl.special = .SIG_DFL
		_ = linux.rt_sigaction(.SIGSEGV, &dfl, nil)
		_ = linux.rt_sigaction(.SIGILL, &dfl, nil)
		body()
		linux.exit(0)
	}
	status: u32
	_, werr := linux.waitpid(pid, &status, {}, nil)
	if werr != .NONE {
		return {}
	}
	if linux.WIFSIGNALED(status) {
		return {ok = true, signaled = true, signal = linux.WTERMSIG(status)}
	}
	return {ok = true, exit = linux.WEXITSTATUS(status)}
}

child_write_below_usable :: proc() {
	addr := uintptr(raw_data(g_child_stack)) - 1
	intrinsics.volatile_store((^u8)(addr), 0xAA)
}

deep_recurse :: proc "contextless" (n: int) -> int {
	buf: [512]u8
	intrinsics.volatile_store(&buf[n % len(buf)], u8(n))
	return deep_recurse(n + 1) + int(buf[(n * 7) % len(buf)])
}

overflow_entry :: proc "c" (arg: rawptr) {
	_ = deep_recurse(0)
}

child_overflow_recursion :: proc() {
	f := weave.fiber_prepare(g_child_stack, overflow_entry, nil)
	weave.fiber_switch(&g_child_main, f)
}

returning_entry :: proc "c" (arg: rawptr) {
	// Returns on purpose; the trampoline must trap.
}

child_entry_returns :: proc() {
	f := weave.fiber_prepare(g_child_stack, returning_entry, nil)
	weave.fiber_switch(&g_child_main, f)
}

@(test)
test_usable_region_bounds_writable :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	testing.expect(t, len(stack) >= STACK_SIZE)
	stack[0] = 0x11
	stack[len(stack) - 1] = 0x22
	testing.expect_value(t, stack[0], u8(0x11))
	testing.expect_value(t, stack[len(stack) - 1], u8(0x22))
}

@(test)
test_guard_page_write_below_is_sigsegv :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)
	g_child_stack = stack

	r := run_in_child(child_write_below_usable)
	testing.expect(t, r.ok, "fork/wait failed")
	testing.expectf(t, r.signaled && r.signal == u32(linux.Signal.SIGSEGV),
		"expected SIGSEGV, got signaled=%v signal=%d exit=%d", r.signaled, r.signal, r.exit)
}

@(test)
test_guard_page_recursion_overflow_is_sigsegv :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)
	g_child_stack = stack

	r := run_in_child(child_overflow_recursion)
	testing.expect(t, r.ok, "fork/wait failed")
	testing.expectf(t, r.signaled && r.signal == u32(linux.Signal.SIGSEGV),
		"expected SIGSEGV on overflow, got signaled=%v signal=%d exit=%d", r.signaled, r.signal, r.exit)
}

@(test)
test_entry_return_traps :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)
	g_child_stack = stack

	r := run_in_child(child_entry_returns)
	testing.expect(t, r.ok, "fork/wait failed")
	// ud2 raises SIGILL.
	testing.expectf(t, r.signaled && r.signal == u32(linux.Signal.SIGILL),
		"expected SIGILL from entry return, got signaled=%v signal=%d exit=%d", r.signaled, r.signal, r.exit)
}

// ---------------------------------------------------------------------------
// 8. Allocation edge cases, leak check and guard mapping check.

// Chunk buffer for counting /proc/self/maps lines without allocating. Only the
// forked child uses it, so the parent's other threads cannot race it.
g_maps_chunk: [4096]u8

// Number of lines in /proc/self/maps, or -1 on error. Allocation-free.
maps_line_count_noalloc :: proc "contextless" () -> int {
	fd, oerr := linux.open("/proc/self/maps", {})
	if oerr != .NONE { return -1 }
	defer linux.close(fd)
	lines := 0
	for {
		n, rerr := linux.read(fd, g_maps_chunk[:])
		if rerr != .NONE || n < 0 { return -1 }
		if n == 0 { break }
		for c in g_maps_chunk[:n] {
			if c == '\n' { lines += 1 }
		}
	}
	return lines
}

// Returns the permission string of the mapping that contains addr, or "".
mapping_perms_at :: proc(addr: uintptr) -> string {
	data, err := os.read_entire_file_from_path("/proc/self/maps", context.allocator)
	if err != nil { return "" }
	defer delete(data)
	it := string(data)
	for line in strings.split_lines_iterator(&it) {
		dash := strings.index_byte(line, '-')
		if dash < 0 { continue }
		space := strings.index_byte(line, ' ')
		if space < 0 { continue }
		lo, lo_ok := parse_hex(line[:dash])
		hi, hi_ok := parse_hex(line[dash + 1:space])
		if !lo_ok || !hi_ok { continue }
		if addr >= lo && addr < hi {
			rest := line[space + 1:]
			perm_end := strings.index_byte(rest, ' ')
			if perm_end < 0 { return "" }
			return rest[:perm_end]
		}
	}
	return ""
}

parse_hex :: proc(s: string) -> (value: uintptr, ok: bool) {
	if len(s) == 0 { return 0, false }
	for c in transmute([]u8)s {
		digit: uintptr
		switch {
		case c >= '0' && c <= '9': digit = uintptr(c - '0')
		case c >= 'a' && c <= 'f': digit = uintptr(c - 'a' + 10)
		case c >= 'A' && c <= 'F': digit = uintptr(c - 'A' + 10)
		case:
			return 0, false
		}
		value = value * 16 + digit
	}
	return value, true
}

// Runs in a forked child, so no other test thread can change the mapping count
// between the two readings. Exit codes: 0 ok, 2 alloc failed, 3 leaked mappings.
child_alloc_free_no_leak :: proc() {
	before := maps_line_count_noalloc()
	if before <= 0 { linux.exit(4) }
	for _ in 0 ..< 1000 {
		stack, ok := weave.fiber_stack_alloc(64 * 1024)
		if !ok { linux.exit(2) }
		weave.fiber_stack_free(stack)
	}
	after := maps_line_count_noalloc()
	if after != before { linux.exit(3) }
	linux.exit(0)
}

@(test)
test_alloc_free_no_mapping_leak :: proc(t: ^testing.T) {
	r := run_in_child(child_alloc_free_no_leak)
	testing.expect(t, r.ok, "fork/wait failed")
	testing.expectf(t, !r.signaled && r.exit == 0,
		"alloc/free child: signaled=%v signal=%d exit=%d (2 alloc failed, 3 leaked, 4 cannot read maps)",
		r.signaled, r.signal, r.exit)
}

@(test)
test_alloc_guard_mapping_is_prot_none :: proc(t: ^testing.T) {
	stack, ok := weave.fiber_stack_alloc(1)
	testing.expect(t, ok)
	if !ok { return }
	defer weave.fiber_stack_free(stack)

	testing.expect_value(t, len(stack), 4096)
	base := uintptr(raw_data(stack))
	testing.expect_value(t, mapping_perms_at(base - 1), "---p")
	testing.expect_value(t, mapping_perms_at(base - weave.FIBER_STACK_GUARD_SIZE), "---p")
	testing.expect_value(t, mapping_perms_at(base), "rw-p")
	testing.expect_value(t, mapping_perms_at(base + uintptr(len(stack)) - 1), "rw-p")
}

// Runs in a forked child for the same reason as the leak test. Exit codes:
// 0 ok, 1 an invalid size was accepted, 2 a huge size was accepted,
// 3 a mapping leaked, 4 cannot read maps.
child_alloc_edge_cases :: proc() {
	before := maps_line_count_noalloc()
	if before <= 0 { linux.exit(4) }

	for size in ([?]int{0, -1, -4096, min(int)}) {
		st, ok := weave.fiber_stack_alloc(size)
		if ok || st != nil { linux.exit(1) }
	}
	// Overflow in the page rounding and in guard + usable.
	for size in ([?]int{max(int), max(int) - 100, max(int) - 4095}) {
		st, ok := weave.fiber_stack_alloc(size)
		if ok || st != nil { linux.exit(1) }
	}
	// Huge but representable: mmap must fail.
	st, ok := weave.fiber_stack_alloc(1 << 50)
	if ok || st != nil { linux.exit(2) }

	// nil and empty frees are no-ops.
	weave.fiber_stack_free(nil)
	weave.fiber_stack_free({})

	if maps_line_count_noalloc() != before { linux.exit(3) }
	linux.exit(0)
}

@(test)
test_alloc_edge_cases :: proc(t: ^testing.T) {
	r := run_in_child(child_alloc_edge_cases)
	testing.expect(t, r.ok, "fork/wait failed")
	testing.expectf(t, !r.signaled && r.exit == 0,
		"edge child: signaled=%v signal=%d exit=%d (1 bad size accepted, 2 huge accepted, 3 leak, 4 no maps)",
		r.signaled, r.signal, r.exit)
}

@(test)
test_prepare_edge_cases :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	testing.expect(t, weave.fiber_prepare(stack, nil, nil) == nil, "nil entry accepted")
	testing.expect(t, weave.fiber_prepare(stack[:weave.FIBER_MIN_STACK_SIZE - 1], returning_entry, nil) == nil,
		"too-small stack accepted")
	testing.expect(t, weave.fiber_prepare(stack[:weave.FIBER_MIN_STACK_SIZE], returning_entry, nil) != nil,
		"minimum-size stack rejected")
	testing.expect(t, weave.fiber_prepare(nil, returning_entry, nil) == nil, "nil stack accepted")
}
