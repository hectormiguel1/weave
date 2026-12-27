#+private

package weave

import "core:sys/posix"

fiber_stack_map :: proc "contextless" (total: uint) -> rawptr {
	mapping := posix.mmap(nil, total, {.READ, .WRITE}, {.PRIVATE, .ANONYMOUS})
	if mapping == nil || mapping == posix.MAP_FAILED { return nil }

	if guard_result := posix.mprotect(mapping, FIBER_STACK_GUARD_SIZE, {}); guard_result != .OK {
		_ = posix.munmap(mapping, total)
		return nil
	}

	return mapping
}

fiber_stack_unmap :: proc "contextless" (mapping: rawptr, total: uint) {
	_ = posix.munmap(mapping, total)
}
