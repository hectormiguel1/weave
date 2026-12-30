package fiber_abi_darwin_test

// Real-switch tests for Darwin fibers (arm64 and amd64). Run with -define:ODIN_TEST_THREADS=1.

import "base:intrinsics"
import "core:c"
import "core:mem"
import "core:sys/posix"
import "core:testing"

import weave "../.."

STACK_SIZE :: 256 * 1024
ROUNDS :: 64

alloc_stack_or_fail :: proc(t: ^testing.T, size: int = STACK_SIZE) -> []byte {
	stack, ok := weave.fiber_stack_alloc(size)
	testing.expect(t, ok, "fiber_stack_alloc failed")
	return stack
}

expect_guard_fault :: proc(t: ^testing.T, addr: uintptr, label: string) {
	pid := posix.fork()
	if pid < 0 { testing.expect(t, false, "fork failed"); return }
	if pid == 0 {
		dfl: posix.sigaction_t
		posix.sigaction(.SIGSEGV, &dfl, nil)
		posix.sigaction(.SIGBUS, &dfl, nil)
		no_core := posix.rlimit{rlim_cur = 0, rlim_max = 0}
		posix.setrlimit(.CORE, &no_core)
		intrinsics.volatile_store((^u8)(addr), 1)
		posix._exit(0)
	}
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid && posix.WIFSIGNALED(status), label)
}

@(test)
test_darwin_stack_alloc_and_guard :: proc(t: ^testing.T) {
	page := mem.PAGE_SIZE
	testing.expect(t, page > 0 && page & (page - 1) == 0 && weave.FIBER_STACK_GUARD_SIZE % page == 0)
	when ODIN_OS == .Darwin && ODIN_ARCH == .arm64 { testing.expect_value(t, page, 16 * 1024) }

	one, ok1 := weave.fiber_stack_alloc(1)
	if testing.expect(t, ok1) {
		defer weave.fiber_stack_free(one)
		testing.expect(t, len(one) == page && uintptr(raw_data(one)) % uintptr(page) == 0)
	}
	two, ok2 := weave.fiber_stack_alloc(page + 1)
	if testing.expect(t, ok2) {
		defer weave.fiber_stack_free(two)
		testing.expect_value(t, len(two), 2 * page)
	}
	for sz in ([3]int{0, -1, max(int)}) {
		_, ok := weave.fiber_stack_alloc(sz)
		testing.expect(t, !ok)
	}
	weave.fiber_stack_free(nil)
	weave.fiber_stack_free({})

	wr := alloc_stack_or_fail(t, 3 * page + 1)
	if len(wr) == 0 { return }
	defer weave.fiber_stack_free(wr)
	for i := 0; i < len(wr); i += page { wr[i] = u8(i / page + 1) }
	wr[len(wr) - 1] = 0xEE
	for i := 0; i < len(wr); i += page { testing.expect_value(t, wr[i], u8(i / page + 1)) }
	testing.expect_value(t, wr[len(wr) - 1], u8(0xEE))

	for _ in 0..<64 {
		st, ok := weave.fiber_stack_alloc(STACK_SIZE)
		if !testing.expect(t, ok) { return }
		st[0] = 1
		weave.fiber_stack_free(st)
	}

	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)
	base := uintptr(raw_data(stack))
	expect_guard_fault(t, base - 1, "write just below usable stack did not fault")
	expect_guard_fault(t, base - uintptr(weave.FIBER_STACK_GUARD_SIZE), "write at start of guard did not fault")
}

@(test)
test_darwin_prepare_switch_canary_align_and_fp :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)
	noop := proc "c" (_: rawptr) { for {} }
	testing.expect(t, weave.fiber_prepare(stack, nil, nil) == nil)
	testing.expect(t, weave.fiber_prepare(stack[:weave.FIBER_MIN_STACK_SIZE - 1], noop, nil) == nil)
	testing.expect(t, weave.fiber_prepare(stack[:weave.FIBER_MIN_STACK_SIZE], noop, nil) != nil)

	Pingpong :: struct { main, fiber: weave.Fiber_Context, count: int, done: bool }
	pp: Pingpong
	pp.fiber = weave.fiber_prepare(stack, proc "c" (arg: rawptr) {
		s := (^Pingpong)(arg)
		for _ in 0..<ROUNDS { s.count += 1; weave.fiber_switch(&s.fiber, s.main) }
		s.done = true
		weave.fiber_switch(&s.fiber, s.main)
		for {}
	}, &pp)
	if !testing.expect(t, pp.fiber != nil) { return }
	for i in 0..<ROUNDS + 1 {
		weave.fiber_switch(&pp.main, pp.fiber)
		if i < ROUNDS { testing.expect_value(t, pp.count, i + 1) }
	}
	testing.expect(t, pp.done && pp.count == ROUNDS)

	Canary :: struct { main, fiber: weave.Fiber_Context, main_bad, fiber_bad: u64, done: bool }
	cs: Canary
	cs.fiber = weave.fiber_prepare(stack, proc "c" (arg: rawptr) {
		s := (^Canary)(arg)
		for i in 0..<ROUNDS { s.fiber_bad += canary_switch(&s.fiber, s.main, u64(0x2000_0000) + u64(i) * 0x100) }
		s.done = true
		weave.fiber_switch(&s.fiber, s.main)
		for {}
	}, &cs)
	if !testing.expect(t, cs.fiber != nil) { return }
	for i in 0..<ROUNDS + 1 { cs.main_bad += canary_switch(&cs.main, cs.fiber, u64(0x1000_0000) + u64(i) * 0x100) }
	testing.expect(t, cs.done && cs.main_bad == 0 && cs.fiber_bad == 0)

	Probe :: struct { main, fiber: weave.Fiber_Context, sp: uintptr }
	pr: Probe
	pr.fiber = weave.fiber_prepare(stack, proc "c" (arg: rawptr) {
		s := (^Probe)(arg)
		s.sp = sp_probe()
		weave.fiber_switch(&s.fiber, s.main)
		for {}
	}, &pr)
	if !testing.expect(t, pr.fiber != nil) { return }
	weave.fiber_switch(&pr.main, pr.fiber)
	testing.expect(t, pr.sp % 16 == uintptr(PROBE_SP_MOD16) &&
		pr.sp > uintptr(raw_data(stack)) && pr.sp <= uintptr(raw_data(stack)) + uintptr(len(stack)))

	Fp :: struct { main, fiber: weave.Fiber_Context, fiber_fp: u64 }
	saved := get_fp_control()
	defer set_fp_control(saved)
	set_fp_control((saved &~ FP_ROUND_MASK) | FP_ROUND_ZERO)
	fp: Fp
	fp.fiber = weave.fiber_prepare(stack, proc "c" (arg: rawptr) {
		s := (^Fp)(arg)
		s.fiber_fp = get_fp_control()
		weave.fiber_switch(&s.fiber, s.main)
		for {}
	}, &fp)
	set_fp_control(saved)
	if !testing.expect(t, fp.fiber != nil) { return }
	weave.fiber_switch(&fp.main, fp.fiber)
	testing.expect(t, (fp.fiber_fp & FP_ROUND_MASK) == FP_ROUND_ZERO &&
		(get_fp_control() & FP_ROUND_MASK) == (saved & FP_ROUND_MASK))
}
