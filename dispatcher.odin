package weave

import "core:log"
import "core:sync"
import "base:runtime"

// Bounded MPSC queue. Posts may come from any thread and pumping runs on the
// attached OS thread. The caller owns the Dispatcher storage. A zero value
// returns .Invalid until initialized with a capacity and allocator. That
// allocator owns the item array and then_on completions, must outlive the
// Dispatcher, and must be safe on threads that post, pump, or discard. Destroyed
// values return .Closed.
Dispatcher_Callback :: proc(data: rawptr)
Dispatcher_Wake :: proc(data: rawptr)
Dispatcher_Cleanup :: proc(data: rawptr)
Dispatcher_Item :: struct { fn: Dispatcher_Callback, data: rawptr, cleanup: Dispatcher_Cleanup, stream: bool }
Dispatcher :: struct {
	mutex: sync.Mutex,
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

// Binds storage to context.allocator. Returns .Busy while the Dispatcher holds
// storage or is attached, and .Invalid when capacity <= 0.
dispatcher_init :: proc(d: ^Dispatcher, capacity: int, wake: Dispatcher_Wake = nil, wake_data: rawptr = nil) -> Error {
	if d == nil || capacity <= 0 {
		log.debugf("weave/dispatcher: init rejected (has_dispatcher=%v capacity=%d)", d != nil, capacity)
		return .Invalid
	}
	if d.attached || len(d.items) != 0 {
		log.debug("weave/dispatcher: init rejected (already initialized or attached)")
		return .Busy
	}
	allocator := context.allocator
	items := make([]Dispatcher_Item, capacity, allocator)
	if items == nil {
		log.errorf("weave/dispatcher: failed to allocate %d item slots", capacity)
		return .Out_Of_Memory
	}
	d^ = Dispatcher{items = items, allocator = allocator, wake = wake, wake_data = wake_data}
	log.debugf("weave/dispatcher: initialized (capacity=%d has_wake=%v)", capacity, wake != nil)
	return .None
}

// Binds pumping to the calling OS thread. Pumping requires attachment.
// Closing does not, and attaching after close returns .Closed.
dispatcher_attach :: proc(d: ^Dispatcher) -> (err: Error) {
	if d == nil {
		log.debug("weave/dispatcher: attach rejected (nil dispatcher)")
		return .Invalid
	}
	tid: int
	defer {
		if err == .Busy {
			log.debug("weave/dispatcher: attach rejected (already attached)")
		} else if err != .None {
			log.debugf("weave/dispatcher: attach rejected (%v)", err)
		} else {
			log.debugf("weave/dispatcher: attached to thread %d", tid)
		}
	}
	dispatcher_lock(d)
	defer dispatcher_unlock(d)
	dispatcher_storage_error(d) or_return
	if d.attached { return .Busy }
	tid = sync.current_thread_id()
	d.owner_thread = tid
	d.attached = true
	return .None
}

// Queues fn(data) for the attached thread. The caller owns data. Reserved slots
// count toward capacity.
dispatcher_post :: proc(d: ^Dispatcher, fn: Dispatcher_Callback, data: rawptr) -> Error {
	return dispatcher_post_owned(d, fn, data, nil)
}

@(private)
dispatcher_post_owned :: proc(
	d: ^Dispatcher, fn: Dispatcher_Callback, data: rawptr, cleanup: Dispatcher_Cleanup,
) -> Error {
	if d == nil || fn == nil {
		log.debugf("weave/dispatcher: post rejected (has_dispatcher=%v has_fn=%v)", d != nil, fn != nil)
		return .Invalid
	}
	dispatcher_lock(d)
	if err := dispatcher_storage_error(d); err != .None {
		dispatcher_unlock(d)
		log.debugf("weave/dispatcher: post rejected (%v)", err)
		return err
	}
	if d.count + d.reserved == len(d.items) {
		cap_len := len(d.items)
		dispatcher_unlock(d)
		log.debugf("weave/dispatcher: post rejected (queue full, capacity=%d)", cap_len)
		return .Capacity
	}
	wake, wake_data := dispatcher_push_locked(d, Dispatcher_Item{fn = fn, data = data, cleanup = cleanup})
	dispatcher_unlock(d)
	// Wake hooks may call back into this dispatcher. Never invoke one under lock.
	dispatcher_run_wake(d, wake, wake_data)
	return .None
}

// Caller holds the lock.
@(private) dispatcher_storage_error :: proc(d: ^Dispatcher) -> Error {
	if d.closed { return .Closed }
	if len(d.items) == 0 { return .Invalid }
	return .None
}

// Caller holds the lock after checking storage and capacity. The active wake
// count stays raised until the hook returns, so destroy cannot free its data.
@(private)
dispatcher_push_locked :: proc(d: ^Dispatcher, item: Dispatcher_Item) -> (wake: Dispatcher_Wake, wake_data: rawptr) {
	was_empty := d.count == 0
	d.items[(d.head+d.count)%len(d.items)] = item
	d.count += 1
	if !was_empty || d.wake == nil { return nil, nil }
	d.active_wakes += 1
	return d.wake, d.wake_data
}

// Caller holds the lock with count > 0.
@(private)
dispatcher_pop_locked :: #force_inline proc(d: ^Dispatcher) -> Dispatcher_Item {
	item := d.items[d.head]
	d.items[d.head] = {}
	d.head = (d.head + 1) % len(d.items)
	d.count -= 1
	return item
}

@(private) dispatcher_run_wake :: proc(d: ^Dispatcher, wake: Dispatcher_Wake, wake_data: rawptr) {
	if wake == nil { return }
	wake(wake_data)
	dispatcher_lock(d)
	d.active_wakes -= 1
	dispatcher_unlock(d)
}

// Reserves a slot so close and destroy cannot race with publish. Pair each
// reservation with exactly one publish or unreserve.
@(private) dispatcher_reserve :: proc(d: ^Dispatcher) -> (err: Error) {
	capacity: int
	defer {
		if err == .Capacity {
			log.debugf("weave/dispatcher: reserve rejected (queue full, capacity=%d)", capacity)
		} else if err != .None {
			log.debugf("weave/dispatcher: reserve rejected (%v)", err)
		}
	}
	dispatcher_lock(d)
	defer dispatcher_unlock(d)
	dispatcher_storage_error(d) or_return
	capacity = len(d.items)
	if d.count+d.reserved == capacity { return .Capacity }
	d.reserved += 1
	return .None
}

@(private) dispatcher_unreserve :: proc(d: ^Dispatcher) {
	dispatcher_lock(d)
	if d.reserved > 0 { d.reserved -= 1 }
	dispatcher_unlock(d)
}

// Consumes one reservation on every path. On error, the caller keeps ownership
// and must not unreserve again.
@(private)
dispatcher_publish_reserved :: proc(
	d: ^Dispatcher, fn: Dispatcher_Callback, data: rawptr, cleanup: Dispatcher_Cleanup,
) -> Error {
	dispatcher_lock(d)
	if d.reserved <= 0 { dispatcher_unlock(d); return .Invalid }
	d.reserved -= 1
	// Close and destroy refuse while a reservation exists, so this check is
	// defensive. It still consumes the reservation before returning.
	if d.closed || len(d.items) == 0 { dispatcher_unlock(d); return .Closed }
	wake, wake_data := dispatcher_push_locked(d, Dispatcher_Item{fn = fn, data = data, cleanup = cleanup})
	dispatcher_unlock(d)
	dispatcher_run_wake(d, wake, wake_data)
	return .None
}

// Runs up to max_count callbacks without the lock. A nonpositive budget_ns
// disables the time limit.
dispatcher_pump :: proc(d: ^Dispatcher, max_count: int, budget_ns: i64 = 0) -> (ran: int, err: Error) {
	if d == nil || max_count < 0 {
		log.debugf("weave/dispatcher: pump rejected (has_dispatcher=%v max_count=%d)", d != nil, max_count)
		return 0, .Invalid
	}
	dispatcher_lock(d)
	if err = dispatcher_storage_error(d); err != .None {
		dispatcher_unlock(d)
		log.debugf("weave/dispatcher: pump rejected (%v)", err)
		return 0, err
	}
	if !d.attached || sync.current_thread_id() != d.owner_thread {
		attached := d.attached
		dispatcher_unlock(d)
		log.debugf("weave/dispatcher: pump rejected (attached=%v wrong_thread=%v)", attached, attached)
		return 0, .Invalid
	}
	d.active_pumps += 1
	dispatcher_unlock(d)
	start := deadline_now_ns()
	for ran < max_count {
		dispatcher_lock(d)
		if d.closed || d.count == 0 { dispatcher_unlock(d); break }
		item := dispatcher_pop_locked(d)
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

// Stops new admissions. Returns .Busy without changing state if a listener or
// reservation exists, or if pending items exist and discard_pending is false.
// Close attached streams and drain their final batches first. A listener keeps
// its slot while its callback runs.
//
// With discard_pending, close and the reservation check happen under one lock.
// This prevents a reservation from surviving the close point. Pending items are
// then discarded without the lock. Each cleanup runs once, and close returns
// only after all those cleanups finish. Ordinary post data remains caller-owned.
dispatcher_close :: proc(d: ^Dispatcher, discard_pending: bool = false) -> Error {
	if d == nil {
		log.debug("weave/dispatcher: close rejected (nil dispatcher)")
		return .Invalid
	}
	dispatcher_lock(d)
	if err := dispatcher_storage_error(d); err != .None {
		dispatcher_unlock(d)
		log.debugf("weave/dispatcher: close rejected (%v)", err)
		return err
	}
	if d.listeners > 0 || d.reserved > 0 || (d.count > 0 && !discard_pending) {
		listeners, reserved, count := d.listeners, d.reserved, d.count
		dispatcher_unlock(d)
		log.debugf("weave/dispatcher: close busy (listeners=%d reserved=%d count=%d discard=%v)",
			listeners, reserved, count, discard_pending)
		return .Busy
	}
	d.closed = true
	if !discard_pending {
		dispatcher_unlock(d)
		log.debug("weave/dispatcher: closed")
		return .None
	}
	d.active_discards += 1
	dispatcher_unlock(d)
	discarded := 0
	for {
		dispatcher_lock(d)
		if d.count == 0 { d.active_discards -= 1; dispatcher_unlock(d); break }
		item := dispatcher_pop_locked(d)
		dispatcher_unlock(d)
		if item.cleanup != nil { item.cleanup(item.data) }
		discarded += 1
	}
	log.debugf("weave/dispatcher: closed (discarded=%d)", discarded)
	return .None
}

// Frees the item array and resets the Dispatcher to an uninitialized, closed
// state. A zero value returns .Invalid, a destroyed value returns .Closed, and
// a live Dispatcher returns .Busy. A closed Dispatcher must have no pending
// items, reservations, listeners, pumps, wakes, or discard cleanups in flight.
//
// Producers must be quiescent before destroy. Calls made afterward return
// .Closed. Post data and discarded then_on values remain caller-owned. The caller
// must release any owned result values, for example by freeing its arena after
// destroy.
dispatcher_destroy :: proc(d: ^Dispatcher) -> Error {
	if d == nil {
		log.debug("weave/dispatcher: destroy rejected (nil dispatcher)")
		return .Invalid
	}
	dispatcher_lock(d)
	if len(d.items) == 0 {
		closed := d.closed
		dispatcher_unlock(d)
		if closed { return .Closed }
		log.debug("weave/dispatcher: destroy rejected (uninitialized)")
		return .Invalid
	}
	if !d.closed || d.count != 0 || d.reserved != 0 || d.listeners != 0 ||
	   d.active_pumps != 0 || d.active_wakes != 0 || d.active_discards != 0 {
		closed, count, reserved, listeners := d.closed, d.count, d.reserved, d.listeners
		pumps, wakes, discards := d.active_pumps, d.active_wakes, d.active_discards
		dispatcher_unlock(d)
		log.debugf("weave/dispatcher: destroy busy (closed=%v count=%d reserved=%d " +
			"listeners=%d pumps=%d wakes=%d discards=%d)",
			closed, count, reserved, listeners, pumps, wakes, discards)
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
	log.debug("weave/dispatcher: destroyed")
	return .None
}

@(private) dispatcher_lock :: #force_inline proc(d: ^Dispatcher) { sync.mutex_lock(&d.mutex) }
@(private) dispatcher_unlock :: #force_inline proc(d: ^Dispatcher) { sync.mutex_unlock(&d.mutex) }

// Typed completion storage is owned by the queue after successful admission.
// The allocator header is the first field so the non-generic cleanup can free it.
@(private) Dispatcher_Completion_Header :: struct { allocator: runtime.Allocator }

Dispatcher_Completion :: struct($T: typeid) {
	using header: Dispatcher_Completion_Header,
	value: T,
	err: Error,
	callback: proc(T, Error),
	discard: proc(T, Error),
}

@(private) Captured_Completion :: struct($T, $C: typeid) {
	using header: Dispatcher_Completion_Header,
	value: T,
	err: Error,
	capture: C,
	callback: proc(C, T, Error),
	discard: proc(C, T, Error),
}

@(private) dispatcher_completion_free :: proc(data: rawptr) {
	allocator := (^Dispatcher_Completion_Header)(data).allocator
	free(data, allocator)
}

// Runs in f's owning Weave task and queues its result for the Dispatcher's
// attached OS thread. Call from a background task. A latency-sensitive host UI
// callback should not wait for f.
//
// then_on checks admission before consuming f. If admission fails, f remains
// available to await. After admission, then_on consumes f. If publishing the
// result fails, the result is dropped and callback does not run. Pointers in
// capture must remain valid through callback delivery or discard.
then_on :: proc{then_on_plain, then_on_captured}

@(private) then_on_plain :: proc(f: Future($T), queue: ^Dispatcher, callback: proc(T, Error)) -> Error {
	return queue_completion(f, queue, Unit{}, callback, (proc(T, Error))(nil), false)
}

@(private) then_on_captured :: proc(
	f: Future($T), queue: ^Dispatcher, capture: $C, callback: proc(C, T, Error),
) -> Error {
	return queue_completion(f, queue, capture, callback, (proc(C, T, Error))(nil), false)
}

// then_on_owned transfers the result and, for the captured form, capture to
// exactly one callback after await consumes f. Admission errors leave f and
// capture caller-owned. Delivery and discard callbacks run without the queue
// mutex, on the attached thread and closing thread respectively. Callback data
// must remain valid until its selected callback returns.
then_on_owned :: proc{then_on_owned_plain, then_on_owned_captured}

@(private) then_on_owned_plain :: proc(
	f: Future($T), queue: ^Dispatcher, callback: proc(T, Error), on_discard: proc(T, Error),
) -> Error {
	return queue_completion(f, queue, Unit{}, callback, on_discard, true)
}

@(private) then_on_owned_captured :: proc(
	f: Future($T), queue: ^Dispatcher, capture: $C,
	callback: proc(C, T, Error), on_discard: proc(C, T, Error),
) -> Error {
	return queue_completion(f, queue, capture, callback, on_discard, true)
}

@(private)
queue_completion :: proc(
	f: Future($T), queue: ^Dispatcher, capture: $C,
	callback: $F, on_discard: $D, owned: bool,
) -> Error {
	if queue == nil || callback == nil || (owned && on_discard == nil) { return .Invalid }
	if blocking_region_active() { return .Invalid }
	if !f.failed {
		owned_data(f.token) or_return
	}
	dispatcher_reserve(queue) or_return
	Plain :: F == (proc(T, Error))
	Completion :: Dispatcher_Completion(T) when Plain else Captured_Completion(T, C)
	c, alloc_err := new(Completion, queue.allocator)
	if alloc_err != nil {
		dispatcher_unreserve(queue)
		log.errorf("weave/dispatcher: failed to allocate completion: %v", alloc_err)
		return .Out_Of_Memory
	}
	c.allocator = queue.allocator
	when !Plain { c.capture = capture }
	c.callback = callback
	c.discard = on_discard
	entry := proc(data: rawptr) {
		completion := (^Completion)(data)
		when Plain {
			completion.callback(completion.value, completion.err)
		} else {
			completion.callback(completion.capture, completion.value, completion.err)
		}
		dispatcher_completion_free(data)
	}
	discard := proc(data: rawptr) {
		completion := (^Completion)(data)
		when Plain {
			if completion.discard != nil { completion.discard(completion.value, completion.err) }
		} else {
			if completion.discard != nil { completion.discard(completion.capture, completion.value, completion.err) }
		}
		dispatcher_completion_free(data)
	}
	value, err := await(f)
	c.value, c.err = value, err
	// Publishing consumes the reservation on every path. Free only c here.
	cleanup := dispatcher_completion_free
	if owned { cleanup = discard }
	if publish_err := dispatcher_publish_reserved(queue, entry, c, cleanup); publish_err != .None {
		log.debugf("weave/dispatcher: completion publish failed (%v)", publish_err)
		if owned { discard(c) } else { dispatcher_completion_free(c) }
		return publish_err
	}
	return .None
}
