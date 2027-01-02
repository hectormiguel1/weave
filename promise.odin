package weave

@(require)
import "core:log"
@(require)
import "core:sync"

// An external producer can complete a pending operation exactly once.
// Tokens stay safe to reject after the consumer or its runtime disappears.
Promise :: struct($T: typeid) { using methods: ^Promise_Methods(T), token: Task_Token }
@(private) Promise_Methods :: struct($T: typeid) {
	resolve: proc(p: Promise(T), value: T, err: Error = .None) -> Error,
}
@(private) Promise_Frame :: struct($T: typeid) { result: Result(T), resolved: bool, wait: Wait_Token }

@(private) promise_make :: proc($T: typeid, value: T, err: Error, ready: bool) -> (Future(T), Promise(T)) {
	@(static) methods := Promise_Methods(T){promise_resolve}
	p := Promise(T) {
		methods = &methods,
	}
	frame, ok := alloc_frame(Promise_Frame(T))
	if !ok {
		log.error("weave/promise: failed to allocate Promise_Frame")
		return future_launch_failed(T, .Out_Of_Memory), p
	}
	frame.result, frame.resolved = {value, err}, ready
	entry := proc(data: rawptr) -> Error {
		f := (^Promise_Frame(T))(data)
		rt := tls_runtime
		sync.guard(&rt.mutex)
		w := wait_register_locked(rt, current_task(), true, .Explicit) or_return
		if f.resolved {
			wait_clear_locked(rt, tls_task)
			return f.result.err
		}
		f.wait = w
		wait_park_locked(rt, true) or_return
		return f.result.err
	}
	cleanup := proc(data: rawptr) {
		when T == Blob {release_result((^Promise_Frame(T))(data).result.value)}
		frame_free(data)
	}
	token, e := task_submit(entry, frame, cleanup, ready = ready, ready_result = err)
	if e != .None {frame_free(frame);return future_launch_failed(T, e), p}
	p.token = token
	return Future(T){ops = future_ops(T), token = token}, p
}

ready_future :: proc(value: $T, err: Error = .None) -> Future(T) {
	f, _ := promise_make(T, value, err, true)
	return f
}

deferred :: proc($T: typeid) -> (Future(T), Promise(T)) { return promise_make(T, {}, .None, false) }

// A successful call transfers ownership of a Blob. A refusal leaves it
// with the producer. The caller must never mutate a published result.
promise_resolve :: proc(p: Promise($T), value: T, err: Error = .None) -> (reject: Error) {
	defer if reject != .None {
		log.debugf("weave/promise: resolve rejected (runtime=%d slot=%d err=%v)", p.token.runtime, p.token.slot, reject)
	}
	sync.guard(&scheduler_registry_mutex)
	rt := scheduler_find_locked(p.token.runtime)
	if rt == nil {return .Invalid_Future}
	sync.guard(&rt.mutex)
	if !task_valid_locked(rt, p.token) {return .Invalid_Future}
	t := &rt.tasks[p.token.slot]
	if t.state == .Complete || t.cancelled {return .Closed}
	f := (^Promise_Frame(T))(t.data)
	if f.resolved {return .Closed}
	if f.wait.task.slot != 0 && !wait_wake_locked(rt, f.wait, .None) {return .Closed}
	f.result, f.resolved = {value, err}, true
	return .None
}
