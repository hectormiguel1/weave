package weave

import "base:intrinsics"
import "core:sys/linux"

Stack_Usage :: struct {
	// Lowest usable byte of the task stack (above its guard region).
	base:     uintptr,
	// One past the highest usable byte. The task trampoline frame sits here.
	top:      uintptr,
	// Stack pointer at the time of the query.
	sp:       uintptr,
	// Usable size of the stack in bytes.
	size:     int,
	// top - sp: bytes in use now, including the trampoline frame.
	used:     int,
	// sp - base: bytes still available below the current frame.
	headroom: int,
}

// Usage of the stack of the task running on this thread. ok is false when the
// caller is not inside a task, when the task has no stack, or when the current
// stack pointer lies outside that stack (for example on a native thread stack).
stack_usage_current :: proc "contextless" () -> (usage: Stack_Usage, ok: bool) {
	rt := tls_runtime
	if rt == nil || tls_task == 0 || int(tls_task) >= len(rt.tasks) { return {}, false }
	stack := rt.tasks[tls_task].stack
	if len(stack) == 0 { return {}, false }
	base := uintptr(raw_data(stack))
	top := base + uintptr(len(stack))
	sp := uintptr(intrinsics.stack_pointer())
	if sp < base || sp >= top { return {}, false }
	usage = Stack_Usage{
		base     = base,
		top      = top,
		sp       = sp,
		size     = len(stack),
		used     = int(top - sp),
		headroom = int(sp - base),
	}
	return usage, true
}

// Bytes still available below the current frame in the running task's stack.
// Returns (0, false) when stack_usage_current fails.
stack_headroom :: proc "contextless" () -> (int, bool) {
	usage, ok := stack_usage_current()
	if !ok { return 0, false }
	return usage.headroom, true
}

// Number of pages scanned per mincore call. A fixed buffer keeps the scan free
// of heap allocation. 512 pages cover 2 MiB of stack per call.
@(private) STACK_RESIDENCY_CHUNK_PAGES :: 512

// Bytes from the top of the stack down to the lowest page that is resident in
// RAM. For demand-paged anonymous memory that is the deepest page touched since
// the stack was mapped or since its pages were last discarded. Pages that were
// touched and later discarded with MADV_DONTNEED are not resident and do not
// count. The result is page-granular and can be below the true deepest frame
// when a frame skipped its lowest page.
//
// Cost: the scan runs upward from the base in 2 MiB mincore calls and stops at
// the first resident page, so it makes about (size - high water) / 2 MiB calls.
// Use it for diagnostics, not on hot paths. ok is false for an empty slice or
// when mincore fails.
stack_resident_high_water :: proc "contextless" (stack: []byte) -> (bytes: int, ok: bool) {
	if len(stack) == 0 { return 0, false }
	page := 4096
	base := uintptr(raw_data(stack))
	top := base + uintptr(len(stack))
	pages := len(stack) / page
	if pages == 0 { return 0, false }

	vec: [STACK_RESIDENCY_CHUNK_PAGES]b8
	lowest_resident := -1 // page index from base
	chunk_start := 0
	for chunk_start < pages {
		count := min(STACK_RESIDENCY_CHUNK_PAGES, pages - chunk_start)
		addr := rawptr(base + uintptr(chunk_start * page))
		if errno := linux.mincore(addr, uint(count * page), vec[:count]); errno != .NONE { return 0, false }
		// Chunks are scanned from the bottom up, so the first resident page
		// found is the lowest one and the scan can stop there.
		for i in 0..<count {
			if u8(vec[i]) & 1 != 0 {
				lowest_resident = chunk_start + i
				break
			}
		}
		if lowest_resident >= 0 { break }
		chunk_start += count
	}
	if lowest_resident < 0 { return 0, true }
	return int(top - (base + uintptr(lowest_resident * page))), true
}

// High-water usage of the running task's stack, as stack_resident_high_water
// measures it. ok is false outside a task.
stack_current_high_water :: proc "contextless" () -> (bytes: int, ok: bool) {
	rt := tls_runtime
	if rt == nil || tls_task == 0 || int(tls_task) >= len(rt.tasks) { return 0, false }
	return stack_resident_high_water(rt.tasks[tls_task].stack)
}
