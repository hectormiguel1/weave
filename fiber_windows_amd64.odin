package weave

import win "core:sys/windows"

// A Windows fiber is owned by the OS thread that created it. The worker's
// converted thread fiber is the scheduler context; task fibers are suspended
// and resumed only by that worker and are deleted from the scheduler context.
Fiber_Context :: distinct rawptr

FIBER_FLAG_FLOAT_SWITCH :: 0x1

foreign import kernel32_fiber "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32_fiber {
	@(link_name = "ConvertThreadToFiberEx")
	convert_thread_to_fiber_ex :: proc(parameter: win.LPVOID, flags: win.DWORD) -> win.LPVOID ---

	@(link_name = "CreateFiberEx")
	create_fiber_ex :: proc(
		commit_size, reserve_size: win.SIZE_T, flags: win.DWORD,
		start: win.LPFIBER_START_ROUTINE, parameter: win.LPVOID,
	) -> win.LPVOID ---

	@(link_name = "ConvertFiberToThread")
	convert_fiber_to_thread :: proc() -> win.BOOL ---
}

// Scheduler workers are newly-created OS threads, so a failed conversion is a
// startup error rather than a fiber that this runtime can adopt and later undo.
fiber_worker_open :: proc() -> (Fiber_Context, bool) {
	handle := convert_thread_to_fiber_ex(nil, FIBER_FLAG_FLOAT_SWITCH)
	return Fiber_Context(handle), handle != nil
}

// The caller must be back on the converted thread fiber and have deleted every
// task fiber before it closes the conversion.
fiber_worker_close :: proc() -> bool { return bool(convert_fiber_to_thread()) }

// Win32 declares the start routine with the system ABI. Odin's task trampoline
// is shared with the Linux backends, so this exact-signature wrapper bridges
// the entry point and guarantees that a task fiber never returns to Windows.
fiber_task_start :: proc "system" (parameter: win.LPVOID) {
	task_trampoline(parameter)
	for {}
}

fiber_task_create :: proc(stack_reserve: int, start: win.LPFIBER_START_ROUTINE, parameter: rawptr) -> Fiber_Context {
	if stack_reserve <= 0 || start == nil { return nil }
	handle := create_fiber_ex(
		0,
		win.SIZE_T(stack_reserve),
		FIBER_FLAG_FLOAT_SWITCH,
		start,
		parameter,
	)
	return Fiber_Context(handle)
}

// `from` is retained in the shared scheduler interface. Windows stores the
// suspended state in the native fiber object, so SwitchToFiber needs only the
// destination handle.
fiber_switch :: proc(from: ^Fiber_Context, to: Fiber_Context) {
	_ = from
	assert(to != nil, "SwitchToFiber requires a live destination")
	win.SwitchToFiber(rawptr(to))
}

// DeleteFiber is legal only after the task fiber has switched back to its
// worker's converted thread fiber.
fiber_task_delete :: proc(fiber: Fiber_Context) -> bool {
	if fiber == nil { return false }
	win.DeleteFiber(rawptr(fiber))
	return true
}
