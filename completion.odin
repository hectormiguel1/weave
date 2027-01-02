package weave

import "base:runtime"
@(require)
import "core:log"
@(require)
import "core:sync"

// A single owner consumes results. Publishers already hold the scheduler
// lock when a task becomes Complete. Each admission reserves one ring slot.
@(private) Completion_Event :: struct { token: Task_Token, index: int }

@(private) Completion_State :: struct {
	link:                           ^Completion_State,
	id:                             u64,
	ring:                           []Completion_Event,
	head, ready, pending, sequence: int,
	wait:                           Wait_Token,
}

Completion_Queue :: struct($T: typeid) {
	using methods: ^Completion_Methods(T),
	owner:         Task_Token,
	id:            u64,
	err:           Error,
}

@(private) Completion_Methods :: struct($T: typeid) {
	submit:   proc(_: Completion_Queue(T), _: Future(T)) -> Error,
	pending:  proc(_: Completion_Queue(T)) -> int,
	next:     proc(q: Completion_Queue(T), deadline_ns: i64 = 0) -> (int, T, Error),
	try_next: proc(_: Completion_Queue(T)) -> (int, T, Error),
	destroy:  proc(_: Completion_Queue(T)),
}

completion_queue :: proc($T: typeid, capacity: int) -> (q: Completion_Queue(T)) {
	@(static) methods := Completion_Methods(T) {
		submit   = completion_submit,
		pending  = completion_pending,
		next     = completion_next,
		try_next = completion_try_next,
		destroy  = completion_destroy,
	}
	q.methods = &methods
	q.owner = current_task()
	if q.owner.slot == 0 {
		log.debug("weave/completion: completion_queue rejected (outside task)")
		q.err = .No_Scope
		return
	}
	if capacity <= 0 || capacity > max(int) / size_of(Completion_Event) {
		log.debugf("weave/completion: invalid capacity=%d", capacity)
		q.err = .Invalid
		return
	}
	context.allocator = runtime.heap_allocator()
	state, e := new(Completion_State)
	if e != nil {
		log.errorf("weave/completion: failed to allocate state: %v", e)
		q.err = .Out_Of_Memory
		return
	}
	state.ring, e = make([]Completion_Event, capacity)
	if e != nil {
		log.errorf("weave/completion: failed to allocate ring (capacity=%d): %v", capacity, e)
		free(state)
		q.err = .Out_Of_Memory
		return
	}
	// Only this owner can modify or traverse its list. The id prevents a
	// destroyed alias from accidentally referring to a new allocation.
	owner := &tls_runtime.tasks[q.owner.slot]
	owner.queue_sequence += 1
	q.id, state.id = owner.queue_sequence, owner.queue_sequence
	state.link = owner.completions
	owner.completions = state
	return
}

@(private) completion_state :: proc(q: Completion_Queue($T)) -> (^Completion_State, Error) {
	if q.err != .None {return nil, q.err}
	if q.owner.slot == 0 || q.owner != current_task() {return nil, .Invalid}
	for p := tls_runtime.tasks[q.owner.slot].completions; p != nil; p = p.link {
		if p.id == q.id {return p, .None}
	}
	return nil, .Closed
}

@(private) completion_publish_locked :: proc(rt: ^Runtime, slot: u32) {
	t := &rt.tasks[slot]
	s := t.completion
	s.ring[(s.head + s.ready) % len(s.ring)] = {{rt.id, slot, t.generation}, t.completion_index}
	s.ready += 1
	if s.wait.task.slot != 0 {
		_ = wait_wake_locked(rt, s.wait, .None)
		s.wait = {}
	}
}

// A failed admission leaves the future with the caller. Successful submit
// transfers consumption to the queue until next or destroy.
completion_submit :: proc(q: Completion_Queue($T), f: Future(T)) -> Error {
	s := completion_state(q) or_return
	if f.failed {return f.ready_error}
	rt := tls_runtime
	sync.lock(&rt.mutex)
	if !future_owned_locked(rt, f.token) {
		sync.unlock(&rt.mutex)
		log.debug("weave/completion: submit rejected (invalid future)")
		return .Invalid_Future
	}
	t := &rt.tasks[f.token.slot]
	if s.pending == len(s.ring) {
		cap_len := len(s.ring)
		sync.unlock(&rt.mutex)
		log.debugf("weave/completion: submit rejected (queue full, capacity=%d)", cap_len)
		return .Capacity
	}
	t.completion, t.completion_index = s, s.sequence
	s.sequence += 1
	s.pending += 1
	if t.state == .Complete {completion_publish_locked(rt, f.token.slot)}
	sync.unlock(&rt.mutex)
	return .None
}

completion_pending :: proc(q: Completion_Queue($T)) -> int {
	s, err := completion_state(q)
	if err != .None { return 0 }
	return s.pending // only changed by submit and next on this task
}

completion_next :: proc(q: Completion_Queue($T), deadline_ns: i64 = 0) -> (int, T, Error) {
	return completion_take(q, false, deadline_ns)
}

completion_try_next :: proc(q: Completion_Queue($T)) -> (int, T, Error) {
	return completion_take(q, true, 0)
}

@(private) completion_take :: proc(q: Completion_Queue($T), poll: bool, deadline: i64) -> (int, T, Error) {
	s, err := completion_state(q)
	if err != .None {return -1, {}, err}
	if blocking_region_active() {return -1, {}, .Invalid}
	rt := tls_runtime
	event: Completion_Event
	result: Error
	cleanup: Task_Cleanup
	data: rawptr
	{
		sync.guard(&rt.mutex)
		if s.ready == 0 {
			if s.pending == 0 { return -1, {}, .Closed }
			if poll { return -1, {}, .Busy }
			w, e := wait_register_locked(rt, q.owner, true, .Join, deadline)
			if e != .None { return -1, {}, e }
			s.wait = w
			e = wait_park_locked(rt, true)
			s.wait = {}
			if e != .None { return -1, {}, e }
		}
		event = s.ring[s.head]
		s.head = (s.head+1) % len(s.ring)
		s.ready -= 1
		s.pending -= 1
		child := &rt.tasks[event.token.slot]
		child.observed, result = true, child.result
		cleanup, data = task_release_locked(rt, event.token.slot)
	}
	value, e := take_result(T, data, cleanup, result)
	return event.index, value, e
}

// Detach any outstanding futures. Their owner can still await them, or
// leave them for structured scope cleanup.
completion_destroy :: proc(q: Completion_Queue($T)) {
	s, err := completion_state(q)
	if err != .None {return}
	rt := tls_runtime
	owner := &rt.tasks[q.owner.slot]
	if s.pending != 0 {
		log.debugf("weave/completion: destroying queue with %d pending future(s); detaching", s.pending)
		sync.lock(&rt.mutex)
		for slot := owner.child_head; slot != 0; slot = rt.tasks[slot].sibling_next {
			if rt.tasks[slot].completion == s {rt.tasks[slot].completion = nil}
		}
		sync.unlock(&rt.mutex)
	}
	link := &owner.completions
	for link^ != s {link = &link^.link}
	link^ = s.link
	delete(s.ring, runtime.heap_allocator())
	free(s, runtime.heap_allocator())
}

@(private) completion_cleanup :: proc(t: ^Task_Record) {
	for t.completions != nil {
		p := t.completions
		t.completions = p.link
		delete(p.ring, runtime.heap_allocator())
		free(p, runtime.heap_allocator())
	}
}
