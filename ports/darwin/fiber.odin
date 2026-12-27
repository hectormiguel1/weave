package weave_darwin

Fiber_Context :: distinct rawptr
FIBER_MIN_STACK_SIZE :: 4 * 1024
@(private = "file") FIBER_FRAME_SIZE :: 176

foreign import fiber_asm "fiber_darwin_arm64.asm"
foreign fiber_asm {
	@(link_name = "weave_darwin_fiber_switch")
	fiber_switch :: proc "c" (from: ^Fiber_Context, to: Fiber_Context) ---
	@(link_name = "weave_darwin_fiber_trampoline_address", private = "file")
	fiber_trampoline_address :: proc "c" () -> rawptr ---
	@(link_name = "weave_darwin_fiber_capture_fpu", private = "file")
	fiber_capture_fpu :: proc "c" (out: ^[2]u64) ---
}

// Builds an AAPCS64 bootstrap frame. The aligned frame top is the SP seen by
// the first entry call; both entry and all ordinary callees therefore retain
// the Darwin arm64 16-byte stack alignment rule.
fiber_prepare :: proc "contextless" (stack: []byte, entry: proc "c" (rawptr), arg: rawptr) -> Fiber_Context {
	if entry == nil || len(stack) < FIBER_MIN_STACK_SIZE { return nil }
	base := uintptr(raw_data(stack))
	end := base + uintptr(len(stack))
	if end < base { return nil }
	top := end &~ uintptr(15)
	frame := top - FIBER_FRAME_SIZE
	slots := ([^]uintptr)(frame)
	for i in 0 ..< FIBER_FRAME_SIZE / size_of(uintptr) { slots[i] = 0 }
	slots[0] = uintptr(cast(rawptr)entry) // x19
	slots[1] = uintptr(arg) // x20
	slots[11] = uintptr(fiber_trampoline_address()) // x30
	fiber_capture_fpu((^[2]u64)(frame + 160))
	return Fiber_Context(rawptr(frame))
}
