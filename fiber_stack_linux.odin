#+private

package weave

import "core:sys/linux"

fiber_stack_map :: proc "contextless" (total: uint) -> rawptr {
	mapping, errno := linux.mmap(
		0,
		total,
		{.READ, .WRITE},
		{.PRIVATE, .ANONYMOUS, .NORESERVE, .STACK},
	)
	if errno != .NONE || mapping == nil { return nil }

	if guard_errno := linux.mprotect(mapping, FIBER_STACK_GUARD_SIZE, {}); guard_errno != .NONE {
		_ = linux.munmap(mapping, total)
		return nil
	}

	return mapping
}

fiber_stack_unmap :: proc "contextless" (mapping: rawptr, total: uint) {
	_ = linux.munmap(mapping, total)
}
