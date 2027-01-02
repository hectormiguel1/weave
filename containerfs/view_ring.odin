package containerfs

import "base:runtime"
import "core:log"
import "core:sync"
import w ".."

View_Order :: enum { FIFO, Ready_First }

View_Ring_Options :: struct {
	order: View_Order,
	parallelism: int, // 0 uses four lanes, 1 disables parallel decoding
}

// One producer owns submit and close. One consumer owns poll and recv.
// They can be the same thread. One Weave task runs the event loop.
// The loop may reorder a private batch before publishing any of its slots.
// Paths are borrowed through completion. A successful poll transfers a lease.
View_Ring :: struct {
	container: ^Container,
	options: View_Ring_Options,
	slots: []View_Slot,
	submitted, completed, consumed: u64,
	closed: bool,
	running: int, // 0 before start, 1 running, 2 stopped
	work, ready: Ring_Event,
	wake: proc(rawptr),
	user: rawptr,
}

View_Completion :: struct { ticket: u64, view: View, err: w.Error }

@(private) View_Slot :: struct { request: View_Request, result: View_Completion }

// Only signal a parked or parking task. The buffered signal covers publication
// between arming and parking. Each waiter rechecks its cursor after arming.
@(private) Ring_Event :: struct { waiting: bool, signal: w.Chan(w.Unit) }

@(private) notify :: proc(e: ^Ring_Event) {
	if sync.atomic_exchange(&e.waiting, false) { _ = w.chan_try_send(&e.signal, {}) }
}

// Use fresh, zero-initialized storage. The optional wake hook runs outside
// locks on the loop task. It should notify the host and return promptly.
view_ring_init :: proc(
	r: ^View_Ring, c: ^Container, capacity: int,
	wake: proc(rawptr) = nil, user: rawptr = nil, options: View_Ring_Options = {},
) -> w.Error {
	if options.parallelism < 0 || options.parallelism > 32 {
		log.debugf("containerfs: view_ring_init invalid parallelism=%d", options.parallelism)
		return .Invalid
	}
	if r == nil || c == nil || capacity <= 0 || capacity > max(int)/size_of(View_Slot) {
		log.debugf("containerfs: view_ring_init invalid args (capacity=%d)", capacity)
		return .Invalid
	}
	if r.container != nil { return .Busy }
	pin(c) or_return
	context.allocator = runtime.heap_allocator()
	slots, err := make([]View_Slot, capacity)
	if err != nil {
		log.errorf("containerfs: view_ring_init failed to allocate %d slot(s): %v", capacity, err)
		unpin(c)
		return .Out_Of_Memory
	}
	r^ = View_Ring{container = c, slots = slots, wake = wake, user = user, options = options}
	if r.options.parallelism == 0 { r.options.parallelism = 4 }
	r.work.signal, _ = w.chan_init(w.Unit, 1)
	r.ready.signal, _ = w.chan_init(w.Unit, 1)
	log.debugf("containerfs: view_ring initialized (capacity=%d order=%v parallelism=%d)",
		capacity, r.options.order, r.options.parallelism)
	return .None
}

view_ring_submit :: proc(r: ^View_Ring, path: string, offset: i64 = 0, size: i64 = -1) -> (ticket: u64, err: w.Error) {
	if r == nil || r.container == nil { return 0, .Invalid }
	if sync.atomic_load(&r.closed) || sync.atomic_load(&r.running) == 2 { return 0, .Closed }
	at := sync.atomic_load(&r.submitted)
	if at - sync.atomic_load(&r.consumed) == u64(len(r.slots)) { return 0, .Busy }
	if at == max(u64) { return 0, .Capacity }
	slot := &r.slots[at % u64(len(r.slots))]
	slot.request = {r.container, path, offset, size}
	slot.result.ticket = at+1
	sync.atomic_store(&r.submitted, at+1)
	notify(&r.work)
	return at+1, .None
}

// Caller takes ownership of result.view on success. A member error is
// delivered in result.err. .Busy means the next completion is pending.
view_ring_poll :: proc(r: ^View_Ring) -> (View_Completion, w.Error) {
	if r == nil || r.container == nil { return {}, .Invalid }
	at := sync.atomic_load(&r.consumed)
	stopped := sync.atomic_load(&r.running) == 2
	if at == sync.atomic_load(&r.completed) {
		if stopped { return {}, .Closed }
		return {}, .Busy
	}
	slot := &r.slots[at % u64(len(r.slots))]
	result := slot.result
	slot^ = {}
	sync.atomic_store(&r.consumed, at+1)
	return result, .None
}

// Cooperative receive. Host threads should use poll and the wake hook.
view_ring_recv :: proc(r: ^View_Ring, deadline_ns: i64 = 0) -> (View_Completion, w.Error) {
	for {
		result, err := view_ring_poll(r)
		if err != .Busy { return result, err }
		sync.atomic_store(&r.ready.waiting, true)
		result, err = view_ring_poll(r)
		if err != .Busy {
			sync.atomic_store(&r.ready.waiting, false)
			return result, err
		}
		_, err = w.chan_recv_deadline(&r.ready.signal, deadline_ns)
		sync.atomic_store(&r.ready.waiting, false)
		if err != .None { return {}, err }
	}
}

// This work list lives on the loop task's stack until all lanes join.
// Group duplicate cold members so they never occupy workers waiting for
// another decoder in this batch. Slot indices are relative to the unpublished
// suffix. Only the winning lane touches each group.
@(private) Cold_Work :: struct { batch: []View_Slot, first, next: [32]int, count, cursor: int }

@(private) decode_lane :: proc(work: ^Cold_Work) -> int {
	for {
		group := sync.atomic_add(&work.cursor, 1)
		if group >= work.count { return group }
		for i := work.first[group]; i >= 0; i = work.next[i] {
			slot := &work.batch[i]
			slot.result.view, slot.result.err = borrow(slot.request, true)
		}
	}
}

@(private) run_lane :: proc(work: ^Cold_Work) -> (w.Unit, w.Error) {
	_, err := w.blocking(decode_lane, work)
	return {}, err
}

@(private) decode_cold :: proc(batch: []View_Slot, lanes: int) -> w.Error {
	work := Cold_Work{batch = batch}
	keys: [32]^Record
	for &slot, i in batch {
		if slot.result.err != .Busy { continue }
		req := slot.request
		key, _ := find(req.c.records, req.path, req.c.paths)
		group := 0
		for group < work.count && keys[group] != key {
			group += 1
		}
		if group == work.count {
			keys[group] = key
			work.count += 1
			work.next[i] = -1
		} else {
			work.next[i] = work.first[group]
		}
		work.first[group] = i
	}
	if work.count == 0 { return .None }
	helpers: [31]w.Future(w.Unit)
	n := min(lanes, work.count)-1
	for i in 0..<n {
		helpers[i] = w.async(run_lane, &work)
	}
	// Any admitted worker can finish the entire list, even if additional
	// task slots or pool queue slots are unavailable.
	_, err := run_lane(&work)
	for i in 0..<n {
		_, e := w.await(helpers[i])
		if e != .None && e != .Capacity && err == .None { err = e }
	}
	if err != .None && err != .Capacity {
		log.debugf("containerfs: view_ring decode_cold failed (groups=%d err=%v)", work.count, err)
		return err
	}
	if err == .Capacity {
		log.debugf("containerfs: view_ring decode_cold hit capacity (groups=%d)", work.count)
		for &slot in batch {
			if slot.result.err == .Busy { slot.result.err = .Capacity }
		}
	}
	return w.check_cancel()
}

@(private) publish :: proc(r: ^View_Ring) {
	notify(&r.ready)
	if r.wake != nil { r.wake(r.user) }
}

// Run once in a Weave task. Close drains admissions. Cancellation stops
// the loop after any in-flight worker returns. Destroy reclaims unread views.
view_ring_run :: proc(r: ^View_Ring) -> (unit: w.Unit, err: w.Error) {
	if r == nil || r.container == nil { return {}, .Invalid }
	if _, ok := sync.atomic_compare_exchange_strong(&r.running, 0, 1); !ok { return {}, .Busy }
	log.debug("containerfs: view_ring started")
	defer {
		sync.atomic_store(&r.running, 2)
		publish(r)
		log.debugf("containerfs: view_ring stopped (err=%v)", err)
	}
	for {
		w.check_cancel() or_return
		at := sync.atomic_load(&r.completed)
		end := sync.atomic_load(&r.submitted)
		if at == end {
			sync.atomic_store(&r.work.waiting, true)
			closed := sync.atomic_load(&r.closed)
			if at != sync.atomic_load(&r.submitted) {
				sync.atomic_store(&r.work.waiting, false)
				continue
			}
			if closed { return {}, .None }
			w.chan_recv(&r.work.signal) or_return
			continue
		}
		i := int(at % u64(len(r.slots)))
		n := min(int(end-at), len(r.slots)-i, 32)
		batch := r.slots[i:i+n]
		// Resolve every warm hit locally. With FIFO only the consecutive
		// ready prefix may be exposed. Ready_First partitions by swapping
		// whole slots, keeping each ticket attached to its request.
		ready := 0
		for j in 0..<n {
			slot := &batch[j]
			slot.result.view, slot.result.err = borrow(slot.request, false)
			if slot.result.err == .Busy { continue }
			if j == ready {
				ready += 1
			} else if r.options.order == .Ready_First {
				batch[ready], batch[j] = batch[j], batch[ready]
				ready += 1
			}
		}
		if ready > 0 {
			sync.atomic_store(&r.completed, at+u64(ready))
			publish(r)
		}
		if ready < n {
			// The consumer may already be reusing the published prefix.
			decode_cold(batch[ready:], r.options.parallelism) or_return
			sync.atomic_store(&r.completed, at+u64(n))
			publish(r)
		}
		// A continuously refilled ring must not monopolize one worker.
		if at+u64(n) < sync.atomic_load(&r.submitted) { w.yield() }
	}
}

view_ring_close :: proc(r: ^View_Ring) {
	if r == nil || r.container == nil { return }
	sync.atomic_store(&r.closed, true)
	notify(&r.work)
}

// Join the loop and stop all producer and consumer access before destroy.
// A ring whose loop never started can also be destroyed.
view_ring_destroy :: proc(r: ^View_Ring) -> w.Error {
	if r == nil || r.container == nil { return .Invalid }
	if sync.atomic_load(&r.running) == 1 {
		log.debug("containerfs: view_ring_destroy busy")
		return .Busy
	}
	context.allocator = runtime.heap_allocator()
	for &slot in r.slots { release_view(&slot.result.view) }
	delete(r.slots)
	_ = w.close_channel(&r.work.signal)
	_ = w.close_channel(&r.ready.signal)
	_ = w.chan_destroy(&r.work.signal)
	_ = w.chan_destroy(&r.ready.signal)
	unpin(r.container)
	r^ = {}
	log.debug("containerfs: view_ring destroyed")
	return .None
}
