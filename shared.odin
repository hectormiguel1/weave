package weave

import "base:runtime"
import "core:log"
import "core:sync"

// A share keeps the original result frame alive. Both the producer slot
// and each external owner hold a reference. Waiters run in the same runtime.
@(private) Shared_State :: struct {
	token:   Task_Token,
	frame:   rawptr,
	cleanup: Task_Cleanup,
	refs:    int,
	ready:   bool,
	err:     Error,
	waiters: ^Shared_Waiter,
}
@(private) Shared_Waiter :: struct { token: Wait_Token, next: ^Shared_Waiter }

Shared_Future :: struct($T: typeid) {
	using methods: ^Shared_Methods(T),
	state:         ^Shared_State,
	err:           Error,
}

@(private) Shared_Methods :: struct($T: typeid) {
	await:   proc(f: Shared_Future(T), deadline_ns: i64 = 0) -> (T, Error),
	retain:  proc(_: Shared_Future(T)) -> Shared_Future(T),
	release: proc(_: Shared_Future(T)),
}

shared :: proc(f: Future($T)) -> (s: Shared_Future(T)) {
	@(static) methods := Shared_Methods(T){shared_await, shared_retain, shared_release}
	s.methods = &methods
	if f.failed {s.err = f.ready_error;return}
	rt := tls_runtime
	if rt == nil || current_task().slot == 0 {
		log.debug("weave/shared: shared rejected (outside task)")
		s.err = .No_Scope
		return
	}
	p, e := new(Shared_State, runtime.heap_allocator())
	if e != nil {
		log.errorf("weave/shared: failed to allocate Shared_State: %v", e)
		s.err = .Out_Of_Memory
		return
	}
	defer if s.err != .None {free(p, runtime.heap_allocator())}
	sync.lock(&rt.mutex)
	if !task_valid_locked(rt, f.token) {
		sync.unlock(&rt.mutex)
		log.debug("weave/shared: shared rejected (invalid future)")
		s.err = .Invalid_Future
		return
	}
	t := &rt.tasks[f.token.slot]
	if t.parent != current_task() ||
	   t.completion != nil ||
	   t.shared_result != nil {
		sync.unlock(&rt.mutex)
		log.debug("weave/shared: shared rejected (future not owned or already consumed)")
		s.err = .Invalid_Future
		return
	}
	p.token, p.frame, p.cleanup, p.refs = f.token, t.data, t.cleanup, 2
	t.shared_result, t.observed = p, true
	if t.state == .Complete {shared_publish_locked(rt, t)}
	sync.unlock(&rt.mutex)
	s.state = p
	return
}

@(private) shared_publish_locked :: proc(rt: ^Runtime, t: ^Task_Record) {
	p := t.shared_result
	p.ready, p.err = true, t.result
	for w := p.waiters; w != nil; w = w.next {
		_ = wait_wake_locked(rt, w.token, .None)
	}
	p.waiters = nil
}

@(private) shared_drop :: proc(data: rawptr) {
	p := (^Shared_State)(data)
	if p == nil || sync.atomic_sub(&p.refs, 1) != 1 {return}
	if p.cleanup != nil {p.cleanup(p.frame)}
	free(p, runtime.heap_allocator())
}

shared_retain :: proc(f: Shared_Future($T)) -> Shared_Future(T) {
	if f.state != nil {sync.atomic_add(&f.state.refs, 1)}
	return f
}

shared_release :: proc(f: Shared_Future($T)) {
	p := f.state
	if p == nil {return}
	// Eagerly recycle completed slots when the launcher drops its share.
	rt := tls_runtime
	if rt != nil && current_task().slot != 0 {
		sync.lock(&rt.mutex)
		if task_valid_locked(rt, p.token) &&
		   rt.tasks[p.token.slot].parent == current_task() &&
		   p.ready {
			_, _ = task_release_locked(rt, p.token.slot)
			shared_drop(p) // slot reference, caller still owns one
		}
		sync.unlock(&rt.mutex)
	}
	shared_drop(p)
}

shared_await :: proc(f: Shared_Future($T), deadline_ns: i64 = 0) -> (out: T, err: Error) {
	if f.err != .None {return {}, f.err}
	rt, p := tls_runtime, f.state
	if rt == nil || p == nil || rt.id != p.token.runtime || tls_task == 0 || blocking_region_active() {
		return {}, .Invalid
	}
	{
		sync.guard(&rt.mutex)
		if !p.ready {
			w := wait_register_locked(rt, current_task(), true, .Join, deadline_ns) or_return
			// The stack node stays live through publication or unlink on interruption.
			node := Shared_Waiter{token = w, next = p.waiters}
			p.waiters = (^Shared_Waiter)(rawptr(&node))
			if stop := wait_park_locked(rt, true); stop != .None {
				link := &p.waiters
				for link^ != nil && link^ != &node { link = &link^.next }
				if link^ == &node { link^ = node.next }
				return {}, stop
			}
		}
	}
	result := (^Result(T))(p.frame)
	value := result.value
	when T == Blob { value = blob_retain(value) }
	err = result.err != .None ? result.err : p.err
	when T == []Dir_Entry {
		// Owned async_ls listings read nil on error. The frame still owns
		// the storage until the last release runs the producer cleanup.
		if err != .None && p.cleanup == async_ls_cleanup { return nil, err }
	}
	return value, err
}

@(private) Continuation :: struct($A, $B, $C, $F: typeid) {
	result:    Result(B),
	input:     Shared_Future(A),
	capture:   C,
	transform: F,
}

@(private) launch_transform :: proc($B: typeid, f: Future($A), capture: $C, transform: $F) -> Future(B) {
	if transform == nil {
		log.debug("weave/shared: then rejected (nil transform)")
		return future_launch_failed(B, .Invalid)
	}
	frame, ok := alloc_frame(Continuation(A, B, C, F))
	if !ok {
		log.error("weave/shared: failed to allocate continuation frame")
		return future_launch_failed(B, .Out_Of_Memory)
	}
	frame.input, frame.capture, frame.transform = shared(f), capture, transform
	if frame.input.err != .None {
		err := frame.input.err
		frame_free(frame)
		return future_launch_failed(B, err)
	}
	entry := proc(data: rawptr) -> Error {
		a := (^Continuation(A, B, C, F))(data)
		v, e := shared_await(a.input)
		defer {when A == Blob {blob_release(v)}}
		if e != .None {return e}
		when F == (proc(A) -> (B, Error)) {
			a.result.value, a.result.err = a.transform(v)
		} else {
			a.result.value, a.result.err = a.transform(a.capture, v)
		}
		return a.result.err
	}
	cleanup := proc(data: rawptr) {
		a := (^Continuation(A, B, C, F))(data)
		when B == Blob {release_result(a.result.value)}
		shared_release(a.input)
		frame_free(data)
	}
	token, err := task_submit(entry, frame, cleanup)
	if err != .None {
		// The transform never ran, so nobody else can hold this share.
		// Undo the reservation without releasing the producer or its data.
		rt := tls_runtime
		sync.lock(&rt.mutex)
		source := &rt.tasks[f.token.slot]
		source.shared_result, source.observed = nil, false
		sync.unlock(&rt.mutex)
		free(frame.input.state, runtime.heap_allocator())
		frame_free(frame)
		return future_launch_failed(B, err)
	}
	return {ops = future_ops(B), token = token}
}

// The input of a transform is borrowed until the callback returns.
// A Blob returned from the callback must own its own lease.
then :: proc{then_plain, then_captured}

@(private) then_plain :: proc(f: Future($A), transform: proc(_: A) -> ($B, Error)) -> Future(B) {
	return launch_transform(B, f, Unit{}, transform)
}

@(private) then_captured :: proc(f: Future($A), capture: $C, transform: proc(C, A) -> ($B, Error)) -> Future(B) {
	return launch_transform(B, f, capture, transform)
}
