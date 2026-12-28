package weave

import "core:sync"
import "base:runtime"

// Dispatcher is a bounded MPSC queue. attach binds pumping to the calling OS
// thread; post is safe from any thread. The caller owns the Dispatcher storage.
//
// Lifecycle: a zero Dispatcher is uninitialized and every storage operation on
// it returns .Invalid. dispatcher_init binds capacity and the allocator that owns
// the item array and the completions made by then_on. dispatcher_destroy returns
// the struct to the uninitialized state with closed set, so later calls return
// .Closed. The allocator must be safe to call from any thread that posts, pumps
// or discards, and it must outlive the Dispatcher.
Dispatcher_Callback :: proc(data: rawptr)
Dispatcher_Wake :: proc(data: rawptr)
Dispatcher_Cleanup :: proc(data: rawptr)
Dispatcher_Item :: struct { fn: Dispatcher_Callback, data: rawptr, cleanup: Dispatcher_Cleanup, stream: bool }
Dispatcher :: struct {
	locked: bool,
	items: []Dispatcher_Item,
	allocator: runtime.Allocator,
	head, count, reserved: int,
	listeners: int,       // attached streams holding a reusable dispatcher slot
	active_pumps: int,   // pump callbacks in flight, on the owner thread
	active_wakes: int,   // wake hooks in flight, on any producer thread
	active_discards: int, // discard cleanups in flight, on the closing thread
	owner_thread: int,
	attached, closed: bool,
	wake: Dispatcher_Wake,
	wake_data: rawptr,
}

// dispatcher_init binds storage to context.allocator. It returns .Busy when the
// Dispatcher still holds storage or is attached, and .Invalid when capacity <= 0.
dispatcher_init :: proc(d: ^Dispatcher, capacity: int, wake: Dispatcher_Wake = nil, wake_data: rawptr = nil) -> Error {
	if d == nil || capacity <= 0 { return .Invalid }
	if d.attached || len(d.items) != 0 { return .Busy }
	allocator := context.allocator
	items := make([]Dispatcher_Item, capacity, allocator)
	if items == nil { return .Out_Of_Memory }
	d^ = Dispatcher{items = items, allocator = allocator, wake = wake, wake_data = wake_data}
	return .None
}

// dispatcher_attach binds pumping to the calling OS thread. Call it before
// pumping; attach is not allowed after close.
dispatcher_attach :: proc(d: ^Dispatcher) -> Error {
	if d == nil { return .Invalid }
	dispatcher_lock(d); defer dispatcher_unlock(d)
	if err := dispatcher_storage_error(d); err != .None { return err }
	if d.attached { return .Busy }
	d.owner_thread = sync.current_thread_id()
	d.attached = true
	return .None
}

// dispatcher_post queues fn(data) for the attached thread. data is caller-owned.
// It returns .Capacity when every slot, including reserved slots, is in use.
dispatcher_post :: proc(d: ^Dispatcher, fn: Dispatcher_Callback, data: rawptr) -> Error {
	return dispatcher_post_owned(d, fn, data, nil)
}

@(private)
dispatcher_post_owned :: proc(d: ^Dispatcher, fn: Dispatcher_Callback, data: rawptr, cleanup: Dispatcher_Cleanup) -> Error {
	if d == nil || fn == nil { return .Invalid }
	dispatcher_lock(d)
	if err := dispatcher_storage_error(d); err != .None { dispatcher_unlock(d); return err }
	if d.count + d.reserved == len(d.items) { dispatcher_unlock(d); return .Capacity }
	wake, wake_data := dispatcher_push_locked(d, Dispatcher_Item{fn = fn, data = data, cleanup = cleanup})
	dispatcher_unlock(d)
	// Wake hooks may call back into this dispatcher; never invoke under lock.
	dispatcher_run_wake(d, wake, wake_data)
	return .None
}

// Returns .Closed when the Dispatcher is closed or destroyed and .Invalid when it
// never had storage. Caller holds the lock.
@(private) dispatcher_storage_error :: proc(d: ^Dispatcher) -> Error {
	if d.closed { return .Closed }
	if len(d.items) == 0 { return .Invalid }
	return .None
}

// Caller holds the lock and has checked storage and capacity. Returns the wake
// hook to run after unlock; active_wakes stays raised until dispatcher_run_wake
// finishes, so destroy cannot free the hook's data while it runs.
@(private)
dispatcher_push_locked :: proc(d: ^Dispatcher, item: Dispatcher_Item) -> (wake: Dispatcher_Wake, wake_data: rawptr) {
	was_empty := d.count == 0
	d.items[(d.head+d.count)%len(d.items)] = item
	d.count += 1
	if !was_empty || d.wake == nil { return nil, nil }
	d.active_wakes += 1
	return d.wake, d.wake_data
}

@(private) dispatcher_run_wake :: proc(d: ^Dispatcher, wake: Dispatcher_Wake, wake_data: rawptr) {
	if wake == nil { return }
	wake(wake_data)
	dispatcher_lock(d)
	d.active_wakes -= 1
	dispatcher_unlock(d)
}

// Reserves one slot for a later publish. Reserved slots block closing and
// destroying, so a publish can never race a close. The caller must publish or
// unreserve exactly once.
@(private) dispatcher_reserve :: proc(d: ^Dispatcher) -> Error {
	dispatcher_lock(d); defer dispatcher_unlock(d)
	if err := dispatcher_storage_error(d); err != .None { return err }
	if d.count+d.reserved == len(d.items) { return .Capacity }
	d.reserved += 1
	return .None
}

@(private) dispatcher_unreserve :: proc(d: ^Dispatcher) {
	dispatcher_lock(d)
	if d.reserved > 0 { d.reserved -= 1 }
	dispatcher_unlock(d)
}

// Consumes one reservation whether or not the publish succeeds. On error the
// caller must not unreserve again; it owns and frees its own data.
@(private)
dispatcher_publish_reserved :: proc(d: ^Dispatcher, fn: Dispatcher_Callback, data: rawptr, cleanup: Dispatcher_Cleanup) -> Error {
	dispatcher_lock(d)
	if d.reserved <= 0 { dispatcher_unlock(d); return .Invalid }
	d.reserved -= 1
	// Unreachable through this package: close and destroy refuse while a
	// reservation is held. Kept as a defensive refusal.
	if d.closed || len(d.items) == 0 { dispatcher_unlock(d); return .Closed }
	wake, wake_data := dispatcher_push_locked(d, Dispatcher_Item{fn = fn, data = data, cleanup = cleanup})
	dispatcher_unlock(d)
	dispatcher_run_wake(d, wake, wake_data)
	return .None
}

// Runs at most max_count callbacks and stops after budget_ns of elapsed
// monotonic time. budget_ns <= 0 disables the time limit. Callbacks run unlocked.
dispatcher_pump :: proc(d: ^Dispatcher, max_count: int, budget_ns: i64 = 0) -> (ran: int, err: Error) {
	if d == nil || max_count < 0 { return 0, .Invalid }
	dispatcher_lock(d)
	if err = dispatcher_storage_error(d); err != .None { dispatcher_unlock(d); return 0, err }
	if !d.attached || sync.current_thread_id() != d.owner_thread { dispatcher_unlock(d); return 0, .Invalid }
	d.active_pumps += 1
	dispatcher_unlock(d)
	start := deadline_now_ns()
	for ran < max_count {
		dispatcher_lock(d)
		if d.closed || d.count == 0 { dispatcher_unlock(d); break }
		item := d.items[d.head]
		d.items[d.head] = {}
		d.head = (d.head + 1) % len(d.items)
		d.count -= 1
		if item.stream { d.reserved += 1 }
		dispatcher_unlock(d)
		item.fn(item.data)
		ran += 1
		if budget_ns > 0 && deadline_now_ns()-start >= budget_ns { break }
	}
	dispatcher_lock(d)
	d.active_pumps -= 1
	dispatcher_unlock(d)
	return ran, .None
}

// dispatcher_close stops admissions. Without discard_pending it returns .Busy
// while callbacks or reservations remain, and leaves the Dispatcher open.
// A stream listener keeps a slot even during a callback. Close its stream
// and drain the final batch before closing the dispatcher in either mode.
//
// With discard_pending, admissions close in the same critical section that
// checks for reservations. A reservation can therefore never exist after the
// close point, and discarding can run unlocked. Each discarded item's cleanup
// runs exactly once, and only items posted with cleanup (then_on completions)
// have one. Ordinary post arguments remain caller-owned. Reservations still held
// make close .Busy with no state change. Close returns only after every
// discarded cleanup has returned.
dispatcher_close :: proc(d: ^Dispatcher, discard_pending: bool = false) -> Error {
	if d == nil { return .Invalid }
	dispatcher_lock(d)
	if err := dispatcher_storage_error(d); err != .None { dispatcher_unlock(d); return err }
	if d.listeners > 0 || d.reserved > 0 || (d.count > 0 && !discard_pending) { dispatcher_unlock(d); return .Busy }
	d.closed = true
	if !discard_pending { dispatcher_unlock(d); return .None }
	d.active_discards += 1
	dispatcher_unlock(d)
	for {
		dispatcher_lock(d)
		if d.count == 0 { d.active_discards -= 1; dispatcher_unlock(d); break }
		item := d.items[d.head]
		d.items[d.head] = {}
		d.head = (d.head+1)%len(d.items)
		d.count -= 1
		dispatcher_unlock(d)
		if item.cleanup != nil { item.cleanup(item.data) }
	}
	return .None
}

// dispatcher_destroy releases the item array and resets the struct to the
// uninitialized, closed state. It requires a closed Dispatcher with no pending
// items, reservations, pump callbacks, wake hooks or discard cleanups in flight.
// Those in-flight cases return .Busy and change nothing, so a caller can retry.
//
// Producers must be quiescent before calling destroy: no post, reserve or then_on
// may begin on another thread once destroy has returned. Calls that begin after
// destroy return .Closed. The Dispatcher does not release callback arguments
// (caller-owned) or the values of discarded then_on completions. A result type
// that owns memory must be released by the caller, for example by tracking it
// in an arena the caller frees after destroy.
dispatcher_destroy :: proc(d: ^Dispatcher) -> Error {
	if d == nil { return .Invalid }
	dispatcher_lock(d)
	if len(d.items) == 0 {
		closed := d.closed
		dispatcher_unlock(d)
		if closed { return .Closed }
		return .Invalid
	}
	if !d.closed || d.count != 0 || d.reserved != 0 || d.listeners != 0 || d.active_pumps != 0 || d.active_wakes != 0 || d.active_discards != 0 {
		dispatcher_unlock(d)
		return .Busy
	}
	items, allocator := d.items, d.allocator
	d.items = nil
	d.allocator = {}
	d.head = 0
	d.attached = false
	d.owner_thread = 0
	d.wake = nil
	d.wake_data = nil
	dispatcher_unlock(d)
	delete(items, allocator)
	return .None
}

@(private) dispatcher_lock :: #force_inline proc(d: ^Dispatcher) { spin_lock(&d.locked) }
@(private) dispatcher_unlock :: #force_inline proc(d: ^Dispatcher) { spin_unlock(&d.locked) }

// Typed completion storage is owned by the queue after successful admission.
// The allocator header is the first field so the non-generic cleanup can free it.
@(private) Dispatcher_Completion_Header :: struct { allocator: runtime.Allocator }

Dispatcher_Completion :: struct($T: typeid) {
	using header: Dispatcher_Completion_Header,
	value: T,
	err: Error,
	callback: proc(T, Error),
}

@(private) Captured_Completion :: struct($T, $C: typeid) {
	using header: Dispatcher_Completion_Header,
	value: T,
	err: Error,
	capture: C,
	callback: proc(C, T, Error),
}

@(private) dispatcher_completion_free :: proc(data: rawptr) {
	allocator := (^Dispatcher_Completion_Header)(data).allocator
	free(data, allocator)
}

// then_on consumes f in its owning Weave task, then places its value and error
// on queue for execution by queue's attached OS thread. Run this function from
// a background Weave task: joining is cooperative for that task and should not
// be performed from a latency-sensitive host UI callback.
//
// Admission is checked before f is consumed. If the queue is full, closed or
// uninitialized, or f is stale, foreign or launched by another task, then_on
// returns the error and f stays available to await. Once admitted, f is consumed
// and its result is queued even if publish later fails. A result whose publish
// fails is dropped, and its callback never runs.
// Pointers in a capture must remain valid through callback delivery or discard.
then_on :: proc{then_on_plain, then_on_captured}

@(private) then_on_plain :: proc(f: Future($T), queue: ^Dispatcher, callback: proc(T, Error)) -> Error {
	return queue_completion(f, queue, Unit{}, callback)
}

@(private) then_on_captured :: proc(f: Future($T), queue: ^Dispatcher, capture: $C, callback: proc(C, T, Error)) -> Error {
	return queue_completion(f, queue, capture, callback)
}

@(private)
queue_completion :: proc(f: Future($T), queue: ^Dispatcher, capture: $C, callback: $F) -> Error {
	if queue == nil || callback == nil { return .Invalid }
	if blocking_region_active() { return .Invalid }
	if !f.failed {
		if _, validate_err := owned_data(f.token); validate_err != .None { return validate_err }
	}
	if reserve_err := dispatcher_reserve(queue); reserve_err != .None { return reserve_err }
	Plain :: F == (proc(T, Error))
	Completion :: Dispatcher_Completion(T) when Plain else Captured_Completion(T, C)
	c, alloc_err := new(Completion, queue.allocator)
	if alloc_err != nil { dispatcher_unreserve(queue); return .Out_Of_Memory }
	c.allocator = queue.allocator
	when !Plain { c.capture = capture }
	c.callback = callback
	entry := proc(data: rawptr) {
		completion := (^Completion)(data)
		when Plain {
			completion.callback(completion.value, completion.err)
		} else {
			completion.callback(completion.capture, completion.value, completion.err)
		}
		dispatcher_completion_free(data)
	}
	value, err := await(f)
	c.value, c.err = value, err
	// dispatcher_publish_reserved consumes the reservation on every path, so
	// only the completion is freed here.
	if publish_err := dispatcher_publish_reserved(queue, entry, c, dispatcher_completion_free); publish_err != .None {
		dispatcher_completion_free(c)
		return publish_err
	}
	return .None
}
