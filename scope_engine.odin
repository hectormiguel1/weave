#+private

package weave

import "base:runtime"
import "core:log"
import "core:sync"

Scope_Engine_Child :: struct {
	token:    Task_Token,
	result:   Error,
	accepted: bool,
	terminal: bool,
	held:     bool,
	permit:   bool,
}

Scope_Engine_State :: struct {
	owner:            Task_Token,
	options:          Scope_Options,
	children:         [dynamic]Scope_Engine_Child,
	active:           int,
	limit:            int,
	promotion_cursor: int,
	decision:         bool,
	decision_result:  Error,
	body_done:        bool,
	external_cancel:  bool,
	deadline_ns:      i64,
	report:           Scope_Report,
}

scope_error_locked :: proc(state: ^Scope_Engine_State, err: Error) {
	if err != .None && state.report.first_error == .None {
		state.report.first_error = err
	}
}

scope_append_child_locked :: proc(state: ^Scope_Engine_State, child: Scope_Engine_Child) -> (int, Error) {
	index := len(state.children)
	_, alloc_err := append(&state.children, child)
	if alloc_err != nil { return -1, .Out_Of_Memory }
	return index, .None
}

scope_cancel_locked :: proc(rt: ^Runtime, state: ^Scope_Engine_State, interrupt_owner := true) {
	if rt == nil { return }
	if interrupt_owner && task_valid_locked(rt, state.owner) {
		cancel_wait_locked(rt, state.owner.slot)
	}
	task_cancel_subtree_locked(rt, state.owner)
	scope_promote_held_locked(rt, state)
}

scope_decide_locked :: proc(
	state: ^Scope_Engine_State, rt: ^Runtime, result: Error, winner: int,
	record_error := true, interrupt_owner := true,
) {
	if state == nil || state.decision { return }
	state.decision = true
	state.decision_result = result
	state.report.winner = winner
	if record_error { scope_error_locked(state, result) }
	scope_cancel_locked(rt, state, interrupt_owner)
}

scope_check_deadline_locked :: proc(rt: ^Runtime, state: ^Scope_Engine_State, interrupt_owner := false) -> bool {
	if state.decision || !deadline_expired(state.deadline_ns) { return false }
	state.external_cancel = true
	scope_error_locked(state, .Deadline)
	scope_cancel_locked(rt, state, interrupt_owner)
	return true
}

scope_fail_quorum_if_impossible_locked :: proc(state: ^Scope_Engine_State, rt: ^Runtime, from_child := false) {
	if state.options.policy != .Quorum || state.decision || !state.body_done { return }
	pending := state.report.submitted - state.report.completed - state.report.skipped
	if state.report.succeeded + pending < state.options.quorum {
		failure := state.report.first_error if state.report.first_error != .None else .Invalid
		scope_decide_locked(state, rt, failure, -1, record_error = from_child, interrupt_owner = from_child)
	}
}

scope_task_submitted_locked :: proc(
	state: ^Scope_Engine_State, token: Task_Token,
) -> (index: int, held: bool, err: Error) {
	if state == nil || state.decision || state.external_cancel { return -1, false, .Cancelled }
	if deadline_expired(state.deadline_ns) { return -1, false, .Deadline }
	held = state.limit > 0 && state.active >= state.limit
	index, err = scope_append_child_locked(state, Scope_Engine_Child{
		token = token, accepted = true, held = held, permit = !held,
	})
	if err != .None { return -1, false, err }
	state.report.submitted += 1
	if !held { state.active += 1 }
	return index, held, .None
}

// scope_record_admission_error records a launch rejected before a task slot
// exists. The task_submit path records accepted tasks under the same mutex.
scope_record_admission_error :: proc(err: Error) {
	if err == .None { return }
	rt := tls_runtime
	owner := current_task()
	if rt == nil || owner.slot == 0 { return }
	sync.lock(&rt.mutex)
	defer sync.unlock(&rt.mutex)
	if !task_valid_locked(rt, owner) { return }
	state := rt.tasks[owner.slot].explicit_scope
	if state == nil { return }

	recorded_err := err
	index, append_err := scope_append_child_locked(state, Scope_Engine_Child{result = err, terminal = true})
	if append_err != .None {
		index = state.report.submitted + state.report.rejected
		recorded_err = .Out_Of_Memory
	}
	state.report.rejected += 1
	if !state.decision && !state.external_cancel && recorded_err != .Cancelled {
		scope_error_locked(state, recorded_err)
	}
	if !state.decision {
		switch state.options.policy {
		case .Fail_Fast:
			if recorded_err != .Cancelled { scope_decide_locked(state, rt, recorded_err, -1) }
		case .First_Complete:
			if !state.external_cancel { scope_decide_locked(state, rt, recorded_err, index) }
		case .Wait_All, .First_Success, .Supervisor, .Quorum:
		}
	}
}

scope_set_child_status_value :: proc(err: Error) {
	if err == .None { return }
	rt := tls_runtime
	owner := current_task()
	if rt == nil || owner.slot == 0 { return }
	sync.lock(&rt.mutex)
	defer sync.unlock(&rt.mutex)
	if task_valid_locked(rt, owner) && rt.tasks[owner.slot].scope_parent != nil {
		rt.tasks[owner.slot].scope_child_status = err
	}
}

scope_cancel_held_locked :: proc(rt: ^Runtime, slot: u32) {
	if slot == 0 || int(slot) >= len(rt.tasks) { return }
	t := &rt.tasks[slot]
	if !t.scope_parent_held { return }
	t.scope_parent_held = false
	if t.scope_parent != nil && t.scope_parent_index >= 0 && t.scope_parent_index < len(t.scope_parent.children) {
		t.scope_parent.children[t.scope_parent_index].held = false
	}
	if t.state == .Queued { queue_push_locked(rt, slot) }
}

scope_promote_held_locked :: proc(rt: ^Runtime, state: ^Scope_Engine_State) {
	if state == nil { return }
	force_cancel := state.decision || state.external_cancel ||
	   (task_valid_locked(rt, state.owner) && rt.tasks[state.owner.slot].cancelled)
	for ; state.promotion_cursor < len(state.children); state.promotion_cursor += 1 {
		i := state.promotion_cursor
		child := &state.children[i]
		if !child.accepted || child.terminal || !child.held { continue }
		t := &rt.tasks[child.token.slot] if task_valid_locked(rt, child.token) else nil
		if t == nil || !t.scope_parent_held || t.scope_parent_index != i {
			child.held = false
			continue
		}
		if force_cancel {
			t.cancelled = true
			scope_cancel_held_locked(rt, child.token.slot)
			continue
		}
		if state.limit > 0 && state.active >= state.limit { break }
		child.held = false
		child.permit = true
		t.scope_parent_held = false
		state.active += 1
		queue_push_locked(rt, child.token.slot)
	}
}

scope_external_cancel_locked :: proc(state: ^Scope_Engine_State) {
	if state != nil { state.external_cancel = true }
}

scope_task_terminal_locked :: proc(rt: ^Runtime, slot: u32) {
	t := &rt.tasks[slot]
	state := t.scope_parent
	if state == nil || t.scope_parent_index < 0 || t.scope_parent_index >= len(state.children) { return }
	index := t.scope_parent_index
	child := &state.children[index]
	if child.terminal || child.token.slot != slot || child.token.generation != t.generation { return }

	child.result = t.result if t.result != .None else t.scope_child_status
	child.terminal = true
	child.held = false
	if child.permit {
		child.permit = false
		state.active = max(0, state.active - 1)
	}
	if t.scope_parent_started {
		state.report.completed += 1
		#partial switch child.result {
		case .None:      state.report.succeeded += 1
		case .Cancelled: state.report.cancelled += 1
		case:            state.report.failed += 1
		}
	} else {
		state.report.skipped += 1
	}
	if !state.decision && !state.external_cancel {
		scope_error_locked(state, child.result)
		if !scope_check_deadline_locked(rt, state, interrupt_owner = true) {
			switch state.options.policy {
			case .Fail_Fast:
				if child.result != .None { scope_decide_locked(state, rt, child.result, -1) }
			case .First_Complete:
				scope_decide_locked(state, rt, child.result, index)
			case .First_Success:
				if child.result == .None { scope_decide_locked(state, rt, .None, index) }
			case .Quorum:
				if child.result == .None && state.report.succeeded >= state.options.quorum {
					scope_decide_locked(state, rt, .None, index)
				} else {
					scope_fail_quorum_if_impossible_locked(state, rt, from_child = true)
				}
			case .Wait_All, .Supervisor:
			}
		}
	}
	scope_promote_held_locked(rt, state)
}

// scope_execute runs only inside the dedicated task created by scope. The
// engine owns every direct child until it has observed terminal publication.
scope_execute :: proc(body: Task_Entry, data: rawptr, opts: Scope_Options) -> (Scope_Report, Error) {
	report := Scope_Report{winner = -1}
	if body == nil || opts.policy < min(Scope_Policy) || opts.policy > max(Scope_Policy) ||
	   (opts.policy == .Quorum && opts.quorum <= 0) {
		log.debugf("weave/scope: invalid scope args (has_body=%v policy=%v quorum=%d)",
			body != nil, opts.policy, opts.quorum)
		return report, .Invalid
	}
	if opts.timeout < 0 || opts.max_concurrency < 0 || blocking_region_active() {
		log.debugf("weave/scope: invalid scope options (timeout=%v max_concurrency=%d blocking=%v)",
			opts.timeout, opts.max_concurrency, blocking_region_active())
		return report, .Invalid
	}
	rt := tls_runtime
	owner := current_task()
	if rt == nil || owner.slot == 0 {
		log.debug("weave/scope: scope_execute rejected (outside task)")
		return report, .Invalid
	}
	children, alloc_err := make([dynamic]Scope_Engine_Child, runtime.heap_allocator())
	if alloc_err != nil {
		log.errorf("weave/scope: failed to allocate child table: %v", alloc_err)
		return report, .Out_Of_Memory
	}
	deadline := deadline_after(opts.timeout) if opts.timeout != 0 else 0
	state := Scope_Engine_State{
		owner    = owner,
		options  = opts,
		children = children,
		limit    = opts.max_concurrency if opts.max_concurrency > 0 else len(rt.tasks) - 1,
		report   = report,
	}
	defer delete(state.children)

	sync.lock(&rt.mutex)
	if !task_valid_locked(rt, owner) || rt.tasks[owner.slot].explicit_scope_owner ||
	   rt.tasks[owner.slot].explicit_scope != nil {
		sync.unlock(&rt.mutex)
		log.debugf("weave/scope: scope_execute rejected (slot=%d already owns or is invalid)", owner.slot)
		return report, .Invalid
	}
	owner_task := &rt.tasks[owner.slot]
	owner_task.explicit_scope = &state
	owner_task.explicit_scope_owner = true
	owner_task.scope_deadline_ns = deadline
	state.deadline_ns = effective_deadline_locked(owner_task)
	sync.unlock(&rt.mutex)

	body_result := Error.Deadline if deadline_expired(state.deadline_ns) else body(data)
	if blocking_region_finish_task() {
		log.warnf("weave/scope: scope body slot=%d returned inside active blocking region; marking .Invalid",
			owner.slot)
		body_result = .Invalid
	}

	sync.lock(&rt.mutex)
	state.body_done = true
	if body_result != .None {
		scope_decide_locked(&state, rt, body_result, -1, record_error = false, interrupt_owner = false)
	}
	scope_fail_quorum_if_impossible_locked(&state, rt, from_child = false)
	if task_valid_locked(rt, owner) {
		owner_task = &rt.tasks[owner.slot]
		if owner_task.cancelled && !state.decision { state.external_cancel = true }
		scope_check_deadline_locked(rt, &state)
	}
	scope_promote_held_locked(rt, &state)
	drain_children_locked(rt, owner_task)

	result := Error.None
	if state.decision {
		result = state.decision_result
	} else if expired := deadline_expired(state.deadline_ns); state.external_cancel || expired {
		result = .Deadline if expired else .Cancelled
	} else {
		fallback := state.report.first_error if state.report.first_error != .None else .Invalid
		switch opts.policy {
		case .Fail_Fast, .Wait_All:
			result = state.report.first_error
		case .First_Complete:
			result = state.children[state.report.winner].result if state.report.winner >= 0 else .Invalid
		case .First_Success:
			result = .None if state.report.winner >= 0 else fallback
		case .Quorum:
			result = .None if state.report.succeeded >= opts.quorum else fallback
		case .Supervisor:
			result = body_result
		}
	}
	errors_written := min(len(state.children), len(opts.errors))
	for i in 0..<errors_written {
		opts.errors[i] = state.children[i].result
	}
	state.report.errors_written = errors_written
	if task_valid_locked(rt, owner) {
		owner_task = &rt.tasks[owner.slot]
		owner_task.explicit_scope = nil
		owner_task.explicit_scope_owner = false
		owner_task.explicit_scope_drained = true
		owner_task.scope_deadline_ns = 0
		owner_task.unobserved_error = .None
	}
	sync.unlock(&rt.mutex)
	if result != .None || state.report.rejected > 0 || state.report.failed > 0 || state.report.cancelled > 0 {
		log.debugf("weave/scope: finished policy=%v result=%v submitted=%d rejected=%d " +
			"completed=%d ok=%d failed=%d cancelled=%d skipped=%d winner=%d",
			opts.policy, result, state.report.submitted, state.report.rejected, state.report.completed,
			state.report.succeeded, state.report.failed, state.report.cancelled,
			state.report.skipped, state.report.winner)
	}
	return state.report, result
}
