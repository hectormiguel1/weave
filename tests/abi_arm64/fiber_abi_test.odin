package fiber_abi_test

// Real-switch ABI tests for Linux arm64 fibers. Run with -define:ODIN_TEST_THREADS=1.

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
FPCR_RMODE_MASK :: u64(0x00C0_0000)
FPCR_RZ :: u64(0x00C0_0000)
FPSR_EXCEPTION_FLAGS :: u64(0x1F)
FPSR_IDC :: u64(0x0000_0080)
FPSR_QC :: u64(0x0800_0000)
RN_BITS_1_10 :: u64(0x3FB9_9999_9999_999A)
RTZ_BITS_1_10 :: u64(0x3FB9_9999_9999_9999)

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
test_arm64_ping_pong_and_round_robin :: proc(t: ^testing.T) {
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
	iters :: 50_000
	ea, eb, prev_want: u64 = 0, 1, 0
	bad := 0
	for i in 0..<iters {
		weave.fiber_switch(&s.main, s.fiber)
		s.resumes += 1
		ea, eb = eb, ea + eb
		if s.fib_a != ea || s.fib_b != eb || (i > 0 && s.deep_sum != prev_want + 40) { bad += 1 }
		prev_want = s.x
		for d := 40; d > 0; d -= 1 { prev_want = prev_want * 31 + u64(d) }
	}
	testing.expect(t, bad == 0 && s.bad_depth == 0 && s.resumes == iters)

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
	rounds :: 20_000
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
test_arm64_alignment_simd_canaries_fpu_and_alloc :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	Align :: struct { rsp_mod16: u64, self, back: weave.Fiber_Context }
	rec: Align
	af := weave.fiber_prepare(stack[13:], alignment_entry, &rec)
	if !testing.expect(t, af != nil, "prepare returned nil") { return }
	weave.fiber_switch(&rec.back, af)
	testing.expect_value(t, rec.rsp_mod16, u64(0))

	Simd :: struct { main, fiber: weave.Fiber_Context, bad: int, sum: #simd[4]f32 }
	ss: Simd
	ss.fiber = weave.fiber_prepare(stack, proc "c" (arg: rawptr) {
		context = runtime.default_context()
		s := (^Simd)(arg)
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

	s2 := alloc_stack_or_fail(t)
	if len(s2) == 0 { return }
	defer weave.fiber_stack_free(s2)
	Canary :: struct { ctx: weave.Fiber_Context, sched: ^weave.Fiber_Context, magic, mism: u64 }
	sched: weave.Fiber_Context
	fibs: [2]Canary
	stacks := [2][]byte{stack, s2}
	for &f, i in fibs {
		f.sched, f.magic = &sched, 0x1000_0000 + u64(i) * 0x1000
		f.ctx = weave.fiber_prepare(stacks[i], proc "c" (arg: rawptr) {
			context = runtime.default_context()
			f := (^Canary)(arg)
			for { f.mism += canary_switch(&f.ctx, f.sched^, f.magic) }
		}, &f)
		if !testing.expect(t, f.ctx != nil, "prepare returned nil") { return }
	}
	sched_mism: u64
	for i in 0..<50_000 { sched_mism += canary_switch(&sched, fibs[i % 2].ctx, 0x5555_0000) }
	for i in 0..<2 { sched_mism += canary_switch(&sched, fibs[i].ctx, 0x5555_0000) }
	testing.expect(t, sched_mism == 0 && fibs[0].mism == 0 && fibs[1].mism == 0)

	Fpu :: struct { main, fiber: weave.Fiber_Context, num, den: f64, first: [2]u64, state_bad, float_bad: int }
	set_fpcr(0)
	set_fpsr(FPSR_IDC)
	fp := Fpu{num = 1, den = 10}
	fp.fiber = weave.fiber_prepare(stack, proc "c" (arg: rawptr) {
		context = runtime.default_context()
		s := (^Fpu)(arg)
		capture_fpu(&s.first)
		set_fpcr(FPCR_RZ)
		set_fpsr(FPSR_QC)
		acc: f64 = 0.25
		for {
			keep := acc
			weave.fiber_switch(&s.fiber, s.main)
			if acc != keep || transmute(u64)(s.num / s.den) != RTZ_BITS_1_10 { s.float_bad += 1 }
			st: [2]u64
			capture_fpu(&st)
			if (st[0] & FPCR_RMODE_MASK) != FPCR_RZ || (st[1] &~ FPSR_EXCEPTION_FLAGS) != FPSR_QC { s.state_bad += 1 }
			acc = acc * 1.25 + s.num
		}
	}, &fp)
	if !testing.expect(t, fp.fiber != nil, "prepare returned nil") { return }
	main_bad := 0
	for _ in 0..<10_000 {
		weave.fiber_switch(&fp.main, fp.fiber)
		st: [2]u64
		capture_fpu(&st)
		if transmute(u64)(fp.num / fp.den) != RN_BITS_1_10 || (st[0] & FPCR_RMODE_MASK) != 0 || (st[1] &~ FPSR_EXCEPTION_FLAGS) != FPSR_IDC {
			main_bad += 1
		}
	}
	testing.expect(t, main_bad == 0 && fp.float_bad == 0 && fp.state_bad == 0 &&
		(fp.first[0] & FPCR_RMODE_MASK) == 0 && (fp.first[1] &~ FPSR_EXCEPTION_FLAGS) == FPSR_IDC)

	// Page-multiple usable region and bad sizes.
	testing.expect(t, mem.PAGE_SIZE > 0 && mem.PAGE_SIZE & (mem.PAGE_SIZE - 1) == 0)
	testing.expect(t, weave.FIBER_STACK_GUARD_SIZE % mem.PAGE_SIZE == 0)
	one, ok := weave.fiber_stack_alloc(1)
	if testing.expect(t, ok) {
		defer weave.fiber_stack_free(one)
		one[0], one[len(one) - 1] = 0xA5, 0x5A
		testing.expect(t, len(one) == mem.PAGE_SIZE && one[0] == 0xA5 && one[len(one) - 1] == 0x5A)
	}
	_, ok0 := weave.fiber_stack_alloc(0)
	_, okn := weave.fiber_stack_alloc(-1)
	testing.expect(t, !ok0 && !okn)
}
