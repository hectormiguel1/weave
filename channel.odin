package weave

import "base:runtime"
import "core:log"
import "core:sync"

// Chan is a typed FIFO channel. Capacity zero selects rendezvous behavior.
// A channel is safe to use from multiple Weave workers.
//
// A buffered channel with a non-zero-sized T retains context.allocator from
// chan_init/chan_make solely to free its buffer in chan_destroy. The caller must
// keep that allocator alive and safe to use on the thread calling chan_destroy.
// Zero-sized and rendezvous channels do not allocate or retain an allocator.
//
// Invariants, maintained under the channel lock:
//   - A receiver waits only while the buffer is empty, so a sender that finds a
//     live receiver hands the value to it directly and never buffers it.
//   - A sender waits only while the buffer is full, or while a capacity-zero
//     channel has no receiver.
//   - A waiter record is linked into a queue only while its owning operation is
//     blocked, and the owner unlinks every record before it returns. Queues never
//     hold a record address that outlives its wait.
// Peers complete a waiter only through wait_wake on the waiter's token. That call
// is first-wins, so a select that is registered in several queues is completed by
// exactly one peer. Losing registrations are skipped and removed by their peers.
Chan :: struct($T: typeid) {
	capacity:  int,
	buffer:    []T,
	allocator: runtime.Allocator,
	head, count: int,
	closed:    bool,
	mutex:     sync.Mutex,
	senders:   Chan_Queue(T),
	receivers: Chan_Queue(T),
}

// One record per registration. Every registration of one blocked operation shares
// the same Wait_Token, so the first successful peer wake decides the operation.
Chan_Waiter :: struct($T: typeid) {
	prev, next: ^Chan_Waiter(T),
	linked: bool,
	wait:    Wait_Token,
	value:   T,    // send: the value offered; receive: the value delivered by a peer
	claimed: bool, // set only by the peer whose wait_wake succeeded, under the lock
	outcome: Error,
}

chan_init :: proc($T: typeid, capacity: int) -> (Chan(T), Error) {
	if capacity < 0 {
		log.debugf("weave/chan: invalid capacity=%d", capacity)
		return {}, .Invalid
	}
	c: Chan(T)
	c.capacity = capacity
	// Zero-sized tokens need only the count. No backing allocation or
	// addressable element exists for Unit channels.
	when size_of(T) != 0 {
		if capacity > 0 {
			if capacity > max(int)/size_of(T) {
				log.debugf("weave/chan: capacity=%d overflows buffer size", capacity)
				return {}, .Out_Of_Memory
			}
			allocator := context.allocator
			buf, err := make([]T, capacity, allocator)
			if err != nil {
				log.errorf("weave/chan: failed to allocate buffer (capacity=%d): %v", capacity, err)
				return {}, .Out_Of_Memory
			}
			c.buffer = buf
			c.allocator = allocator
		}
	}
	return c, .None
}

chan_make :: proc($T: typeid, capacity: int) -> (Chan(T), Error) { return chan_init(T, capacity) }

chan_lock :: #force_inline proc(c: ^Chan($T)) { sync.mutex_lock(&c.mutex) }
chan_unlock :: #force_inline proc(c: ^Chan($T)) { sync.mutex_unlock(&c.mutex) }

// The waiter lives in the suspended select frame. Link it directly to
// keep FIFO enqueue, dequeue and timeout removal constant-time without
// growing a shared array through a task's allocator. Caller holds chan_lock.
Chan_Queue :: struct($T: typeid) { first, last: ^Chan_Waiter(T) }

@(private) chan_enqueue :: proc(q: ^Chan_Queue($T), w: ^Chan_Waiter(T)) {
	w.prev, w.next, w.linked = q.last, nil, true
	if q.last != nil { q.last.next = w } else { q.first = w }
	q.last = w
}

@(private) chan_unlink :: proc(q: ^Chan_Queue($T), w: ^Chan_Waiter(T)) {
	if !w.linked { return }
	if w.prev != nil { w.prev.next = w.next } else { q.first = w.next }
	if w.next != nil { w.next.prev = w.prev } else { q.last = w.prev }
	w.prev, w.next, w.linked = nil, nil, false
}

// Caller holds the lock. Unlinks waiters in FIFO order until one accepts the wake,
// and marks that one claimed. A waiter that cannot be woken is stale and is dropped.
@(private) chan_claim :: proc(q: ^Chan_Queue($T), outcome := Error.None) -> ^Chan_Waiter(T) {
	for q.first != nil {
		w := q.first
		chan_unlink(q, w)
		if wait_wake(w.wait, .None) {
			w.claimed, w.outcome = true, outcome
			return w
		}
	}
	return nil
}

@(private) chan_buffer_append :: #force_inline proc(c: ^Chan($T), value: T) {
	when size_of(T) != 0 {
		tail := c.head + c.count
		if tail >= c.capacity { tail -= c.capacity }
		c.buffer[tail] = value
	}
}

// Caller holds the channel lock. Completes a send now if the channel allows it.
// A receiver that cannot be woken is stale and is dropped; the value then goes to
// the next receiver or into the buffer.
chan_send_step_locked :: proc(c: ^Chan($T), value: T) -> (done: bool, err: Error) {
	if c.closed { return true, .Closed }
	if r := chan_claim(&c.receivers); r != nil {
		r.value = value
		return true, .None
	}
	if c.capacity > 0 && c.count < c.capacity {
		chan_buffer_append(c, value)
		c.count += 1
		return true, .None
	}
	return false, .None
}

// Caller holds the channel lock. Completes a receive now if the channel allows it.
// A value taken from a full buffer is replaced by the first live waiting sender,
// so the buffer keeps its FIFO order and the sender's wake is consumed.
chan_recv_step_locked :: proc(c: ^Chan($T)) -> (value: T, done: bool, err: Error) {
	if c.count > 0 {
		when size_of(T) != 0 {
			value = c.buffer[c.head]
			c.head += 1
			if c.head == c.capacity { c.head = 0 }
		}
		c.count -= 1
		if s := chan_claim(&c.senders); s != nil {
			chan_buffer_append(c, s.value)
			c.count += 1
		}
		return value, true, .None
	}
	if s := chan_claim(&c.senders); s != nil { return s.value, true, .None }
	if c.closed { return T{}, true, .Closed }
	return T{}, false, .None
}

// Sends value, blocking until a receiver takes it or the channel closes.
chan_send :: proc(c: ^Chan($T), value: T) -> Error { return chan_send_deadline(c, value, 0) }

// Like chan_send, but gives up at the absolute monotonic deadline_ns (zero waits
// without a timeout). On .Deadline the value was not delivered and no registration
// remains.
chan_send_deadline :: proc(c: ^Chan($T), value: T, deadline_ns: i64) -> Error {
	return chan_send_reason(c, value, deadline_ns, .Channel_Send)
}

@(private) chan_send_reason :: proc(c: ^Chan($T), value: T, deadline_ns: i64, reason: Wait_Reason) -> Error {
	cases := [1]Select_Case(T){{chan = c, op = .Send, value = value}}
	_, _, err := chan_select_reason(cases[:], false, deadline_ns, reason)
	return err
}

// Receives one value, blocking until a sender offers one or the channel closes.
chan_recv :: proc(c: ^Chan($T)) -> (T, Error) { return chan_recv_deadline(c, 0) }

// Like chan_recv, but gives up at the absolute monotonic deadline_ns (zero waits
// without a timeout). On .Deadline no value was taken and no registration remains.
chan_recv_deadline :: proc(c: ^Chan($T), deadline_ns: i64) -> (T, Error) {
	return chan_recv_reason(c, deadline_ns, .Channel_Receive)
}

@(private) chan_recv_reason :: proc(c: ^Chan($T), deadline_ns: i64, reason: Wait_Reason) -> (T, Error) {
	cases := [1]Select_Case(T){{chan = c, op = .Recv}}
	_, value, err := chan_select_reason(cases[:], false, deadline_ns, reason)
	return value, err
}

chan_try_send :: proc(c: ^Chan($T), value: T) -> Error {
	chan_lock(c)
	defer chan_unlock(c)
	done, err := chan_send_step_locked(c, value)
	if done { return err }
	return .Busy
}

chan_try_recv :: proc(c: ^Chan($T)) -> (T, Error) {
	chan_lock(c)
	defer chan_unlock(c)
	value, done, err := chan_recv_step_locked(c)
	if done { return value, err }
	return T{}, .Busy
}

// Closes the channel and wakes each waiter that it can claim. A waiter that a
// different case already completed is skipped, so its claim is not overwritten.
close_channel :: proc(c: ^Chan($T)) -> Error {
	chan_lock(c)
	if c.closed {
		chan_unlock(c)
		return .Closed
	}
	c.closed = true
	woken := 0
	for chan_claim(&c.receivers, .Closed) != nil { woken += 1 }
	for chan_claim(&c.senders, .Closed) != nil { woken += 1 }
	chan_unlock(c)
	if woken > 0 { log.debugf("weave/chan: closed (woke=%d)", woken) }
	return .None
}

chan_closed :: proc(c: ^Chan($T)) -> bool {
	chan_lock(c)
	defer chan_unlock(c)
	return c.closed
}

chan_destroy :: proc(c: ^Chan($T)) -> Error {
	chan_lock(c)
	if !c.closed || c.senders.first != nil || c.receivers.first != nil {
		closed, has_senders, has_receivers := c.closed, c.senders.first != nil, c.receivers.first != nil
		chan_unlock(c)
		log.debugf("weave/chan: destroy busy (closed=%v senders=%v receivers=%v)", closed, has_senders, has_receivers)
		return .Busy
	}
	buf, allocator := c.buffer, c.allocator
	c.buffer = nil
	c.allocator = {}
	c.capacity, c.head, c.count = 0, 0, 0
	chan_unlock(c)
	if buf != nil { delete(buf, allocator) }
	return .None
}
