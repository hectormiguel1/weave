#+test
package weave

import "core:testing"

scheduler_perf_nop :: proc(data: rawptr) -> Error {
	return .None
}

scheduler_perf_capacity_app :: proc() -> Error {
	first, err := task_submit(scheduler_perf_nop, nil)
	if err != .None { return err }
	if _, err = task_submit(scheduler_perf_nop, nil); err != .Capacity { return .Invalid }
	if err = task_join(first, false); err != .None { return err }
	if err = task_release(first); err != .None { return err }
	second: Task_Token
	second, err = task_submit(scheduler_perf_nop, nil)
	if err != .None { return err }
	if first.slot != second.slot || first.generation == second.generation { return .Invalid }
	if _, valid := task_join_internal(first, false, false); valid { return .Invalid }
	if err = task_join(second, false); err != .None { return err }
	return task_release(second)
}

@(test)
scheduler_free_list_preserves_small_capacity_and_generation_reuse :: proc(t: ^testing.T) {
	err := run(scheduler_perf_capacity_app, Options{workers = 1, max_tasks = 3})
	testing.expect_value(t, err, Error.None)
}

Scheduler_Perf_Detached_Count :: struct { count: int }

scheduler_perf_detached_increment :: proc(counter: ^Scheduler_Perf_Detached_Count) {
	counter.count += 1
}

scheduler_perf_detached_app :: proc() -> Error {
	counter: Scheduler_Perf_Detached_Count
	for _ in 0..<64 {
		if err := spawn(scheduler_perf_detached_increment, &counter); err != .None { return err }
		yield()
	}
	if counter.count != 64 { return .Invalid }
	return .None
}

@(test)
scheduler_free_list_reuses_auto_reaped_detached_slots :: proc(t: ^testing.T) {
	err := run(scheduler_perf_detached_app, Options{workers = 1, max_tasks = 3})
	testing.expect_value(t, err, Error.None)
}

// The last item sometimes moves up on removal and sometimes down. Verify
// both heap order and every reverse index after removing non-root entries.
@(test)
scheduler_timer_removal_preserves_reverse_indexes :: proc(t: ^testing.T) {
	rt: Runtime
	rt.timer_heap = make([]Timer_Entry, 127)
	defer delete(rt.timer_heap)
	rt.tasks = make([]Task_Record, 128)
	defer delete(rt.tasks)
	for i in 1..<128 {
		timer_push_locked(&rt, {task_slot = u32(i), deadline_ns = i64(i*73%127)})
	}
	for i in 0..<127 {
		index := (i*37)%rt.timer_len
		slot := rt.timer_heap[index].task_slot
		timer_remove_locked(&rt, slot)
		testing.expect(t, rt.tasks[slot].timer_index == -1 && rt.timer_len == 126-i)
		for item, j in rt.timer_heap[:rt.timer_len] {
			testing.expect(t, rt.tasks[item.task_slot].timer_index == j)
			if j > 0 { testing.expect(t, rt.timer_heap[(j-1)/2].deadline_ns <= item.deadline_ns) }
		}
	}
}

// With one worker the first child parks, the second fails and the rest
// must be cancelled before they can run. Use a tight task limit to check admission.
@(test)
scheduler_detached_failure_during_drain_preserves_cause :: proc(t: ^testing.T) {
	app := proc() -> Error {
		_, err := task_submit(scheduler_scope_blocked_sibling, nil)
		if err != .None { return err }
		if e := spawn(proc() -> Error { return .IO }); e != .None { return e }
		for _ in 0..<128 {
			if e := spawn(proc() { panic("cancelled sibling ran") }); e != .None { return e }
		}
		return .None
	}
	for _ in 0..<3 {
		testing.expect_value(t, run(app, {workers = 1, max_tasks = 132}), Error.IO)
	}
}
