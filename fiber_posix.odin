#+build linux, darwin

package weave

import "base:sanitizer"

// The saved register layout depends on the CPU. The object format and
// symbol spelling depend on the OS. Keep the assembly in its native format.
when ODIN_ARCH == .arm64 {
	when ODIN_OS == .Linux {
		foreign import fiber_asm "fiber_linux_arm64.asm"
	} else {
		foreign import fiber_asm "fiber_darwin_arm64.asm"
	}
	@(private = "file") Fiber_FPU :: [2]u64
	@(private = "file") FIBER_BOOTSTRAP_FRAME_SIZE :: 176
} else when ODIN_ARCH == .amd64 {
	when ODIN_OS == .Linux {
		foreign import fiber_asm "fiber_linux_amd64.asm"
	} else {
		foreign import fiber_asm "fiber_darwin_amd64.asm"
	}
	@(private = "file") Fiber_FPU :: [2]u32
	@(private = "file") FIBER_BOOTSTRAP_FRAME_SIZE :: 64
} else {
	#panic("Weave requires arm64 or amd64")
}

Fiber_Context :: distinct rawptr
FIBER_MIN_STACK_SIZE :: 4 * 1024

foreign fiber_asm {
	// Save the current stack pointer in from and resume to. A suspended
	// context may be resumed exactly once until its next suspension.
	@(link_name = "weave_fiber_switch")
	fiber_switch :: proc "c" (from: ^Fiber_Context, to: Fiber_Context) ---

	@(link_name = "weave_fiber_trampoline_address", private = "file")
	_fiber_trampoline_address :: proc "c" () -> rawptr ---

	@(link_name = "weave_fiber_capture_fpu", private = "file")
	_fiber_capture_fpu :: proc "c" (out: ^Fiber_FPU) ---
}

// The first switch calls entry(arg) with the caller's floating-point state.
// The stack must outlive the fiber. Returning from entry traps.
fiber_prepare :: proc "contextless" (stack: []byte, entry: proc "c" (rawptr), arg: rawptr) -> Fiber_Context {
	if entry == nil || len(stack) < FIBER_MIN_STACK_SIZE { return nil }
	base := uintptr(raw_data(stack))
	end := base + uintptr(len(stack))
	if end < base { return nil }

	// A completed fiber leaves ASan red zones in the stack cache.
	sanitizer.address_unpoison_rawptr(raw_data(stack), len(stack))
	frame := (end &~ uintptr(15)) - FIBER_BOOTSTRAP_FRAME_SIZE
	slots := (^[FIBER_BOOTSTRAP_FRAME_SIZE / size_of(uintptr)]uintptr)(frame)
	slots^ = {}
	when ODIN_ARCH == .arm64 {
		slots[0] = uintptr(cast(rawptr)entry) // x19
		slots[1] = uintptr(arg)               // x20
		slots[11] = uintptr(_fiber_trampoline_address()) // x30
		_fiber_capture_fpu((^Fiber_FPU)(frame + 160)) // FPCR and FPSR
	} else {
		fpu: Fiber_FPU
		_fiber_capture_fpu(&fpu)
		(^u32)(frame)^ = fpu[0]               // MXCSR
		(^u16)(frame + 4)^ = u16(fpu[1])      // x87 control word
		slots[3] = uintptr(arg)               // r13
		slots[4] = uintptr(cast(rawptr)entry) // r12
		slots[7] = uintptr(_fiber_trampoline_address())
	}
	return Fiber_Context(rawptr(frame))
}
