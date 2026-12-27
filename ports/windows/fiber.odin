package windows

import win "core:sys/windows"

// Thread_Fiber owns the conversion only when this wrapper performed it.
// Workers must call close on the same OS thread that called open.
Thread_Fiber :: struct {
	fiber: rawptr,
	converted_here: bool,
}

Fiber :: struct {
	handle: rawptr,
}

// FIBER_FLAG_FLOAT_SWITCH is 0x1 in winbase.h. It must be passed to both the
// thread conversion and CreateFiberEx so floating-point state is saved on every
// switch between the base thread fiber and its children.
FIBER_FLAG_FLOAT_SWITCH :: 0x1

// core:sys/windows declares none of these four exports. Each binding names its
// Win32 export with link_name, because the snake_case Odin name would otherwise
// be used as the linker symbol and fail to resolve.
foreign import kernel32_fiber "system:Kernel32.lib"
@(default_calling_convention = "system")
foreign kernel32_fiber {
	@(link_name = "ConvertThreadToFiberEx")
	convert_thread_to_fiber_ex :: proc(parameter: win.LPVOID, flags: win.DWORD) -> win.LPVOID ---

	@(link_name = "CreateFiberEx")
	create_fiber_ex :: proc(commit_size, reserve_size: win.SIZE_T, flags: win.DWORD, start: win.LPFIBER_START_ROUTINE, parameter: win.LPVOID) -> win.LPVOID ---

	@(link_name = "ConvertFiberToThread")
	convert_fiber_to_thread :: proc() -> win.BOOL ---

	@(link_name = "IsThreadAFiber")
	is_thread_a_fiber :: proc() -> win.BOOL ---
}

// open adopts an already converted fiber, or converts the current worker thread.
// The converted fiber remains owned by the OS thread and is never deleted here.
thread_fiber_open :: proc() -> (Thread_Fiber, bool) {
	if bool(is_thread_a_fiber()) {
		return {nil, false}, true
	}
	fiber := convert_thread_to_fiber_ex(nil, FIBER_FLAG_FLOAT_SWITCH)
	if fiber == nil { return {}, false }
	return {fiber, true}, true
}

// close restores a thread converted by thread_fiber_open. Call only after all
// child fibers have been deleted and execution has returned to the base fiber.
thread_fiber_close :: proc(owner: ^Thread_Fiber) -> bool {
	if owner == nil { return false }
	if owner.converted_here && !bool(convert_fiber_to_thread()) { return false }
	owner^ = {}
	return true
}

fiber_create :: proc(stack_reserve: uint, start: win.LPFIBER_START_ROUTINE, parameter: rawptr) -> (Fiber, bool) {
	if start == nil { return {}, false }
	fiber := create_fiber_ex(0, win.SIZE_T(stack_reserve), FIBER_FLAG_FLOAT_SWITCH, start, parameter)
	return {fiber}, fiber != nil
}

fiber_switch :: proc(fiber: Fiber) {
	if fiber.handle != nil { win.SwitchToFiber(fiber.handle) }
}

// Delete only a suspended fiber, never the currently running fiber.
fiber_delete :: proc(fiber: ^Fiber) -> bool {
	if fiber == nil || fiber.handle == nil { return false }
	win.DeleteFiber(fiber.handle)
	fiber^ = {}
	return true
}
