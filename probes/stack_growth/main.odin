package stack_growth_probe

// Isolated Linux amd64 probe for fiber stack reservations. It measures, on this
// machine and with this compiler, whether a large fixed-address stack
// reservation demand-pages, how committed pages can be retained or purged while
// a stack is inactive, where the guard faults, and how big nested frames get.
//
// It installs no signal handler. The guard check runs in a forked child that
// keeps the default SIGSEGV action, and the parent reads the wait status.
//
// Build and run (writes nothing into the repo):
//   odin build probes/stack_growth -debug -out:<dir>/stack_growth_debug
//   odin build probes/stack_growth -o:speed -out:<dir>/stack_growth_speed
//
// The probe prints measurements. Results are recorded in docs/STACKS.md.

import "base:intrinsics"
import "core:fmt"
import "core:sys/linux"

PAGE :: 4096
KIB :: 1024
MIB :: 1024 * KIB
GIB :: 1024 * MIB

GUARD :: 64 * KIB

// Resident set size in bytes from /proc/self/statm (field 2, in pages).
resident_bytes :: proc() -> int {
	fd, errno := linux.open("/proc/self/statm", {})
	if errno != .NONE { return -1 }
	defer linux.close(fd)
	buf: [128]u8
	n, rerr := linux.read(fd, buf[:])
	if rerr != .NONE || n <= 0 { return -1 }

	// Skip the first field, then parse the second.
	i := 0
	for i < n && buf[i] != ' ' { i += 1 }
	i += 1
	pages := 0
	for i < n && buf[i] >= '0' && buf[i] <= '9' {
		pages = pages * 10 + int(buf[i] - '0')
		i += 1
	}
	return pages * PAGE
}

// Counts resident pages in [addr, addr+len) using mincore. The range must be
// page aligned. Returns -1 on failure.
resident_pages :: proc(addr: uintptr, length: int) -> int {
	pages := length / PAGE
	vec := make([]b8, pages)
	defer delete(vec)
	if errno := linux.mincore(rawptr(addr), uint(length), vec); errno != .NONE { return -1 }
	count := 0
	for v in vec {
		if u8(v) & 1 != 0 { count += 1 }
	}
	return count
}

now_ns :: proc() -> i64 {
	ts, _ := linux.clock_gettime(.MONOTONIC)
	return i64(ts.time_sec) * 1_000_000_000 + i64(ts.time_nsec)
}

// Reserves size usable bytes with a PROT_NONE guard below, matching
// fiber_stack_alloc. Returns the usable base and the whole mapping.
reserve :: proc(size: int, hint: uintptr = 0, fixed_noreplace := false) -> (base: uintptr, mapping: rawptr, ok: bool) {
	total := GUARD + size
	flags: linux.Map_Flags = {.PRIVATE, .ANONYMOUS, .NORESERVE, .STACK}
	if fixed_noreplace { flags += {.FIXED_NOREPLACE} }
	m, errno := linux.mmap(hint, uint(total), {.READ, .WRITE}, flags)
	if errno != .NONE { return 0, nil, false }
	if gerr := linux.mprotect(m, GUARD, {}); gerr != .NONE {
		_ = linux.munmap(m, uint(total))
		return 0, nil, false
	}
	return uintptr(m) + GUARD, m, true
}

release :: proc(mapping: rawptr, size: int) {
	_ = linux.munmap(mapping, uint(GUARD + size))
}

// ---------------------------------------------------------------------------
// Section 1: reservation size versus committed memory.

section_reservations :: proc() {
	fmt.println("== 1. Reservation size vs demand paging (NORESERVE, guard below)")
	sizes := [?]int{256 * KIB, 8 * MIB, 256 * MIB, 4 * GIB, 64 * GIB}
	for size in sizes {
		rss0 := resident_bytes()
		t0 := now_ns()
		base, mapping, ok := reserve(size)
		t1 := now_ns()
		if !ok {
			fmt.printfln("  reserve %8d KiB: mmap/mprotect FAILED", size / KIB)
			continue
		}
		rss1 := resident_bytes()

		// Touch the top 64 KiB, which is where a fresh task starts.
		top := base + uintptr(size)
		touch_top := min(64 * KIB, size)
		for off := 1; off <= touch_top / PAGE; off += 1 {
			intrinsics.volatile_store(cast(^u8)(top - uintptr(off * PAGE)), 1)
		}
		rss2 := resident_bytes()
		res := resident_pages(top - uintptr(touch_top), touch_top)
		fmt.printfln(
			"  reserve %8d KiB: mmap+mprotect %6d us, RSS after reserve %+d KiB, after touching top %d KiB: %+d KiB (resident pages in top %d KiB: %d)",
			size / KIB, (t1 - t0) / 1000, (rss1 - rss0) / KIB, touch_top / KIB, (rss2 - rss0) / KIB, touch_top / KIB, res,
		)
		release(mapping, size)
	}
}

// ---------------------------------------------------------------------------
// Section 2: fixed-address reservations.

section_fixed :: proc() {
	fmt.println("== 2. Fixed-address reservations (FIXED_NOREPLACE at a chosen hint)")
	size := 1 * GIB
	hints := [?]uintptr{0x7e00_0000_0000, 0x7f00_0000_0000}
	for hint in hints {
		base, mapping, ok := reserve(size, hint, true)
		if !ok {
			fmt.printfln("  hint 0x%x: refused (address range busy or outside limits)", hint)
			continue
		}
		fmt.printfln("  hint 0x%x: got usable base 0x%x (guard at 0x%x), reserved %d GiB", hint, base, uintptr(mapping), size / GIB)
		release(mapping, size)
	}

	// Try a second reservation right next to the first, below it. Growing a
	// stack in place would need this.
	a_base, a_map, a_ok := reserve(64 * MIB)
	if a_ok {
		adjacent := a_base - uintptr(GUARD) - uintptr(64 * MIB)
		b_base, b_map, b_ok := reserve(64 * MIB, adjacent, true)
		fmt.printfln("  adjacent 64 MiB below an existing 64 MiB reservation: %v (hint 0x%x)", b_ok, adjacent)
		if b_ok { release(b_map, 64 * MIB) }
		_ = b_base
		release(a_map, 64 * MIB)
	}
}

// ---------------------------------------------------------------------------
// Section 3: retain versus purge while the stack is inactive.

section_purge :: proc() {
	fmt.println("== 3. Retaining and purging committed stack pages")
	size := 1 * MIB
	base, mapping, ok := reserve(size)
	if !ok {
		fmt.println("  reserve failed")
		return
	}
	defer release(mapping, size)

	top := base + uintptr(size)
	depth := 256 * KIB
	for off := 1; off <= depth / PAGE; off += 1 {
		intrinsics.volatile_store(cast(^u8)(top - uintptr(off * PAGE)), 0xAA)
	}
	fmt.printfln("  touched %d KiB deep: resident pages %d (expect %d)", depth / KIB, resident_pages(top - uintptr(depth), depth), depth / PAGE)

	keep := 16 * KIB
	low := base
	hot_start := top - uintptr(keep)

	// Purge the inactive part below the hot window: MADV_DONTNEED.
	purge_len := int(hot_start - low)
	if errno := linux.madvise(rawptr(low), uint(purge_len), .DONTNEED); errno != .NONE {
		fmt.printfln("  DONTNEED failed: %v", errno)
	}
	fmt.printfln("  after DONTNEED below top %d KiB: resident pages in region %d, hot window %d",
		keep / KIB, resident_pages(base, size), resident_pages(hot_start, keep))
	stale := intrinsics.volatile_load(cast(^u8)(top - uintptr(128 * KIB)))
	fmt.printfln("  purged byte reads back as 0x%02x (was 0xAA) -> content discarded", stale)

	// Touch the purged region again: it is zero-filled and committed again.
	intrinsics.volatile_store(cast(^u8)(top - uintptr(128 * KIB)), 0x55)
	fmt.printfln("  re-touch one purged page: resident pages %d", resident_pages(base, size))

	// Make the whole range resident again, then discard it with MADV_FREE. Lazy
	// free keeps pages resident until the kernel reclaims them under pressure.
	for off := 1; off <= depth / PAGE; off += 1 {
		intrinsics.volatile_store(cast(^u8)(top - uintptr(off * PAGE)), 0xBB)
	}
	fmt.printfln("  refilled %d KiB: resident pages %d", depth / KIB, resident_pages(top - uintptr(depth), depth))
	if errno := linux.madvise(rawptr(low), uint(purge_len), .FREE); errno != .NONE {
		fmt.printfln("  FREE failed: %v", errno)
	}
	fmt.printfln("  after MADV_FREE below the hot window: resident pages %d of %d (lazy; no pressure here)",
		resident_pages(base, size), size / PAGE)
}

// ---------------------------------------------------------------------------
// Section 4: guard page fault in a child with the default SIGSEGV action.

section_guard :: proc() {
	fmt.println("== 4. Guard region faults (child keeps default SIGSEGV action, no handler)")
	size := 256 * KIB
	base, mapping, ok := reserve(size)
	if !ok {
		fmt.println("  reserve failed")
		return
	}
	defer release(mapping, size)

	pid, errno := linux.fork()
	if errno != .NONE {
		fmt.printfln("  fork failed: %v", errno)
		return
	}
	if pid == 0 {
		// Child: write one byte just below the usable region, inside the guard.
		intrinsics.volatile_store(cast(^u8)(base - 1), 1)
		linux.exit_group(0) // not reached when the guard works
	}
	status: u32
	_, werr := linux.wait4(pid, &status, {}, nil)
	if werr != .NONE {
		fmt.printfln("  wait4 failed: %v", werr)
		return
	}
	sig := status & 0x7f
	if sig == 0 {
		fmt.printfln("  child exited normally (status 0x%x): guard did NOT fault", status)
	} else {
		fmt.printfln("  child terminated by signal %d (SIGSEGV = 11): %v", sig, sig == 11)
	}
}

// ---------------------------------------------------------------------------
// Section 5: nested large frames, measured by stack pointer distance.

@(private = "file")
probe_sp :: #force_no_inline proc "contextless" () -> uintptr {
	marker: u8
	return uintptr(rawptr(&marker))
}

// Takes the address of a local and stores through it. Passing the address to a
// non-inlined procedure keeps the whole array live. Without it, -o:speed keeps
// only the two bytes that are stored and places them in the red zone, which
// makes the frame look empty. See section 5 and docs/STACKS.md.
@(private = "file")
escape_frame :: #force_no_inline proc "contextless" (p: rawptr, last: int) {
	intrinsics.volatile_store((^u8)(p), 1)
	intrinsics.volatile_store((^u8)(uintptr(p) + uintptr(last)), 1)
}

// Each frame takes its stack-pointer sample before the escape and returns the
// sample after it. The escape comes after the sample so the frame stays live
// during the sample, and the result is used afterwards so no call here is a tail
// call. A tail call would pop the frame before the sample is taken.

@(private = "file")
frame_96k :: #force_no_inline proc "contextless" () -> uintptr {
	buf: [96 * KIB]u8
	sp := probe_sp()
	escape_frame(rawptr(&buf), len(buf) - 1)
	return sp
}

@(private = "file")
frame_16k :: #force_no_inline proc "contextless" (depth: int) -> uintptr {
	buf: [16 * KIB]u8
	sp: uintptr
	if depth > 0 {
		sp = frame_16k(depth - 1)
	} else {
		sp = probe_sp()
	}
	escape_frame(rawptr(&buf), len(buf) - 1)
	return sp
}

// Same 96 KiB local with only two volatile stores and no escape. In -o:speed the
// array is removed and the two bytes go to the red zone below the stack pointer.
@(private = "file")
frame_96k_unescaped :: #force_no_inline proc "contextless" () -> uintptr {
	buf: [96 * KIB]u8
	intrinsics.volatile_store(&buf[0], 1)
	intrinsics.volatile_store(&buf[len(buf) - 1], 1)
	sp := probe_sp()
	return sp
}

section_frames :: proc() {
	fmt.println("== 5. Frame sizes measured by stack-pointer distance")
	outer := probe_sp()
	inner := frame_96k()
	fmt.printfln("  one 96 KiB local (escaped): frame %d KiB", int(outer - inner) / KIB)
	inner_unescaped := frame_96k_unescaped()
	fmt.printfln("  one 96 KiB local (not escaped, only two stores): frame %d KiB", int(outer - inner_unescaped) / KIB)

	deepest := frame_16k(7) // returns the sample from the innermost of 8 frames
	fmt.printfln("  8 nested 16 KiB locals (escaped): total %d KiB (expect >= 128 KiB)", int(outer - deepest) / KIB)
}

main :: proc() {
	fmt.println("stack_growth probe: page size", PAGE)
	section_reservations()
	section_fixed()
	section_purge()
	section_guard()
	section_frames()
}
