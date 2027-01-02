#+test
#+build linux amd64

package weave

import "base:intrinsics"
import "core:testing"

// Bytes of local storage per nested level. Large enough that a level cannot
// hide inside the previous one, small enough that STACK_NEST_LEVELS levels fit
// in the smallest stack the runtime uses by default.
STACK_NEST_FRAME :: 16 * 1024
STACK_NEST_LEVELS :: 8

// Takes the address of a level's local and stores through it. Passing the
// address to a non-inlined procedure keeps the whole array in the frame. Without
// it, -o:speed can drop the array and keep two bytes in the red zone, which makes
// the frame look empty.
@(private = "file")
stack_escape_frame :: #force_no_inline proc "contextless" (p: rawptr, last: int) {
	intrinsics.volatile_store((^u8)(p), 1)
	intrinsics.volatile_store((^u8)(uintptr(p) + uintptr(last)), 1)
}

// A runtime-sized alloca stays on the fiber stack even when AddressSanitizer
// moves fixed locals onto a fake stack. Keep the frame live across recursion.
@(private = "file")
stack_nested_levels :: proc(depth, frame_bytes: int, out: ^[STACK_NEST_LEVELS]Stack_Usage) -> Error {
	frame := intrinsics.alloca(frame_bytes, 16)
	usage, ok := stack_usage_current()
	out[depth] = usage
	if !ok { return .Invalid }

	err := Error.None
	if depth + 1 < STACK_NEST_LEVELS {
		err = stack_nested_levels(depth + 1, frame_bytes, out)
	}
	stack_escape_frame(frame, frame_bytes - 1)
	return err
}

// Checks one nested run. Runs inside the task, so it reports through a bool
// instead of testing.T. Ranges are ordered, usage grows by at least one frame
// per level, and headroom shrinks by at least the same amount.
@(private = "file")
stack_nested_valid :: proc(out: ^[STACK_NEST_LEVELS]Stack_Usage) -> bool {
	for i in 0..<STACK_NEST_LEVELS {
		u := out[i]
		if u.size == 0 || u.top - u.base != uintptr(u.size) { return false }
		if u.sp < u.base || u.sp >= u.top { return false }
		if u.used + u.headroom != u.size { return false }
		if i > 0 {
			if out[i].used - out[i - 1].used < STACK_NEST_FRAME { return false }
			if out[i - 1].headroom - out[i].headroom < STACK_NEST_FRAME { return false }
		}
	}
	return true
}

// Runs the nested test on the current task and stores the outcome for the test
// thread to check.
@(private = "file")
stack_usage_nested_entry :: proc(data: rawptr) -> Error {
	result := (^Stack_Usage_Result)(data)
	err := stack_nested_levels(0, STACK_NEST_FRAME, &result.levels)
	result.err = err
	result.valid = err == .None && stack_nested_valid(&result.levels)
	return err
}

Stack_Usage_Result :: struct {
	levels:        [STACK_NEST_LEVELS]Stack_Usage,
	err:           Error,
	valid:         bool,
}

@(private = "file")
stack_usage_app :: proc() -> Error {
	// Four tasks at once on several workers so their stacks are live together.
	results: [4]Stack_Usage_Result
	tokens: [4]Task_Token
	for i in 0..<len(results) {
		tok, err := task_submit(stack_usage_nested_entry, rawptr(&results[i]))
		if err != .None { return err }
		tokens[i] = tok
	}
	for tok in tokens {
		if err := task_join(tok); err != .None { return err }
	}
	for &r in results {
		if !r.valid { return .Invalid }
	}
	return .None
}

@(test)
stack_usage_outside_task_reports_none :: proc(t: ^testing.T) {
	// The test thread is not a runtime worker, so no task stack is current.
	_, ok := stack_usage_current()
	testing.expect(t, !ok, "stack_usage_current must fail outside a task")
	_, ok = stack_headroom()
	testing.expect(t, !ok, "stack_headroom must fail outside a task")
	_, ok = stack_current_high_water()
	testing.expect(t, !ok, "stack_current_high_water must fail outside a task")
}

@(test)
stack_usage_nested_large_frames_in_tasks :: proc(t: ^testing.T) {
	err := run(stack_usage_app, Options{workers = 4, max_tasks = 16, stack_size = 256 * 1024})
	testing.expect_value(t, err, Error.None)
}

@(test)
stack_usage_resident_high_water_tracks_touches :: proc(t: ^testing.T) {
	stack, ok := fiber_stack_alloc(256 * 1024)
	testing.expect(t, ok, "fiber_stack_alloc failed")
	if !ok { return }
	defer fiber_stack_free(stack)

	// Nothing is resident yet on a fresh mapping.
	hw, hw_ok := stack_resident_high_water(stack)
	testing.expect(t, hw_ok, "mincore failed on a fresh stack")
	testing.expect_value(t, hw, 0)

	// Touch one byte 32 KiB below the top. The lowest resident page is then
	// exactly 32 KiB below the top, because the top is page aligned.
	top := len(stack)
	intrinsics.volatile_store(&stack[top - 32 * 1024], 1)
	intrinsics.volatile_store(&stack[top - 1], 1)
	hw, hw_ok = stack_resident_high_water(stack)
	testing.expect(t, hw_ok, "mincore failed")
	testing.expect_value(t, hw, 32 * 1024)
}
