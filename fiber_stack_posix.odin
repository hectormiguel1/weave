#+build linux, darwin

package weave

import "core:mem"

FIBER_STACK_GUARD_SIZE :: 64 * 1024

// Round up to the system page size. The guard below the returned stack
// must occupy whole pages, including on 16 KiB and 64 KiB systems.
fiber_stack_alloc :: proc "contextless" (size: int) -> ([]byte, bool) {
	page := mem.PAGE_SIZE
	if page <= 0 || page & (page - 1) != 0 || FIBER_STACK_GUARD_SIZE % page != 0 { return nil, false }
	if size <= 0 || size > max(int) - (page - 1) { return nil, false }
	usable := (size + page - 1) &~ (page - 1)
	if usable > max(int) - FIBER_STACK_GUARD_SIZE { return nil, false }
	total := uint(FIBER_STACK_GUARD_SIZE + usable)

	mapping := fiber_stack_map(total)
	if mapping == nil { return nil, false }
	base := ([^]byte)(uintptr(mapping) + FIBER_STACK_GUARD_SIZE)
	return base[:usable], true
}

// Supply the exact usable slice from fiber_stack_alloc to free both regions.
fiber_stack_free :: proc "contextless" (stack: []byte) {
	if len(stack) == 0 || raw_data(stack) == nil { return }
	mapping := rawptr(uintptr(raw_data(stack)) - FIBER_STACK_GUARD_SIZE)
	total := uint(FIBER_STACK_GUARD_SIZE + len(stack))
	fiber_stack_unmap(mapping, total)
}
