package weave

import "core:log"
import "core:sync"
import "core:thread"
import "core:time"
import "core:os"
import "core:math/rand"
import "base:runtime"

@(private) Task_Token :: struct { runtime: u64, slot, generation: u32 }
@(private) Wait_Token :: struct { task: Task_Token, generation: u32 }
@(private) Task_Entry :: proc(data: rawptr) -> Error
@(private) Task_Cleanup :: proc(data: rawptr)
Options :: struct {
    workers, stack_size, max_tasks, spare_workers: int,
    detect_deadlock, trace: bool,
    max_sockets, blocking_workers, cpu_workers, pool_capacity: int,
    enable_uring, enable_iocp: bool,
}

@(private) Task_State :: Task_Status
@(private) Wait_State :: enum { None, Registering, Parked, Woken }
Wait_Reason :: enum {
	Other, Sleep, Join, Channel_Send, Channel_Receive, Select, Semaphore,
	Wait_Group, Socket_Read, Socket_Write, Pool_Job, File_IO, Explicit,
}
Timer_Entry :: struct { deadline_ns: i64, task_slot: u32, task_generation: u32, wait_generation: u32, outcome: Error }
@(private) Task_Record :: struct {
    using task: Task_Header,
    stack: []byte,
    fiber: Fiber_Context,
    ctx: runtime.Context,
    temp: runtime.Default_Temp_Allocator,
    rng: rand.PCG_Random_State,
}

// Reset all per-launch state in one assignment. Keep the larger fiber context,
// temp allocator and RNG outside it. They are initialized on first dispatch.
@(private) Task_Header :: struct {
    generation: u32,
    state: Task_State,
    entry: Task_Entry,
    data: rawptr,
    cleanup: Task_Cleanup,
    context_ready: bool,
    owner: int,
    queue_next, free_next: u32,
    completion, completions: ^Completion_State,
    completion_index: int,
    shared_result: ^Shared_State,
    queue_sequence: u64,
    child_head, child_tail, sibling_prev, sibling_next: u32,
    timer_index: int,
    result: Error,
    wait_generation: u32,
    wait_state: Wait_State,
    wait_interruptible: bool,
    wait_result: Error,
    wait_deadline_ns: i64,
    wait_deadline_result: Error,
    wait_explicit_deadline_ns: i64,
    wait_explicit_result: Error,
    task_deadline_ns, inherited_deadline_ns: i64,
    wait_reason: Wait_Reason,
    parent: Task_Token,
    detached, observed: bool,
    unobserved_error: Error,
    cancelled: bool,
    join_waiter: Wait_Token,
    has_join_waiter: bool,
    submitted_child: bool, // sticky for this generation, only the parent task writes it
    scope_closing: bool,
    explicit_scope: ^Scope_Engine_State,
    explicit_scope_owner: bool,
    scope_parent: ^Scope_Engine_State,
    scope_parent_index: int,
    scope_parent_held, scope_parent_started: bool,
    scope_child_status: Error,
    explicit_scope_drained: bool,
    scope_deadline_ns: i64,
}
@(private) Worker :: struct {
    index: int,
    thread: ^thread.Thread,
    fiber: Fiber_Context,
    ctx: runtime.Context,
    stack_cache: [8][]byte,
    stack_count: int,
    pinned, fresh: Task_Queue,
    prefer_fresh, sleeping: bool,
    ready: sync.Cond, // only this owner waits here, under Runtime.mutex
    startup_ready: bool,
    startup_error, shutdown_error: Error,
    // A fiber and its owner run serially on the same thread. Only this
    // worker accesses the return signal, including across a switch.
    returned: bool,
    return_value: Error,
    // Tasks owned by this worker that are parked on a pool job or a file completion. Guarded by
    // the runtime mutex. While it is non-zero an idle worker spins briefly before it sleeps.
    short_waits: int,
    // Bumped (atomically, under the runtime mutex) whenever a task is pushed onto this worker's
    // own queue. The idle spin reads it without the mutex.
    wake_seq: u64,
}
@(private) Runtime :: struct {
    id: u64,
    mutex: sync.Mutex,
    cond: sync.Cond,
    tasks: []Task_Record,
    free_head: u32,
    next_queue: int,
    fresh_count: int, // runnable unstarted tasks across all base queues
    timer_heap: []Timer_Entry,
    timer_len, blocked_workers, idle_workers, base_workers: int,
    detect_deadlock, trace_enabled: bool,
    trace: Trace_State,
    workers: []Worker,
    worker_startup_complete: bool,
    live: int,
    stopping: bool,
    stack_size, stack_allocations, stack_reuses: int,
    // False on a single-core machine, where spinning only delays the thread being waited for.
    spin: bool,
    // This runtime's pools, so a task reaches them without the global pool registry lock. Both are
    // atomic. See scheduler_pools_enter.
    pools: rawptr,
    pools_users: int,
    use_uring: bool, // immutable after startup
    ring_requested: bool, // immutable after startup
    logger: runtime.Logger,
}

@(thread_local) tls_runtime: ^Runtime
@(thread_local) tls_worker: int
@(thread_local) tls_task: u32
@(thread_local) tls_generation: u32

@(private) next_runtime_id: u64 = 1
@(private) runtime_id_mutex: sync.Mutex

@(private) runtime_id :: proc() -> u64 {
    if tls_runtime != nil { return tls_runtime.id }
    return 0
}
@(private) allocate_runtime_id :: proc() -> u64 {
    sync.lock(&runtime_id_mutex)
    id := next_runtime_id
    next_runtime_id += 1
    sync.unlock(&runtime_id_mutex)
    return id
}

@(private) current_task :: proc() -> Task_Token {
    if tls_runtime == nil || tls_task == 0 { return {} }
    return Task_Token{tls_runtime.id, tls_task, tls_generation}
}
@(private) current_worker :: proc() -> int { return tls_worker }

@(private) earlier_deadline :: proc(a, b: i64) -> i64 {
	if a == 0 {return b}
	if b == 0 {return a}
	return min(a, b)
}

@(private) effective_deadline_locked :: proc(t: ^Task_Record) -> i64 {
	task := earlier_deadline(t.task_deadline_ns, t.inherited_deadline_ns)
	return earlier_deadline(task, t.scope_deadline_ns)
}

// Callers remove any timer before publishing the wake. A wake during
// registration is consumed by wait_park without a second queue insertion.
@(private) wait_complete_locked :: proc(rt: ^Runtime, slot: u32, outcome: Error, timer := false) {
    t := &rt.tasks[slot]
    t.wait_result, t.wait_state = outcome, .Woken
    if timer || t.state == .Parked { trace_locked(rt, slot, .Wake) }
    if t.state == .Parked {
        t.state = .Queued
        queue_push_locked(rt, slot)
    }
}

@(private) wait_rearm_deadline_locked :: proc(rt: ^Runtime, slot: u32) {
	t := &rt.tasks[slot]
	timer_remove_locked(rt, slot)
	t.wait_deadline_ns = 0
	task_deadline := effective_deadline_locked(t)
	deadline := earlier_deadline(task_deadline, t.wait_explicit_deadline_ns)
	if deadline == 0 { return }
	outcome := deadline == task_deadline ? Error.Deadline : t.wait_explicit_result
	t.wait_deadline_ns = deadline
	t.wait_deadline_result = outcome
	if deadline <= deadline_now_ns() {
		wait_complete_locked(rt, slot, outcome, timer = true)
	} else {
		timer_push_locked(rt, Timer_Entry{deadline, slot, t.generation, t.wait_generation, outcome})
	}
}

@(private) timer_put_locked :: #force_inline proc(rt: ^Runtime, i: int, item: Timer_Entry) {
    rt.timer_heap[i] = item
    rt.tasks[item.task_slot].timer_index = i
}

// Move ancestors into the gap, updating one reverse index per level.
@(private) timer_sift_up_locked :: proc(rt: ^Runtime, start: int, item: Timer_Entry) {
    i := start
    for i > 0 {
        parent := (i-1)/2
        if rt.timer_heap[parent].deadline_ns <= item.deadline_ns { break }
        timer_put_locked(rt, i, rt.timer_heap[parent])
        i = parent
    }
    timer_put_locked(rt, i, item)
}

@(private) timer_push_locked :: proc(rt: ^Runtime, item: Timer_Entry) {
    assert(rt.timer_len < len(rt.timer_heap), "timer heap exceeded task slot capacity")
    earlier := rt.timer_len == 0 || item.deadline_ns < rt.timer_heap[0].deadline_ns
    timer_sift_up_locked(rt, rt.timer_len, item)
    rt.timer_len += 1
    if earlier { scheduler_signal_all_locked(rt) }
}

// Expiration removes the root. A cancelled timer may leave a gap anywhere.
@(private) timer_remove_locked :: proc(rt: ^Runtime, slot: u32) {
    i := rt.tasks[slot].timer_index
    if i < 0 || i >= rt.timer_len { return }
    rt.tasks[slot].timer_index = -1
    rt.timer_len -= 1
    if i == rt.timer_len { return }
    heap := rt.timer_heap[:rt.timer_len]
    last := rt.timer_heap[rt.timer_len]
    if i > 0 && last.deadline_ns < heap[(i-1)/2].deadline_ns {
        timer_sift_up_locked(rt, i, last)
        return
    }
    for 2*i+1 < len(heap) {
        child := 2*i+1
        if child+1 < len(heap) && heap[child+1].deadline_ns < heap[child].deadline_ns { child += 1 }
        if heap[child].deadline_ns >= last.deadline_ns { break }
        timer_put_locked(rt, i, heap[child])
        i = child
    }
    timer_put_locked(rt, i, last)
}

@(private) task_valid_locked :: proc(rt: ^Runtime, t: Task_Token) -> bool {
    return t.runtime == rt.id && int(t.slot) < len(rt.tasks) && t.slot != 0 &&
        rt.tasks[t.slot].generation == t.generation && rt.tasks[t.slot].state != .Free
}

@(private) task_link_child_locked :: proc(rt: ^Runtime, parent_slot, child_slot: u32) {
	parent := &rt.tasks[parent_slot]
	child := &rt.tasks[child_slot]
	child.sibling_prev = parent.child_tail
	child.sibling_next = 0
	if parent.child_tail == 0 {
		parent.child_head = child_slot
	} else {
		rt.tasks[parent.child_tail].sibling_next = child_slot
	}
	parent.child_tail = child_slot
}

@(private) task_unlink_child_locked :: proc(rt: ^Runtime, child_slot: u32) {
	child := &rt.tasks[child_slot]
	parent_token := child.parent
	if parent_token.slot == 0 || parent_token.slot >= u32(len(rt.tasks)) { return }
	parent := &rt.tasks[parent_token.slot]
	if parent.generation != parent_token.generation || parent.state == .Free { return }
	if child.sibling_prev == 0 {
		parent.child_head = child.sibling_next
	} else {
		rt.tasks[child.sibling_prev].sibling_next = child.sibling_next
	}
	if child.sibling_next == 0 {
		parent.child_tail = child.sibling_prev
	} else {
		rt.tasks[child.sibling_next].sibling_prev = child.sibling_prev
	}
	child.sibling_prev, child.sibling_next = 0, 0
}

@(private) task_free_push_locked :: proc(rt: ^Runtime, slot: u32) {
	t := &rt.tasks[slot]
	t.completion = nil
	t.free_next = rt.free_head
	rt.free_head = slot
}

// A signalled worker has a pending wake and will recheck its queues
// before it can sleep again. Claim it once so a burst of fresh tasks can
// wake additional workers. The startup barrier still uses rt.cond.
@(private) scheduler_signal_locked :: #force_inline proc(worker: ^Worker) {
    if !worker.sleeping { return }
    worker.sleeping = false
    sync.cond_signal(&worker.ready)
}

@(private) scheduler_signal_all_locked :: proc(rt: ^Runtime) {
    if rt.idle_workers == 0 { return }
    for &worker in rt.workers { scheduler_signal_locked(&worker) }
}

@(private) Task_Queue :: struct { head, tail: u32 }

@(private) enqueue_locked :: #force_inline proc(rt: ^Runtime, q: ^Task_Queue, slot: u32) {
    rt.tasks[slot].queue_next = 0
    if q.tail == 0 { q.head = slot } else { rt.tasks[q.tail].queue_next = slot }
    q.tail = slot
}

@(private) dequeue_locked :: #force_inline proc(rt: ^Runtime, q: ^Task_Queue) -> u32 {
    slot := q.head
    q.head = rt.tasks[slot].queue_next
    if q.head == 0 { q.tail = 0 }
    return slot
}

@(private) queue_push_locked :: proc(rt: ^Runtime, slot: u32) {
    t := &rt.tasks[slot]
    if t.owner < 0 {
        at := rt.next_queue % rt.base_workers
        rt.next_queue += 1
        enqueue_locked(rt, &rt.workers[at].fresh, slot)
        rt.fresh_count += 1
        if rt.idle_workers != 0 {
            // Prefer the target queue, then any worker allowed to steal it.
            limit := rt.base_workers + rt.blocked_workers
            for offset in 0..<limit {
                candidate := &rt.workers[(at + offset) % limit]
                if candidate.sleeping {
                    scheduler_signal_locked(candidate)
                    break
                }
            }
        }
    } else {
        worker := &rt.workers[t.owner]
        enqueue_locked(rt, &worker.pinned, slot)
        sync.atomic_add(&worker.wake_seq, 1)
        scheduler_signal_locked(worker)
    }

}
@(private) queue_pop_locked :: proc(rt: ^Runtime, worker: int) -> (u32, bool) {
    own := &rt.workers[worker]
    limit := rt.base_workers + rt.blocked_workers
    // A spare outside the active set must still resume its pinned fibers.
    if worker < limit && rt.fresh_count > 0 && (own.prefer_fresh || own.pinned.head == 0) {
        for offset in 0..<limit {
            victim := &rt.workers[(worker + offset) % limit]
            if victim.fresh.head != 0 {
                own.prefer_fresh = false
                rt.fresh_count -= 1
                return dequeue_locked(rt, &victim.fresh), true
            }
        }
    }
    if own.pinned.head == 0 { return 0, false }
    own.prefer_fresh = true
    return dequeue_locked(rt, &own.pinned), true
}

// A running task is permanently pinned to the worker that first dispatches it.
@(private)
task_submit :: proc(
	entry: Task_Entry, data: rawptr, cleanup: Task_Cleanup = nil, owner_worker: int = -1,
	detached_result: bool = false, direct: Direct_Entry = nil, direct_deadline: i64 = 0,
	ready: bool = false, ready_result: Error = .None,
) -> (Task_Token, Error) {
    rt := tls_runtime
    if rt == nil || entry == nil {
        log.debugf("weave/scheduler: task_submit rejected (has_runtime=%v has_entry=%v)", rt != nil, entry != nil)
        return {}, .Invalid
    }
    sync.lock(&rt.mutex)
    parent_token := current_task()
    if !task_valid_locked(rt, parent_token) {
        sync.unlock(&rt.mutex)
        log.debug("weave/scheduler: task_submit rejected (invalid parent task)")
        return {}, .Invalid
    }
    if rt.tasks[parent_token.slot].cancelled {
        sync.unlock(&rt.mutex)
        log.debugf("weave/scheduler: task_submit rejected (parent slot=%d cancelled)", parent_token.slot)
        return {}, .Cancelled
    }
    parent_deadline := effective_deadline_locked(&rt.tasks[parent_token.slot])
    if deadline_expired(parent_deadline) {
        sync.unlock(&rt.mutex)
        log.debugf("weave/scheduler: task_submit rejected (parent slot=%d deadline expired)", parent_token.slot)
        return {}, .Deadline
    }
    if owner_worker < -1 || owner_worker >= rt.base_workers {
        sync.unlock(&rt.mutex)
        log.debugf("weave/scheduler: task_submit rejected (invalid owner_worker=%d)", owner_worker)
        return {}, .Invalid
    }
    slot := rt.free_head
    if slot == 0 {
        sync.unlock(&rt.mutex)
        log.debugf("weave/scheduler: task_submit rejected (task table full, capacity=%d)", len(rt.tasks)-1)
        return {}, .Capacity
    }
    t := &rt.tasks[slot]
    rt.free_head = t.free_next
    generation := t.generation + 1
    if generation == 0 { generation = 1 }
    t.task = {
        generation = generation, state = .Queued, owner = owner_worker,
        entry = entry, data = data, cleanup = cleanup,
        timer_index = -1, scope_parent_index = -1,
        parent = parent_token, inherited_deadline_ns = parent_deadline, detached = detached_result,
    }
    tok := Task_Token{rt.id, slot, generation}
    if parent_scope := rt.tasks[parent_token.slot].explicit_scope; parent_scope != nil {
        scope_index, held, scope_err := scope_task_submitted_locked(parent_scope, tok)
        if scope_err != .None {
            t.state = .Free
            t.entry, t.data, t.cleanup = nil, nil, nil
            t.parent = {}
            task_free_push_locked(rt, slot)
            sync.unlock(&rt.mutex)
            log.debugf("weave/scheduler: task_submit rejected by scope (err=%v)", scope_err)
            return {}, scope_err
        }
        t.scope_parent = parent_scope
        t.scope_parent_index = scope_index
        t.scope_parent_held = held
    }
    rt.tasks[parent_token.slot].submitted_child = true
    task_link_child_locked(rt, parent_token.slot, slot)
    rt.live += 1
    trace_locked(rt, slot, .Submit)
    if ready && !t.scope_parent_held {
        t.state, t.owner, t.scope_parent_started = .Running, tls_worker, true
        publish_terminal_locked(rt, slot, ready_result)
        sync.unlock(&rt.mutex)
        return tok, .None
    }
    if !t.scope_parent_held && (direct == nil || !direct_submit_locked(rt, slot, direct, direct_deadline)) {
        queue_push_locked(rt, slot)
    }
    sync.unlock(&rt.mutex)
    return tok, .None
}

@(private) future_owned_locked :: proc(rt: ^Runtime, tok: Task_Token) -> bool {
    if !task_valid_locked(rt, tok) { return false }
    t := &rt.tasks[tok.slot]
    return t.parent == current_task() && t.completion == nil && t.shared_result == nil
}

@(private) task_data :: proc(tok: Task_Token) -> (rawptr, Error) {
    rt := tls_runtime
    if rt == nil { return nil, .Invalid_Future }
    sync.guard(&rt.mutex)
    if !future_owned_locked(rt, tok) { return nil, .Invalid_Future }
    return rt.tasks[tok.slot].data, .None
}

@(private)
wait_begin :: proc(
	tok: Task_Token, interruptible: bool = true, reason: Wait_Reason = .Other,
	deadline: i64 = 0, on_timer: Error = .Deadline,
) -> (Wait_Token, Error) {
    rt := tls_runtime
    if rt == nil || tls_task == 0 || tok.runtime != rt.id || blocking_region_active() { return {}, .Invalid }
    sync.guard(&rt.mutex)
    if !task_valid_locked(rt, tok) { return {}, .Invalid_Future }
    return wait_register_locked(rt, tok, interruptible, reason, deadline, on_timer)
}

// Caller has validated the task. Joins know both deadlines up front, so
// register the earlier one with a single heap operation.
@(private)
wait_register_locked :: proc(
	rt: ^Runtime, tok: Task_Token, interruptible: bool, reason: Wait_Reason,
	deadline: i64 = 0, on_timer: Error = .Deadline,
) -> (Wait_Token, Error) {
    t := &rt.tasks[tok.slot]
    if interruptible && t.cancelled { return {}, .Cancelled }
    t.wait_generation += 1
    if t.wait_generation == 0 { t.wait_generation = 1 }
    t.wait_result = .None
    t.wait_deadline_ns = 0
    t.wait_explicit_deadline_ns = deadline
    t.wait_explicit_result = on_timer
    t.wait_reason = reason
    t.wait_state = .Registering
    t.wait_interruptible = interruptible
    if interruptible {
        wait_rearm_deadline_locked(rt, tok.slot)
        if t.wait_state == .Woken && t.wait_result != .None { t.wait_state = .None; return {}, t.wait_result }
    }
    return {tok, t.wait_generation}, .None
}

// wait_begin_pool is the entry of a pool call, in one critical section instead of three. It applies
// the cancellation gate (as check_cancel), works out the deadline the call runs to, and registers a
// noninterruptible wait (as wait_begin). `inherit` folds the task's effective deadline into
// `explicit_ns`, as call_deadline does. The returned deadline is the one to queue the job with.
// Error order matches the separate calls: .Cancelled, .Deadline, then .Invalid.
@(private)
wait_begin_pool :: proc(gate, inherit: bool, explicit_ns: i64) -> (w: Wait_Token, deadline_ns: i64, err: Error) {
    rt := tls_runtime
    deadline_ns = explicit_ns
    if rt == nil || tls_task == 0 { return {}, deadline_ns, .Invalid }
    sync.guard(&rt.mutex)
    t := &rt.tasks[tls_task]
    task_deadline := effective_deadline_locked(t)
    if inherit { deadline_ns = earlier_deadline(deadline_ns, task_deadline) }
    if gate && t.cancelled { return {}, deadline_ns, .Cancelled }
    limit := gate ? earlier_deadline(deadline_ns, task_deadline) : deadline_ns
    if deadline_expired(limit) { return {}, deadline_ns, .Deadline }
    if blocking_region_active() { return {}, deadline_ns, .Invalid }
    w, err = wait_register_locked(rt, current_task(), false, .Pool_Job)
    return w, deadline_ns, err
}

@(private) wait_abort :: proc(w: Wait_Token) {
    rt := tls_runtime
    if rt == nil { return }
    sync.lock(&rt.mutex)
    if task_valid_locked(rt, w.task) {
        t := &rt.tasks[w.task.slot]
        if t.wait_generation == w.generation && (t.wait_state == .Registering || t.wait_state == .Woken) {
            wait_clear_locked(rt, w.task.slot)
        }
    }
    sync.unlock(&rt.mutex)
}

wait_set_deadline :: proc(w: Wait_Token, absolute_ns: i64) -> Error {
	if absolute_ns == 0 { return .None }
	rt := tls_runtime
	if rt == nil || w.task.runtime != rt.id { return .Invalid }
	sync.guard(&rt.mutex)
	if !task_valid_locked(rt, w.task) { return .Invalid_Future }
	t := &rt.tasks[w.task.slot]
	if t.wait_generation != w.generation { return .None }
	if current_task() != w.task || !t.wait_interruptible { return .Invalid }
	if t.wait_state != .Registering { return .None }
	t.wait_explicit_deadline_ns = absolute_ns
	t.wait_explicit_result = .Deadline
	wait_rearm_deadline_locked(rt, w.task.slot)
	return .None
}

deadline_after :: proc(d: time.Duration) -> i64 {
	now := deadline_now_ns()
	if d <= 0 { return now }
	amount := i64(d)
	if amount > max(i64) - now { return max(i64) }
	return now + amount
}

set_deadline_ns :: proc(absolute_ns: i64) -> Error {
	rt := tls_runtime
	if rt == nil || tls_task == 0 { return .Invalid }
	sync.lock(&rt.mutex)
	t := &rt.tasks[tls_task]
	t.task_deadline_ns = absolute_ns
	if t.wait_state == .Registering || t.wait_state == .Parked {
		if t.wait_interruptible { wait_rearm_deadline_locked(rt, tls_task) }
	}
	sync.unlock(&rt.mutex)
	return .None
}

@(private) wait_wake :: proc(w: Wait_Token, outcome: Error) -> bool {
    // A local worker keeps its runtime alive until it exits. Foreign wakeups
    // still need the registry lock to pin the target during lookup and use.
    rt := tls_runtime
    if rt != nil && rt.id == w.task.runtime { return wait_wake_pinned(rt, w, outcome) }
    sync.guard(&scheduler_registry_mutex)
    target := scheduler_find_locked(w.task.runtime)
    if target == nil { return false }
    return wait_wake_pinned(target, w, outcome)
}

// A worker, a held registry lock or an outstanding non-interruptible
// operation keeps rt alive until publication. Callers without a pin must
// use wait_wake so lookup and publication cannot race shutdown.
@(private) wait_wake_pinned :: proc(rt: ^Runtime, w: Wait_Token, outcome: Error) -> bool {
    if rt == nil { return wait_wake(w, outcome) }
    sync.guard(&rt.mutex)
    return wait_wake_locked(rt, w, outcome)
}

@(private) wait_wake_locked :: proc(rt: ^Runtime, w: Wait_Token, outcome: Error) -> bool {
    if !task_valid_locked(rt, w.task) { return false }
    t := &rt.tasks[w.task.slot]
    if t.wait_generation != w.generation || (t.wait_state != .Registering && t.wait_state != .Parked) { return false }
    timer_remove_locked(rt, w.task.slot)
    t.wait_deadline_ns = 0
    t.wait_explicit_deadline_ns = 0
    wait_complete_locked(rt, w.task.slot, outcome)
    return true
}

@(private) wait_park :: proc(w: Wait_Token, interruptible: bool = true) -> Error {
    result, _, _ := wait_park_status(w, interruptible)
    return result
}

// wait_park_status is wait_park that also reports the task's cancellation flag and effective deadline
// as they stood when the wait ended. They are read in the critical section that ends the wait, so a
// caller that must report them (a pool call) does not take the runtime mutex again.
@(private)
wait_park_status :: proc(
	w: Wait_Token, interruptible: bool = true,
) -> (result: Error, cancelled: bool, task_deadline_ns: i64) {
    rt := tls_runtime
    if rt == nil || tls_task == 0 { return .Invalid, false, 0 }
    sync.guard(&rt.mutex)
    t := &rt.tasks[tls_task]
    if w.task != current_task() || t.wait_generation != w.generation || t.wait_state == .None {
        return .Invalid, false, 0
    }
    if blocking_region_active() {
        wait_clear_locked(rt, tls_task)
        return .Invalid, false, 0
    }
    result = wait_park_locked(rt, interruptible)
    return result, t.cancelled, effective_deadline_locked(t)
}

@(private) wait_clear_locked :: proc(rt: ^Runtime, slot: u32) {
    t := &rt.tasks[slot]
    timer_remove_locked(rt, slot)
    t.wait_state = .None
    t.wait_deadline_ns = 0
    t.wait_explicit_deadline_ns = 0
}

// Enter and return with rt.mutex held. Only the actual fiber switch runs unlocked.
@(private) wait_park_locked :: proc(rt: ^Runtime, interruptible: bool) -> Error {
    slot := tls_task
    t := &rt.tasks[slot]
    if t.wait_state != .Woken {
        if interruptible && t.wait_deadline_ns != 0 && t.wait_deadline_ns <= deadline_now_ns() {
            t.wait_result = t.wait_deadline_result
        } else {
            t.wait_state, t.state = .Parked, .Parked
            trace_locked(rt, slot, .Park)
            t.ctx = context
            worker := &rt.workers[tls_worker]
            short := t.wait_reason == .Pool_Job || t.wait_reason == .File_IO
            if short { worker.short_waits += 1 }
            sync.unlock(&rt.mutex)
            fiber_switch(&t.fiber, worker.fiber)
            sync.lock(&rt.mutex)
            if short { worker.short_waits -= 1 }
        }
    }
    wait_clear_locked(rt, slot)
    return t.wait_result
}

// SCHEDULER_IDLE_SPIN_NS bounds how long a thread spins for work that is expected within
// microseconds before it sleeps. It is a little longer than a futex sleep and wake round trip,
// and it is the most CPU time one idle transition can spend.
SCHEDULER_IDLE_SPIN_NS :: 20_000
SCHEDULER_SPIN_ENABLED :: #config(WEAVE_IDLE_SPIN, true)

// scheduler_idle_spin returns when `seq` no longer holds `seen` or the spin budget is used up.
// The caller holds no lock and re-checks its queue under its lock afterwards, so a missed or
// spurious change only costs time.
@(private) scheduler_idle_spin :: proc(seq: ^u64, seen: u64, budget: i64 = SCHEDULER_IDLE_SPIN_NS) -> bool {
    start := time.tick_now()
    for {
        for _ in 0..<32 {
            if sync.atomic_load(seq) != seen { return true }
            sync.cpu_relax()
        }
        if i64(time.tick_since(start)) >= budget { return false }
    }
}

// scheduler_pools_enter gives the calling task its runtime's pools without the pool registry lock.
// Pair a non-nil result with scheduler_pools_leave. It returns nil outside a task or once the pools
// are being shut down, and the caller then falls back to pools_acquire.
//
// The user count is raised before the pointer is read, and scheduler_pools_detach clears the pointer
// before it reads the count. So either this call sees nil, or detach sees the user and waits for it.
@(private) scheduler_pools_enter :: proc() -> rawptr {
    rt := tls_runtime
    if rt == nil || tls_task == 0 { return nil }
    sync.atomic_add(&rt.pools_users, 1)
    p := sync.atomic_load(&rt.pools)
    if p == nil { sync.atomic_sub(&rt.pools_users, 1) }
    return p
}

@(private) scheduler_pools_leave :: proc() {
    sync.atomic_sub(&tls_runtime.pools_users, 1)
}

// Look up the runtime on each pass so other runtimes can use the registry while we wait.
// The pointer is valid only under the lock. Removal follows worker joins.
@(private) scheduler_pools_detach :: proc(id: u64) {
    for {
        {
            sync.guard(&scheduler_registry_mutex)
            rt := scheduler_find_locked(id)
            if rt == nil { return }
            sync.atomic_store(&rt.pools, nil)
            if sync.atomic_load(&rt.pools_users) == 0 { return }
        }
        time.sleep(time.Millisecond)
    }
}

@(private) sleep_until :: proc(deadline_ns: i64) -> Error {
    tok := current_task()
    if tok.slot == 0 || blocking_region_active() { return .Invalid }
    rt := tls_runtime
    sync.guard(&rt.mutex)
    _ = wait_register_locked(rt, tok, true, .Sleep, deadline_ns, .None) or_return
    return wait_park_locked(rt, true)
}

@(private) deadline_now_ns :: proc() -> i64 { return time.tick_now()._nsec }

@(private) scheduler_timer_wait_duration :: proc(remaining_ns: i64) -> time.Duration {
	duration := time.Duration(remaining_ns)
	when ODIN_OS == .Windows {
		// sync.cond_wait_with_timeout converts nanoseconds to a u32 millisecond
		// timeout on Windows. Keep positive sub-ms waits from becoming zero and
		// cap long waits below INFINITE so they cannot wrap to an immediate wait.
		minimum := time.Duration(1) * time.Millisecond
		maximum := time.Duration(0xffff_fffe) * time.Millisecond
		if duration < minimum { return minimum }
		if duration > maximum { return maximum }
	}
	return duration
}

// The task trampoline runs on its private stack and returns only through the worker context.
@(private) task_trampoline :: proc "c" (arg: rawptr) {
    context = runtime.default_context()
    rt := tls_runtime
    slot := cast(uintptr)arg
    if rt == nil || slot == 0 { return }
    t := &rt.tasks[slot]
    t.temp = {}
    when !runtime.NO_DEFAULT_TEMP_ALLOCATOR {
        t.temp.arena.minimum_block_size = 64*1024
        t.temp.arena.backing_allocator = runtime.heap_allocator()
    }
    context.logger = rt.logger
    context.temp_allocator = runtime.default_temp_allocator(&t.temp)
    seed := rt.id * 0x9e3779b97f4a7c15 ~ u64(slot) ~ u64(t.generation)
    t.rng.state = seed
    t.rng.inc = (seed << 1) | 1
    context.random_generator = rand.pcg_random_generator(&t.rng)
    t.ctx = context
    t.context_ready = true
    result := t.entry(t.data)
    if blocking_region_finish_task() {
        log.warnf("weave/scheduler: task slot=%d gen=%d returned inside active blocking region; marking .Invalid",
            slot, t.generation)
        result = .Invalid
    }
    // A detached child may have already disappeared and left an error.
    // Only tasks that never admitted a child may skip the implicit drain.
    if t.submitted_child && !t.explicit_scope_drained {
        result = task_scope_drain(Task_Token{rt.id, u32(slot), t.generation}, result)
    }
    completion_cleanup(t)
    runtime.default_temp_allocator_destroy(&t.temp)
    worker := &rt.workers[tls_worker]
    worker.return_value = result
    worker.returned = true
    fiber_switch(&t.fiber, worker.fiber)
    for {}
}

// Enter after the task switches off its stack or fails before dispatch.
// The caller holds rt.mutex. Release it only for cleanup, before publishing
// Complete, and always return with it held.
@(private) publish_terminal_locked :: proc(rt: ^Runtime, slot: u32, result: Error, direct := false) {
    t := &rt.tasks[slot]
    if direct { rt.workers[t.owner].short_waits -= 1 }
    t.result = result
    wait_clear_locked(rt, slot)
    stack := t.stack
    fiber := t.fiber
    t.stack = nil
    t.fiber = nil
    detached_cleanup: Task_Cleanup
    detached_data: rawptr
    if t.detached {
        detached_cleanup = t.cleanup
        detached_data = t.data
        t.cleanup = nil
        t.data = nil
    }
    // A cache hit only moves a slice. Keep this common path in one
    // critical section, but always run system calls and cleanup outside it.
    when ODIN_OS != .Windows {
        worker := &rt.workers[t.owner]
        if len(stack) > 0 && worker.stack_count < len(worker.stack_cache) {
            worker.stack_cache[worker.stack_count] = stack
            worker.stack_count += 1
            stack = nil
        }
    }
    if detached_cleanup != nil || len(stack) > 0 || (ODIN_OS == .Windows && fiber != nil) {
        sync.unlock(&rt.mutex)
        when ODIN_OS == .Windows {
            if fiber != nil { _ = fiber_task_delete(fiber) }
        } else {
            if len(stack) > 0 { fiber_stack_free(stack) }
        }
        if detached_cleanup != nil { detached_cleanup(detached_data) }
        sync.lock(&rt.mutex)
    }
    rt.live -= 1
    scope_task_terminal_locked(rt, slot)
    has_waiter := t.has_join_waiter
    join_waiter := t.join_waiter
    t.has_join_waiter = false
    auto_reap := t.detached && !has_waiter
    if auto_reap {
        task_unlink_child_locked(rt, slot)
        t.state = .Free
        task_free_push_locked(rt, slot)
        t.scope_parent = nil
    } else {
        t.state = .Complete
        if t.shared_result != nil { shared_publish_locked(rt,t) }
        if t.completion != nil { completion_publish_locked(rt, slot) }
    }
    trace_locked(rt, slot, .Complete)
    // A detached result must survive slot retirement. During implicit drain,
    // only the first failure cancels siblings. Their cancellation results
    // must not trigger another traversal of the same subtree.
    if result != .None && !t.observed && task_valid_locked(rt, t.parent) {
        parent := &rt.tasks[t.parent.slot]
        if !parent.explicit_scope_owner && parent.unobserved_error == .None && (auto_reap || parent.scope_closing) {
            parent.unobserved_error = result
            if parent.scope_closing { task_cancel_subtree_locked(rt, t.parent) }
        }
    }
	if rt.live == 0 { scheduler_signal_all_locked(rt) }
    if has_waiter { _ = wait_wake_locked(rt, join_waiter, .None) }
}

@(private) cancel_wait_locked :: proc(rt: ^Runtime, slot: u32) {
    t := &rt.tasks[slot]
    t.cancelled = true
    if t.wait_interruptible && (t.wait_state == .Registering || t.wait_state == .Parked) {
        waiter := Wait_Token{{rt.id, slot, t.generation}, t.wait_generation}
        _ = wait_wake_locked(rt, waiter, .Cancelled)
    }
}

@(private) cancel_task_locked :: proc(rt: ^Runtime, slot: u32) {
    t := &rt.tasks[slot]
    if t.explicit_scope_owner && t.explicit_scope != nil { scope_external_cancel_locked(t.explicit_scope) }
    if t.scope_parent_held { scope_cancel_held_locked(rt, slot) }
    cancel_wait_locked(rt, slot)
}

@(private) task_cancel_subtree_locked :: proc(rt: ^Runtime, owner: Task_Token) {
	slot := rt.tasks[owner.slot].child_head
	for slot != 0 && slot != owner.slot {
		t := &rt.tasks[slot]
		cancel_task_locked(rt, slot)
		if t.child_head != 0 {
			slot = t.child_head
		} else {
			for slot != owner.slot {
				if rt.tasks[slot].sibling_next != 0 {
					slot = rt.tasks[slot].sibling_next
					break
				}
				slot = rt.tasks[slot].parent.slot
			}
		}
    }
}

@(private) task_scope_drain :: proc(owner: Task_Token, result: Error) -> Error {
    rt := tls_runtime
    sync.guard(&rt.mutex)
    parent := &rt.tasks[owner.slot]
    parent.scope_closing = true
    if result != .None { parent.unobserved_error = result }
    // A later sibling may have failed while the first child is still parked.
    for slot := parent.child_head; slot != 0 && parent.unobserved_error == .None; slot = rt.tasks[slot].sibling_next {
        child := &rt.tasks[slot]
        if child.state == .Complete && !child.observed { parent.unobserved_error = child.result }
    }
    if parent.unobserved_error != .None { task_cancel_subtree_locked(rt, owner) }
    drain_children_locked(rt, parent)
    return parent.unobserved_error
}

// Both scope kinds own the same child list. Explicit policies record
// outcomes at publication, independent of the order of cleanup here.
// Re-read the head after each unlock as detached siblings can retire.
@(private) drain_children_locked :: proc(rt: ^Runtime, parent: ^Task_Record) {
    for parent.child_head != 0 {
        slot := parent.child_head
        child := &rt.tasks[slot]
        // The trampoline has closed any blocking region. This join cannot time out.
        err := join_pending_locked(rt, child, false, 0)
        assert(err == .None && child.state == .Complete)
        cleanup, data := task_release_locked(rt, slot)
        if cleanup != nil {
            sync.unlock(&rt.mutex)
            cleanup(data)
            sync.lock(&rt.mutex)
        }
    }
}

// Only a fresh task needs admission checks and a stack. A resumed task
// must run its own defers even when cancellation or a timeout won.
@(private) prepare_task_locked :: proc(rt: ^Runtime, slot: u32) -> Error {
    t := &rt.tasks[slot]
    if deadline_expired(effective_deadline_locked(t)) { return .Deadline }
    if t.cancelled { return .Cancelled }
    arg := rawptr(uintptr(slot))
    when ODIN_OS == .Windows {
        t.fiber = fiber_task_create(rt.stack_size, fiber_task_start, arg)
        if t.fiber == nil { return .Out_Of_Memory }
    } else {
        worker := &rt.workers[t.owner]
        if worker.stack_count > 0 {
            worker.stack_count -= 1
            t.stack = worker.stack_cache[worker.stack_count]
            worker.stack_cache[worker.stack_count] = nil
            rt.stack_reuses += 1
        } else {
            stack, ok := fiber_stack_alloc(rt.stack_size)
            if !ok { return .Out_Of_Memory }
            t.stack = stack
            rt.stack_allocations += 1
        }
        t.fiber = fiber_prepare(t.stack, task_trampoline, arg)
    }
    return .None
}

@(private) worker_main :: proc(th: ^thread.Thread) {
    rt := cast(^Runtime)th.data
    idx := th.user_index
    worker := &rt.workers[idx]
    tls_runtime, tls_worker = rt, idx
    tls_task, tls_generation = 0, 0
    context = runtime.default_context()
    context.logger = rt.logger
    worker.ctx = context
    log.debugf("weave/scheduler: worker %d started (runtime=%d)", idx, rt.id)
    defer log.debugf("weave/scheduler: worker %d stopped (runtime=%d)", idx, rt.id)
    when ODIN_OS == .Windows {
        base_fiber, initialized := fiber_worker_open()
        sync.lock(&rt.mutex)
        worker.fiber = base_fiber
        worker.startup_ready = true
        if !initialized { worker.startup_error = .IO }
        sync.cond_broadcast(&rt.cond)
        for !rt.worker_startup_complete { sync.cond_wait(&rt.cond, &rt.mutex) }
        should_start := initialized && !rt.stopping
        sync.unlock(&rt.mutex)
        if !should_start {
            if initialized && !fiber_worker_close() { worker.shutdown_error = .IO }
            tls_runtime = nil
            return
        }
    }
    spun := false
    for {
        sync.lock(&rt.mutex)
        if rt.live == 0 { rt.stopping = true }
        if rt.stopping { sync.unlock(&rt.mutex); break }
        // Timer completion and dispatch are serialized with remote wake publication.
        now: i64
        if rt.timer_len > 0 { now = deadline_now_ns() }
        for rt.timer_len > 0 && rt.timer_heap[0].deadline_ns <= now {
            item := rt.timer_heap[0]
            timer_remove_locked(rt, item.task_slot)
            if item.task_slot >= u32(len(rt.tasks)) { continue }
            t := &rt.tasks[item.task_slot]
            if t.generation != item.task_generation || t.wait_generation != item.wait_generation ||
               t.wait_deadline_ns != item.deadline_ns || !t.wait_interruptible {
                continue
            }
            if t.wait_state != .Parked && t.wait_state != .Registering { continue }
            t.wait_deadline_ns = 0
            wait_complete_locked(rt, item.task_slot, item.outcome, timer = true)
        }
        slot, ok := queue_pop_locked(rt, idx)
        if !ok {
            // A pool job or file completion for one of this worker's tasks is outstanding and
            // usually lands within microseconds. Spin for it once, without the mutex, before paying
            // for a sleep and a wake. The next pass re-checks everything and sleeps if still idle.
            if rt.spin && !spun && worker.short_waits > 0 {
                spun = true
                seen := sync.atomic_load(&worker.wake_seq)
                sync.unlock(&rt.mutex)
                _ = scheduler_idle_spin(&worker.wake_seq, seen)
                continue
            }
            earliest: i64 = 0
            if rt.timer_len > 0 { earliest = rt.timer_heap[0].deadline_ns }
            if earliest == 0 && rt.detect_deadlock && detect_deadlock_locked(rt) {
                sync.unlock(&rt.mutex)
                log.warnf("weave/scheduler: internal deadlock detected on runtime %d; woke stalled task(s)", rt.id)
                continue
            }
            worker.sleeping = true
            rt.idle_workers += 1
            if earliest == 0 {
                sync.cond_wait(&worker.ready, &rt.mutex)
            } else {
                _ = sync.cond_wait_with_timeout(&worker.ready, &rt.mutex, scheduler_timer_wait_duration(earliest-now))
            }
            rt.idle_workers -= 1
            worker.sleeping = false
            sync.unlock(&rt.mutex)
            continue
        }
        spun = false
        t := &rt.tasks[slot]
        if t.state != .Queued { sync.unlock(&rt.mutex); continue }
        if t.owner < 0 { t.owner = idx }
        if t.fiber == nil {
            if err := prepare_task_locked(rt, slot); err != .None {
                gen := t.generation
                publish_terminal_locked(rt, slot, err)
                sync.unlock(&rt.mutex)
                if err == .Out_Of_Memory {
                    log.errorf("weave/scheduler: failed to allocate fiber/stack " +
                        "for task slot=%d gen=%d (runtime=%d): %v",
                        slot, gen, rt.id, err)
                } else {
                    log.debugf("weave/scheduler: skipped task prepare slot=%d gen=%d (runtime=%d): %v",
                        slot, gen, rt.id, err)
                }
                continue
            }
        }
        t.state = .Running
        if t.scope_parent != nil { t.scope_parent_started = true }
        trace_locked(rt, slot, .Dispatch)
        tls_task, tls_generation = slot, t.generation
        if t.context_ready { context = t.ctx }
        sync.unlock(&rt.mutex)
        fiber_switch(&worker.fiber, t.fiber)
        context = worker.ctx
        tls_task, tls_generation = 0, 0
        if worker.returned {
            worker.returned = false
            sync.guard(&rt.mutex)
            publish_terminal_locked(rt, slot, worker.return_value)
        }
    }
    when ODIN_OS == .Windows {
        if !fiber_worker_close() { worker.shutdown_error = .IO }
    }
    tls_runtime = nil
}

@(private) scheduler_runtimes: [128]^Runtime
@(private) scheduler_registry_mutex: sync.Mutex
@(private) scheduler_registry_add :: proc(rt: ^Runtime) -> bool {
    sync.guard(&scheduler_registry_mutex)
    for i in 0..<len(scheduler_runtimes) {
        if scheduler_runtimes[i] == nil { scheduler_runtimes[i] = rt; return true }
    }
    return false
}
@(private) scheduler_registry_remove :: proc(rt: ^Runtime) {
    sync.guard(&scheduler_registry_mutex)
    sync.lock(&rt.mutex)
    for i in 0..<len(scheduler_runtimes) {
        if scheduler_runtimes[i] == rt { scheduler_runtimes[i] = nil; break }
    }
    sync.unlock(&rt.mutex)
}

scheduler_stack_stats :: proc() -> (allocations, reuses: int) {
    rt := tls_runtime
    if rt == nil { return }
    sync.lock(&rt.mutex)
    allocations, reuses = rt.stack_allocations, rt.stack_reuses
    sync.unlock(&rt.mutex)
    return
}

@(private) run_with_entry :: proc(entry: Task_Entry, data: rawptr, options: Options) -> Error {
    if entry == nil || tls_runtime != nil {
        log.debugf("weave/scheduler: run rejected (has_entry=%v nested=%v)", entry != nil, tls_runtime != nil)
        return .Invalid
    }
    if options.workers > 64 || options.workers < 0 || options.spare_workers < 0 {
        log.debugf("weave/scheduler: run rejected (workers=%d spare_workers=%d)",
            options.workers, options.spare_workers)
        return .Invalid
    }
    n := options.workers
    if n == 0 { n = min(os.get_processor_core_count(), 8) }
    if n <= 0 || options.spare_workers > 64-n {
        log.debugf("weave/scheduler: run rejected (resolved workers=%d spare_workers=%d)", n, options.spare_workers)
        return .Invalid
    }
    max_tasks := options.max_tasks
    if max_tasks <= 0 { max_tasks = 4096 }
    if max_tasks < 2 { max_tasks = 2 }
    rt := new(Runtime)
    if rt == nil {
        log.error("weave/scheduler: failed to allocate Runtime")
        return .Out_Of_Memory
    }
    defer free(rt)
    rt.id = allocate_runtime_id()
    rt.logger = context.logger
    rt.stack_size = options.stack_size
    if rt.stack_size < 64*1024 { rt.stack_size = 256*1024 }
    if u64(max_tasks) > u64(max(u32)) || max_tasks > max(int)/size_of(Task_Record) ||
       max_tasks > max(int)/size_of(Timer_Entry) {
        log.errorf("weave/scheduler: max_tasks=%d overflows table capacity", max_tasks)
        return .Out_Of_Memory
    }
    tasks, tasks_err := make([]Task_Record, max_tasks)
    if tasks_err != nil {
        log.errorf("weave/scheduler: failed to allocate %d task records: %v", max_tasks, tasks_err)
        return .Out_Of_Memory
    }
    rt.tasks = tasks
    defer delete(rt.tasks)
    timer_heap, timer_err := make([]Timer_Entry, max_tasks)
    if timer_err != nil {
        log.errorf("weave/scheduler: failed to allocate %d timer entries: %v", max_tasks, timer_err)
        return .Out_Of_Memory
    }
    rt.timer_heap = timer_heap
    defer delete(rt.timer_heap)
    for i in 0..<max_tasks { rt.tasks[i].timer_index = -1 }
	for i := max_tasks-1; i >= 2; i -= 1 {
		rt.tasks[i].free_next = rt.free_head
		rt.free_head = u32(i)
	}
    total_workers := n + options.spare_workers
    if total_workers > max(int)/size_of(Worker) {
        log.errorf("weave/scheduler: total_workers=%d overflows worker slice", total_workers)
        return .Out_Of_Memory
    }
    workers_buf, workers_err := make([]Worker, total_workers)
    if workers_err != nil {
        log.errorf("weave/scheduler: failed to allocate %d workers: %v", total_workers, workers_err)
        return .Out_Of_Memory
    }
    rt.workers = workers_buf
    defer delete(rt.workers)
    rt.base_workers = n
    rt.detect_deadlock = options.detect_deadlock
    rt.use_uring = POOL_NATIVE_RING_SUPPORTED && options.enable_uring
    rt.ring_requested = options.enable_uring
    rt.spin = SCHEDULER_SPIN_ENABLED && os.get_processor_core_count() > 1
    rt.trace_enabled = options.trace
    rt.live = 1
    rt.tasks[1].task = {generation = 1, state = .Queued, entry = entry, data = data, timer_index = -1}
    rt.workers[0].pinned = {1, 1}
    trace_locked(rt, 1, .Submit)
    if !scheduler_registry_add(rt) {
        log.errorf("weave/scheduler: runtime registry full (limit=%d)", len(scheduler_runtimes))
        return .Capacity
    }
    defer scheduler_registry_remove(rt)
    tls_runtime = rt
    defer tls_runtime = nil
    pools_init(rt.id, options.blocking_workers, options.cpu_workers, options.pool_capacity,
               options.enable_uring, options.enable_iocp) or_return
    defer pools_shutdown(rt.id)
    sync.atomic_store(&rt.pools, rawptr(pools_find(rt.id)))
    net_init(rt.id, options.max_sockets) or_return
    defer net_shutdown(rt.id)
    created := 0
    for i in 0..<total_workers {
        rt.workers[i].index = i
        th := thread.create(worker_main)
        if th == nil { break }
        th.data = rawptr(rt)
        th.user_index = i
        rt.workers[i].thread = th
        created += 1
    }
    // Start even a partial set: on Windows joining a suspended thread starts
    // it. Publish the stop flag first so it can unwind its fiber conversion.
    startup_error := Error.None
    if created != total_workers {
        rt.stopping, rt.worker_startup_complete = true, true
        startup_error = .Out_Of_Memory
        log.errorf("weave/scheduler: created only %d/%d worker threads for runtime %d", created, total_workers, rt.id)
    }
    log.infof("weave/scheduler: runtime %d starting (workers=%d spare=%d " +
        "max_tasks=%d stack=%d uring=%v deadlock=%v trace=%v)",
        rt.id, n, options.spare_workers, max_tasks, rt.stack_size, rt.use_uring, rt.detect_deadlock, rt.trace_enabled)
    workers := rt.workers[:created]
    for &worker in workers { thread.start(worker.thread) }
    when ODIN_OS == .Windows {
        sync.lock(&rt.mutex)
        for startup_error == .None {
            all_ready := true
            for &worker in workers {
                if !worker.startup_ready { all_ready = false; break }
            }
            if all_ready { break }
            sync.cond_wait(&rt.cond, &rt.mutex)
        }
        for &worker in workers {
            if startup_error == .None { startup_error = worker.startup_error }
        }
        if startup_error != .None { rt.stopping = true }
        rt.worker_startup_complete = true
        sync.cond_broadcast(&rt.cond)
        sync.unlock(&rt.mutex)
        if startup_error != .None {
            log.errorf("weave/scheduler: worker startup failed on runtime %d: %v", rt.id, startup_error)
        }
    }
    for &worker in workers {
        thread.join(worker.thread)
        thread.destroy(worker.thread)
    }
    result := rt.tasks[1].result
    if startup_error != .None { result = startup_error }
    for worker, i in rt.workers {
        if worker.shutdown_error != .None {
            log.errorf("weave/scheduler: worker %d shutdown error on runtime %d: %v", i, rt.id, worker.shutdown_error)
            if result == .None { result = worker.shutdown_error }
        }
    }
    if rt.tasks[1].cleanup != nil { rt.tasks[1].cleanup(rt.tasks[1].data) }
    when ODIN_OS != .Windows {
        for i in 1..<len(rt.tasks) {
            if len(rt.tasks[i].stack) > 0 { fiber_stack_free(rt.tasks[i].stack) }
        }
        for worker in rt.workers {
            for i in 0..<worker.stack_count { fiber_stack_free(worker.stack_cache[i]) }
        }
    }
    log.infof("weave/scheduler: runtime %d stopped (result=%v stacks_alloc=%d stacks_reused=%d)",
        rt.id, result, rt.stack_allocations, rt.stack_reuses)
    return result
}

cancel_children :: proc() -> Error {
    rt := tls_runtime
    owner := current_task()
    if rt == nil || owner.slot == 0 { return .Invalid }
    sync.lock(&rt.mutex)
    task_cancel_subtree_locked(rt, owner)
    sync.unlock(&rt.mutex)
    return .None
}

// Cancel is sticky and wakes a parked task. Running code observes it at explicit checkpoints.
@(private) task_cancel :: proc(tok: Task_Token) -> Error {
    rt := tls_runtime
    if rt != nil && rt.id == tok.runtime { return cancel_in_runtime(rt, tok) }
    sync.guard(&scheduler_registry_mutex)
    target := scheduler_find_locked(tok.runtime)
    if target == nil { return .Invalid_Future }
    return cancel_in_runtime(target, tok)
}

@(private) cancel_in_runtime :: proc(rt: ^Runtime, tok: Task_Token, owned := false) -> Error {
    if rt == nil { return .Invalid_Future }
    sync.guard(&rt.mutex)
    if owned {
        if !future_owned_locked(rt, tok) { return .Invalid_Future }
    } else if !task_valid_locked(rt, tok) { return .Invalid_Future }
    cancel_task_locked(rt, tok.slot)
    task_cancel_subtree_locked(rt, tok)
    return .None
}

check_cancel :: proc() -> Error {
    rt := tls_runtime
    if rt == nil || tls_task == 0 { return .Invalid }
    return io_worker_stop(rt, tls_task, 0)
}

// The running task or its non-interruptible pool wait pins the slot.
// Take a single clock reading for the earlier of both deadlines.
@(private) io_worker_stop :: proc(rt: ^Runtime, slot: u32, deadline: i64) -> Error {
    limit := deadline
    if rt != nil {
        sync.guard(&rt.mutex)
        t := &rt.tasks[slot]
        if t.cancelled { return .Cancelled }
        limit = earlier_deadline(limit, effective_deadline_locked(t))
    }
    return .Deadline if deadline_expired(limit) else .None
}

checkpoint :: proc() -> Error {
	if blocking_region_active() { return .Invalid }
	check_cancel() or_return
	yield()
	return check_cancel()
}
yield :: proc() { _ = scheduler_yield(false) }

// With a runnable peer on this worker, a local switch can complete a
// rendezvous before a round trip through the kernel reactor is needed.
@(private) scheduler_yield :: proc(only_if_ready: bool) -> bool {
    rt := tls_runtime
    if rt == nil || tls_task == 0 || blocking_region_active() { return false }
    slot := tls_task
    sync.lock(&rt.mutex)
    if only_if_ready {
        worker := &rt.workers[tls_worker]
        if worker.pinned.head == 0 {
            if worker.fresh.head == 0 || tls_worker >= rt.base_workers + rt.blocked_workers {
                sync.unlock(&rt.mutex)
                return false
            }
            worker.prefer_fresh = true
        }
    }
    t := &rt.tasks[slot]
    t.state = .Queued
    t.ctx = context
    queue_push_locked(rt, slot)
    sync.unlock(&rt.mutex)
    fiber_switch(&t.fiber, rt.workers[tls_worker].fiber)
    return true
}

sleep :: proc(duration: time.Duration) -> Error {
    if duration <= 0 { yield(); return check_cancel() }
    check_cancel() or_return
    return sleep_until(deadline_after(duration))
}

@(private)
task_join_internal :: proc(tok: Task_Token, interruptible: bool, observe: bool, deadline_ns: i64 = 0) -> (Error, bool) {
    rt := tls_runtime
    if rt == nil || tok.runtime != rt.id { return .Invalid, false }
    sync.guard(&rt.mutex)
    if !task_valid_locked(rt, tok) { return .Invalid_Future, false }
    t := &rt.tasks[tok.slot]
    if err := join_pending_locked(rt, t, interruptible, deadline_ns); err != .None { return err, false }
    if observe { t.observed = true }
    return t.result, true
}

// Only the owner can consume a child. A registered join waiter also
// keeps a detached child from being auto-reaped during the switch.
// Return the wait outcome here, leaving the child's own error in t.result.
@(private) join_pending_locked :: proc(rt: ^Runtime, t: ^Task_Record, interruptible: bool, deadline: i64) -> Error {
    for t.state != .Complete {
        if tls_task == 0 || blocking_region_active() { return .Invalid }
        w := wait_register_locked(rt, current_task(), interruptible, .Join, deadline) or_return
        t.join_waiter, t.has_join_waiter = w, true
        result := wait_park_locked(rt, interruptible)
        if t.has_join_waiter && t.join_waiter == w { t.has_join_waiter = false }
        if result != .None { return result }
    }
    return .None
}

@(private) task_join :: proc(tok: Task_Token, interruptible: bool = true) -> Error {
	err, _ := task_join_internal(tok, interruptible, true)
	return err
}

task_join_until :: proc(tok: Task_Token, deadline_ns: i64) -> (completed: bool, err: Error) {
    owner := current_task()
    if owner.slot == 0 { return false, .Invalid }
    rt := tls_runtime
    sync.guard(&rt.mutex)
    if !task_valid_locked(rt, tok) { return false, .Invalid_Future }
    t := &rt.tasks[tok.slot]
    if t.parent != owner { return false, .Invalid_Future }
    join_pending_locked(rt, t, true, deadline_ns) or_return
    t.observed = true
    return true, t.result
}

@(private) task_release :: proc(tok: Task_Token) -> Error {
    rt := tls_runtime
    if rt == nil || tok.runtime != rt.id { return .Invalid_Future }
    sync.lock(&rt.mutex)
    if !task_valid_locked(rt, tok) { sync.unlock(&rt.mutex); return .Invalid_Future }
    t := &rt.tasks[tok.slot]
    if t.parent != current_task() { sync.unlock(&rt.mutex); return .Invalid_Future }
    if t.state != .Complete { sync.unlock(&rt.mutex); return .Busy }
    cleanup, data := task_release_locked(rt, tok.slot)
    sync.unlock(&rt.mutex)
    if cleanup != nil { cleanup(data) }
    return .None
}

// Requires a valid, owned Complete slot. The worker has already retired its
// stack. Transfer the frame to the caller so cleanup runs outside the lock.
@(private) task_release_locked :: proc(rt: ^Runtime, slot: u32) -> (Task_Cleanup, rawptr) {
    t := &rt.tasks[slot]
    cleanup, data := t.cleanup, t.data
    if t.shared_result != nil {
        cleanup, data = shared_drop, t.shared_result
        t.shared_result = nil
    }
    task_unlink_child_locked(rt, slot)
    t.state = .Free
    t.cleanup = nil
    t.data = nil
    task_free_push_locked(rt, slot)
    return cleanup, data
}
