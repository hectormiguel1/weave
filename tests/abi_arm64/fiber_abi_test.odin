#+test
package fiber_abi_test

// Real-switch ABI tests for the Linux arm64 fiber primitives. The tests must
// run with one runner thread, because the FPCR probes and stack checks assume
// the thread that prepares a fiber is the one that resumes it:
//   odin test tests/abi_arm64 -define:ODIN_TEST_THREADS=1 -target:linux_arm64
// On a non-arm64 host, run them under qemu-aarch64 (see docs/ARM64.md).

import "base:runtime"
import "core:mem"
import "core:simd"
import "core:testing"

import weave "../.."

foreign import abi_helpers "abi_helpers_linux_arm64.asm"

foreign abi_helpers {
	@(link_name = "weave_test_canary_switch")
	canary_switch :: proc "c" (from: ^weave.Fiber_Context, to: weave.Fiber_Context, magic: u64) -> u64 ---

	@(link_name = "weave_test_set_fpcr")
	set_fpcr :: proc "c" (fpcr: u64) ---

	@(link_name = "weave_test_set_fpsr")
	set_fpsr :: proc "c" (fpsr: u64) ---

	@(link_name = "weave_test_alignment_entry")
	alignment_entry :: proc "c" (record: rawptr) ---

	@(link_name = "weave_fiber_capture_fpu")
	capture_fpu :: proc "c" (out: ^[2]u64) ---
}

STACK_SIZE :: 256 * 1024

// FPCR rounding mode field (bits 22-23). Round to nearest is 0, round toward
// zero is 0b11. The rest of FPCR is left at the thread default.
FPCR_RMODE_MASK :: u64(0x00C0_0000)
FPCR_RZ         :: u64(0x00C0_0000)

// 1/10 rounds differently under the two modes.
// FPSR cumulative exception flags are bits 0-4 and change with every inexact
// result, so the FPSR checks compare only the bits above them: IDC (bit 7) and
// QC (bit 27) are set to different markers per thread.
FPSR_EXCEPTION_FLAGS :: u64(0x1F)
FPSR_IDC             :: u64(0x0000_0080)
FPSR_QC              :: u64(0x0800_0000)

fpsr_control :: proc(v: u64) -> u64 {
	return v &~ FPSR_EXCEPTION_FLAGS
}

RN_BITS_1_10  :: u64(0x3FB9_9999_9999_999A)
RTZ_BITS_1_10 :: u64(0x3FB9_9999_9999_9999)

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

	iterations :: 50_000
	ea, eb: u64 = 0, 1
	bad := 0
	prev_want: u64
	for i in 0 ..< iterations {
		weave.fiber_switch(&s.main, s.fiber)
		s.resumes += 1
		ea, eb = eb, ea + eb
		if s.fib_a != ea || s.fib_b != eb { bad += 1 }

		// The deep call yields before it returns, so s.deep_sum still holds the
		// previous iteration's result here.
		if i > 0 && s.deep_sum != prev_want + 40 { bad += 1 }
		prev_want = s.x
		for d := 40; d > 0; d -= 1 {
			prev_want = prev_want * 31 + u64(d)
		}
	}
	testing.expectf(t, bad == 0, "ping-pong mismatches: %d", bad)
	testing.expectf(t, s.bad_depth == 0, "nested frame locals changed: %d", s.bad_depth)
	testing.expect_value(t, s.resumes, iterations)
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
	id := f.index
	for {
		if id != f.index { f.arg_bad += 1 }
		local := id * 7 + 1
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

	rounds := 20_000
	for _ in 0 ..< rounds {
		for i in 0 ..< len(fibs) {
			weave.fiber_switch(&sched, fibs[i].ctx)
		}
	}
	for i in 0 ..< len(fibs) {
		testing.expect_value(t, fibs[i].arg_bad, 0)
		testing.expect_value(t, fibs[i].acc, rr_expected(u64(i), rounds - 1))
	}
}

// ---------------------------------------------------------------------------
// 3. Entry stack alignment on a misaligned stack start. AAPCS64 requires
// sp % 16 == 0 at all times, so the entry must see 0.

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
	testing.expect_value(t, rec.rsp_mod16, u64(0))
}

// ---------------------------------------------------------------------------
// 4. SIMD locals (NEON, v registers) live across switches in a fiber.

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
test_simd_locals_across_switch :: proc(t: ^testing.T) {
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
	testing.expect_value(t, simd.extract(s.sum, 0), f32(1.5 * 999))
	testing.expect_value(t, simd.extract(s.sum, 3), f32(6.0 * 999))
}

// ---------------------------------------------------------------------------
// 5. Callee-saved canaries. The scheduler and two fibers set x19..x29 and
// d8..d15 to their own values before every switch, then check them on resume.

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
test_callee_saved_canaries :: proc(t: ^testing.T) {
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
		fibs[i].magic = 0x1000_0000 + u64(i) * 0x1000
		fibs[i].ctx = weave.fiber_prepare(stacks[i], canary_entry, &fibs[i])
		if fibs[i].ctx == nil {
			testing.expect(t, false, "prepare returned nil")
			return
		}
	}

	sched_mism: u64
	sched_magic: u64 = 0x5555_0000
	iterations := 50_000
	for i in 0 ..< iterations {
		sched_mism += canary_switch(&sched, fibs[i % 2].ctx, sched_magic)
	}
	// Mismatches are only visible after a fiber resumes, so do one more round
	// trip per fiber to collect them.
	for i in 0 ..< 2 {
		sched_mism += canary_switch(&sched, fibs[i].ctx, sched_magic)
	}
	testing.expect_value(t, sched_mism, u64(0))
	testing.expect_value(t, fibs[0].mism, u64(0))
	testing.expect_value(t, fibs[1].mism, u64(0))
}

// ---------------------------------------------------------------------------
// 6. FPCR and FPSR per fiber. A fiber sets round-toward-zero and its own FPSR
// marker, keeps a live double across switches, and the main fiber keeps
// round-to-nearest and a different FPSR marker. A new fiber must start with
// the FPCR and FPSR of the thread that prepared it.

Fpu_Shared :: struct {
	main:        weave.Fiber_Context,
	fiber:       weave.Fiber_Context,
	num, den:    f64,
	first_state: [2]u64,
	state_bad:   int,
	float_bad:   int,
	resumes:     int,
}

fpcr_control :: proc(v: u64) -> u64 {
	return v & FPCR_RMODE_MASK
}

fpu_entry :: proc "c" (arg: rawptr) {
	context = runtime.default_context()
	s := (^Fpu_Shared)(arg)
	capture_fpu(&s.first_state)
	set_fpcr(FPCR_RZ)
	set_fpsr(FPSR_QC)
	acc: f64 = 0.25
	for {
		keep := acc
		weave.fiber_switch(&s.fiber, s.main)
		if acc != keep { s.float_bad += 1 }
		if transmute(u64)(s.num / s.den) != RTZ_BITS_1_10 { s.float_bad += 1 }
		state: [2]u64
		capture_fpu(&state)
		if fpcr_control(state[0]) != FPCR_RZ { s.state_bad += 1 }
		if fpsr_control(state[1]) != FPSR_QC { s.state_bad += 1 }
		acc = acc * 1.25 + s.num
	}
}

@(test)
test_fpcr_fpsr_state_per_fiber :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	// Thread state at prepare time: round to nearest.
	set_fpcr(0)
	set_fpsr(FPSR_IDC)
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
		if transmute(u64)(s.num / s.den) != RN_BITS_1_10 { main_bad += 1 }
		state: [2]u64
		capture_fpu(&state)
		if fpcr_control(state[0]) != 0 { main_bad += 1 }
		if fpsr_control(state[1]) != FPSR_IDC { main_bad += 1 }
		s.resumes += 1
	}
	testing.expect_value(t, main_bad, 0)
	testing.expect_value(t, s.float_bad, 0)
	testing.expect_value(t, s.state_bad, 0)
	testing.expect_value(t, fpcr_control(s.first_state[0]), u64(0))
	testing.expect_value(t, fpsr_control(s.first_state[1]), FPSR_IDC)
}

// ---------------------------------------------------------------------------
// 7. Stack allocation honours the kernel page size.

@(test)
test_stack_usable_region_is_page_multiple :: proc(t: ^testing.T) {
	testing.expect(t, mem.PAGE_SIZE > 0 && mem.PAGE_SIZE & (mem.PAGE_SIZE - 1) == 0,
		"page size is not a power of two")
	testing.expect(t, weave.FIBER_STACK_GUARD_SIZE % mem.PAGE_SIZE == 0,
		"guard size is not a whole number of pages")

	stack, ok := weave.fiber_stack_alloc(1)
	testing.expect(t, ok, "fiber_stack_alloc(1) failed")
	if !ok { return }
	defer weave.fiber_stack_free(stack)
	testing.expect_value(t, len(stack) % mem.PAGE_SIZE, 0)
	testing.expect_value(t, len(stack), mem.PAGE_SIZE)

	// The usable region must be writable from its first to its last byte.
	stack[0] = 0xA5
	stack[len(stack) - 1] = 0x5A
	testing.expect_value(t, stack[0], u8(0xA5))
	testing.expect_value(t, stack[len(stack) - 1], u8(0x5A))
}

@(test)
test_stack_alloc_rejects_bad_sizes :: proc(t: ^testing.T) {
	_, ok0 := weave.fiber_stack_alloc(0)
	testing.expect(t, !ok0, "size 0 accepted")
	_, okn := weave.fiber_stack_alloc(-1)
	testing.expect(t, !okn, "negative size accepted")
}
