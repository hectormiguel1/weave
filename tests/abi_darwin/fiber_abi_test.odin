#+test
package fiber_abi_darwin_test

// Real-switch tests for the Darwin fiber primitives, shared by darwin_arm64 and
// darwin_amd64. The per-architecture bindings are in abi_helpers_darwin_*.odin.
// Run on a Mac, one test thread, because the FP probes and fork-based guard
// checks assume the thread that prepares a fiber is the one that resumes it.
// For cross-target compilation and linking, use `odin run tools/weave-tool -- check-darwin`. Its
// arm64 assembly step uses clang and its amd64 assembly step uses NASM:
//   odin test tests/abi_darwin -define:ODIN_TEST_THREADS=1 -target:darwin_arm64
//   odin test tests/abi_darwin -define:ODIN_TEST_THREADS=1 -target:darwin_amd64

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

// ---------------------------------------------------------------------------
// 1. Stack allocation honours the system page size and rejects bad sizes.

@(test)
test_stack_page_size_is_valid :: proc(t: ^testing.T) {
	testing.expect(t, mem.PAGE_SIZE > 0 && mem.PAGE_SIZE & (mem.PAGE_SIZE - 1) == 0,
		"page size is not a power of two")
	testing.expect(t, weave.FIBER_STACK_GUARD_SIZE % mem.PAGE_SIZE == 0,
		"guard size is not a whole number of pages")
	// Apple Silicon maps 16 KiB pages to native arm64 processes. The stack code
	// reads mem.PAGE_SIZE, so this asserts that sysconf agrees with that value.
	when ODIN_OS == .Darwin && ODIN_ARCH == .arm64 {
		testing.expect_value(t, mem.PAGE_SIZE, 16 * 1024)
	}
}

@(test)
test_stack_alloc_rounds_to_pages :: proc(t: ^testing.T) {
	page := mem.PAGE_SIZE

	one, ok1 := weave.fiber_stack_alloc(1)
	testing.expect(t, ok1, "fiber_stack_alloc(1) failed")
	if ok1 {
		defer weave.fiber_stack_free(one)
		testing.expect_value(t, len(one), page)
		testing.expect_value(t, uintptr(raw_data(one)) % uintptr(page), 0)
	}

	two, ok2 := weave.fiber_stack_alloc(page + 1)
	testing.expect(t, ok2, "fiber_stack_alloc(page+1) failed")
	if ok2 {
		defer weave.fiber_stack_free(two)
		testing.expect_value(t, len(two), 2 * page)
	}
}

@(test)
test_stack_alloc_rejects_bad_sizes :: proc(t: ^testing.T) {
	_, ok0 := weave.fiber_stack_alloc(0)
	testing.expect(t, !ok0, "size 0 accepted")
	_, okn := weave.fiber_stack_alloc(-1)
	testing.expect(t, !okn, "negative size accepted")
	_, okmax := weave.fiber_stack_alloc(max(int))
	testing.expect(t, !okmax, "size max(int) accepted")

	// Freeing nil or empty is a no-op.
	weave.fiber_stack_free(nil)
	weave.fiber_stack_free({})
}

@(test)
test_stack_usable_region_is_writable :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t, 3 * mem.PAGE_SIZE + 1)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	for i := 0; i < len(stack); i += mem.PAGE_SIZE {
		stack[i] = u8(i / mem.PAGE_SIZE + 1)
	}
	stack[len(stack) - 1] = 0xEE
	for i := 0; i < len(stack); i += mem.PAGE_SIZE {
		testing.expect_value(t, stack[i], u8(i / mem.PAGE_SIZE + 1))
	}
	testing.expect_value(t, stack[len(stack) - 1], u8(0xEE))
}

@(test)
test_stack_alloc_free_cycles :: proc(t: ^testing.T) {
	for _ in 0 ..< 64 {
		stack, ok := weave.fiber_stack_alloc(STACK_SIZE)
		if !ok {
			testing.expect(t, false, "fiber_stack_alloc failed during cycling")
			return
		}
		stack[0] = 1
		weave.fiber_stack_free(stack)
	}
}

// ---------------------------------------------------------------------------
// 2. The guard below each stack faults. Each probe runs in a child process, so a
// successful write would exit 0 in the child and be reported as a failure.

guard_probe_child :: proc(addr: uintptr) -> ! {
	// The test runner installs its own SIGSEGV and SIGBUS handlers, which wait on
	// runner state that a single forked thread cannot finish. A zeroed sigaction
	// has a null handler, which is SIG_DFL, so the child dies from the fault.
	default_action: posix.sigaction_t
	posix.sigaction(.SIGSEGV, &default_action, nil)
	posix.sigaction(.SIGBUS, &default_action, nil)
	// Zero core limit: the expected fault must not leave a core file behind.
	no_core := posix.rlimit{rlim_cur = 0, rlim_max = 0}
	posix.setrlimit(.CORE, &no_core)
	intrinsics.volatile_store((^u8)(addr), 1)
	posix._exit(0)
}

// Forks a child that writes one byte at addr and checks that the child dies from
// a signal (SIGBUS or SIGSEGV on Darwin).
expect_guard_fault :: proc(t: ^testing.T, addr: uintptr, label: string) {
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork failed")
		return
	}
	if pid == 0 {
		guard_probe_child(addr)
	}
	status: c.int
	waited := posix.waitpid(pid, &status, {})
	testing.expect(t, waited == pid, "waitpid failed")
	testing.expect(t, posix.WIFSIGNALED(status), label)
}

@(test)
test_stack_guard_faults_below_usable :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	base := uintptr(raw_data(stack))
	// The byte just below the usable region is the top of the guard.
	expect_guard_fault(t, base - 1, "write just below usable stack did not fault")
	// The lowest byte of the guard, which is the start of the mapping.
	expect_guard_fault(t, base - uintptr(weave.FIBER_STACK_GUARD_SIZE), "write at start of guard did not fault")
}

// ---------------------------------------------------------------------------
// 3. Prepare rejects invalid inputs and accepts the minimum stack.

@(test)
test_prepare_rejects_invalid_inputs :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	testing.expect(t, weave.fiber_prepare(stack, nil, nil) == nil, "nil entry accepted")
	small := stack[:weave.FIBER_MIN_STACK_SIZE - 1]
	testing.expect(t, weave.fiber_prepare(small, noop_entry, nil) == nil, "undersized stack accepted")
	minimum := stack[:weave.FIBER_MIN_STACK_SIZE]
	testing.expect(t, weave.fiber_prepare(minimum, noop_entry, nil) != nil, "minimum stack rejected")
}

noop_entry :: proc "c" (arg: rawptr) {
	for {}
}

// ---------------------------------------------------------------------------
// 4. First entry, ping-pong switching and locals across many switches.

Pingpong :: struct {
	main:   weave.Fiber_Context,
	fiber:  weave.Fiber_Context,
	count:  int,
	done:   bool,
}

pingpong_entry :: proc "c" (arg: rawptr) {
	s := (^Pingpong)(arg)
	for _ in 0 ..< ROUNDS {
		s.count += 1
		weave.fiber_switch(&s.fiber, s.main)
	}
	s.done = true
	weave.fiber_switch(&s.fiber, s.main)
	for {}
}

@(test)
test_pingpong_switches :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	s: Pingpong
	s.fiber = weave.fiber_prepare(stack, pingpong_entry, &s)
	testing.expect(t, s.fiber != nil, "prepare returned nil")
	if s.fiber == nil { return }

	for i in 0 ..< ROUNDS + 1 {
		weave.fiber_switch(&s.main, s.fiber)
		if i < ROUNDS {
			testing.expect_value(t, s.count, i + 1)
		}
	}
	testing.expect(t, s.done, "fiber did not reach its final switch")
	testing.expect_value(t, s.count, ROUNDS)
}

// ---------------------------------------------------------------------------
// 5. Callee-saved registers survive switches in both directions.

Canary :: struct {
	main:      weave.Fiber_Context,
	fiber:     weave.Fiber_Context,
	main_bad:  u64,
	fiber_bad: u64,
	done:      bool,
}

CANARY_MAIN_MAGIC  :: u64(0x1000_0000)
CANARY_FIBER_MAGIC :: u64(0x2000_0000)

canary_entry :: proc "c" (arg: rawptr) {
	s := (^Canary)(arg)
	for i in 0 ..< ROUNDS {
		s.fiber_bad += canary_switch(&s.fiber, s.main, CANARY_FIBER_MAGIC + u64(i) * 0x100)
	}
	s.done = true
	weave.fiber_switch(&s.fiber, s.main)
	for {}
}

@(test)
test_callee_saved_registers_survive_switches :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	s: Canary
	s.fiber = weave.fiber_prepare(stack, canary_entry, &s)
	testing.expect(t, s.fiber != nil, "prepare returned nil")
	if s.fiber == nil { return }

	// Each main-side call resumes the fiber, which checks its own canaries and
	// returns to here; this call then checks the main-side canaries on resume.
	for i in 0 ..< ROUNDS + 1 {
		s.main_bad += canary_switch(&s.main, s.fiber, CANARY_MAIN_MAGIC + u64(i) * 0x100)
	}
	testing.expect(t, s.done, "fiber did not reach its final switch")
	testing.expect_value(t, s.main_bad, u64(0))
	testing.expect_value(t, s.fiber_bad, u64(0))
}

// ---------------------------------------------------------------------------
// 6. The first entry sees the ABI stack alignment.

Probe :: struct {
	main:  weave.Fiber_Context,
	fiber: weave.Fiber_Context,
	sp:    uintptr,
}

probe_entry :: proc "c" (arg: rawptr) {
	s := (^Probe)(arg)
	s.sp = sp_probe()
	weave.fiber_switch(&s.fiber, s.main)
	for {}
}

@(test)
test_first_entry_stack_alignment :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	s: Probe
	s.fiber = weave.fiber_prepare(stack, probe_entry, &s)
	testing.expect(t, s.fiber != nil, "prepare returned nil")
	if s.fiber == nil { return }
	weave.fiber_switch(&s.main, s.fiber)

	testing.expect_value(t, s.sp % 16, uintptr(PROBE_SP_MOD16))
	// The probe must land inside the stack that was handed to prepare.
	testing.expect(t, s.sp > uintptr(raw_data(stack)) && s.sp <= uintptr(raw_data(stack)) + uintptr(len(stack)),
		"entry sp is outside the stack")
}

// ---------------------------------------------------------------------------
// 7. A fiber starts with the FP control of the thread that prepared it, not the
// thread that first switches to it.

Fp_State :: struct {
	main:      weave.Fiber_Context,
	fiber:     weave.Fiber_Context,
	fiber_fp:  u64,
}

fp_entry :: proc "c" (arg: rawptr) {
	s := (^Fp_State)(arg)
	s.fiber_fp = get_fp_control()
	weave.fiber_switch(&s.fiber, s.main)
	for {}
}

@(test)
test_fiber_inherits_fp_control_from_prepare :: proc(t: ^testing.T) {
	stack := alloc_stack_or_fail(t)
	if len(stack) == 0 { return }
	defer weave.fiber_stack_free(stack)

	saved := get_fp_control()
	defer set_fp_control(saved)

	// Prepare under round-toward-zero, then restore the caller's mode before the
	// first switch, so the fiber's mode can only come from the prepared frame.
	set_fp_control((saved &~ FP_ROUND_MASK) | FP_ROUND_ZERO)
	s: Fp_State
	s.fiber = weave.fiber_prepare(stack, fp_entry, &s)
	set_fp_control(saved)
	testing.expect(t, s.fiber != nil, "prepare returned nil")
	if s.fiber == nil { return }

	weave.fiber_switch(&s.main, s.fiber)
	testing.expect_value(t, s.fiber_fp & FP_ROUND_MASK, FP_ROUND_ZERO)
	testing.expect_value(t, get_fp_control() & FP_ROUND_MASK, saved & FP_ROUND_MASK)
}
