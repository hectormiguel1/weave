package weave

@(require)
import "core:log"

// Stream owns its channel storage. Keep the Stream value at a stable address
// while any borrowed Sink or Source is in use. Close it and drain it before destroying it.
Stream :: struct($T: typeid) {
	channel: Chan(T),
	listener: Stream_Listener(T),
}

@(private)
Stream_Listener :: struct($T: typeid) {
	dispatcher: ^Dispatcher,
	scheduled: bool,
	user: rawptr,
	callback: proc(rawptr, T),
	batch: int,
}

// Copy endpoints freely. Their Stream must outlive all producers and consumers.
Sink :: struct($T: typeid) { stream: ^Stream(T) }
Source :: struct($T: typeid) { stream: ^Stream(T) }

stream_make :: proc($T: typeid, capacity: int) -> (stream: Stream(T), err: Error) {
	channel := chan_make(T, capacity) or_return
	return Stream(T){channel = channel}, .None
}

sink :: proc(stream: ^Stream($T)) -> Sink(T) {
	return Sink(T){stream = stream}
}

source :: proc(stream: ^Stream($T)) -> Source(T) {
	return Source(T){stream = stream}
}

emit :: proc(s: Sink($T), value: T, deadline_ns: i64 = 0) -> Error {
	if s.stream == nil { return .Invalid }
	err := chan_send_deadline(&s.stream.channel, value, deadline_ns)
	if err == .None { stream_signal(s.stream) }
	return err
}

try_emit :: proc(s: Sink($T), value: T) -> Error {
	if s.stream == nil { return .Invalid }
	err := chan_try_send(&s.stream.channel, value)
	if err == .None { stream_signal(s.stream) }
	return err
}

receive :: proc(s: Source($T), deadline_ns: i64 = 0) -> (T, Error) {
	if s.stream == nil { return T{}, .Invalid }
	return chan_recv_deadline(&s.stream.channel, deadline_ns)
}

try_receive :: proc(s: Source($T)) -> (T, Error) {
	if s.stream == nil { return T{}, .Invalid }
	return chan_try_recv(&s.stream.channel)
}

// Waits for the first value, then drains immediately available values. If any
// value was received, closure during the drain still returns .None.
receive_many :: proc(s: Source($T), dst: []T, deadline_ns: i64 = 0) -> (count: int, err: Error) {
	if s.stream == nil || len(dst) == 0 { return 0, .Invalid }
	value := receive(s, deadline_ns) or_return
	dst[0] = value
	if len(dst) == 1 { return 1, .None }
	n, _ := try_receive_many(s, dst[1:])
	return n + 1, .None
}

try_receive_many :: proc(s: Source($T), dst: []T) -> (int, Error) {
	if s.stream == nil || len(dst) == 0 { return 0, .Invalid }
	for i in 0..<len(dst) {
		value, err := try_receive(s)
		if err != .None {
			if i == 0 { return 0, err }
			return i, .None
		}
		dst[i] = value
	}
	return len(dst), .None
}

close_stream :: proc(s: ^Stream($T)) -> Error {
	if s == nil { return .Invalid }
	err := close_channel(&s.channel)
	if err == .None { stream_signal(s) }
	return err
}

// Destruction requires a closed, drained stream with no attached listener.
// Destruction must not race with any other Stream operation.
stream_destroy :: proc(s: ^Stream($T)) -> Error {
	if s == nil { return .Invalid }
	chan_lock(&s.channel)
	closed, count, has_listener := s.channel.closed, s.channel.count, s.listener.dispatcher != nil
	chan_unlock(&s.channel)
	if !closed || count != 0 || has_listener {
		log.debugf("weave/stream: destroy busy (closed=%v count=%d has_listener=%v)", closed, count, has_listener)
		return .Busy
	}
	return chan_destroy(&s.channel)
}

// Without a dispatcher, listen starts one cooperative task and returns its
// future. With a dispatcher, it registers one batched host-thread callback.
listen :: proc{
	listen_task, listen_task_error, listen_task_plain, listen_task_plain_error,
	listen_host, listen_host_plain,
}

@(private)
listen_host :: proc(src: Source($T), d: ^Dispatcher, user: $C, callback: proc(C, T), batch: int = 32) -> Error {
	return register_listener(src, d, user, callback, batch)
}

@(private)
listen_host_plain :: proc(src: Source($T), d: ^Dispatcher, callback: proc(T), batch: int = 32) -> Error {
	return register_listener(src, d, Unit{}, callback, batch)
}

@(private)
Listener_Binding :: struct($C, $F: typeid) {
	using header: Dispatcher_Completion_Header,
	capture: C,
	callback: F,
}

@(private)
listener_status :: proc(s: ^Stream($T)) -> Error {
	if s.channel.closed { return .Closed }
	if s.channel.capacity == 0 { return .Invalid }
	if s.listener.dispatcher != nil { return .Busy }
	return .None
}

// Reserve before allocating so the dispatcher and its allocator stay live.
// The stream can close or acquire another listener while the locks are dropped.
@(private)
register_listener :: proc(src: Source($T), d: ^Dispatcher, capture: $C, callback: $F, batch: int) -> (err: Error) {
	s := src.stream
	if s == nil || d == nil || callback == nil || batch <= 0 {
		log.debugf("weave/stream: register_listener rejected (has_stream=%v has_dispatcher=%v has_cb=%v batch=%d)",
			s != nil, d != nil, callback != nil, batch)
		return .Invalid
	}
	c := &s.channel
	{
		defer if err != .None { log.debugf("weave/stream: register_listener rejected (%v)", err) }
		chan_lock(c)
		defer chan_unlock(c)
		listener_status(s) or_return
	}
	{
		defer if err != .None { log.debugf("weave/stream: register_listener reserve failed (%v)", err) }
		dispatcher_reserve(d) or_return
	}
	defer if err != .None { dispatcher_unreserve(d) }
	Binding :: Listener_Binding(C, F)
	b, alloc_err := new(Binding, d.allocator)
	if alloc_err != nil {
		log.errorf("weave/stream: failed to allocate listener binding: %v", alloc_err)
		return .Out_Of_Memory
	}
	b.allocator, b.capture, b.callback = d.allocator, capture, callback
	defer if err != .None { dispatcher_completion_free(b) }
	{
		chan_lock(c)
		defer if err != .None { log.debugf("weave/stream: register_listener lost race (%v)", err) }
		defer chan_unlock(c)
		listener_status(s) or_return
		dispatcher_lock(d)
		defer dispatcher_unlock(d)
		d.listeners += 1
		s.listener = {
			dispatcher = d, user = b, batch = batch,
			callback = proc(data: rawptr, value: T) {
				binding := cast(^Binding)data
				when F == (proc(T)) {
					binding.callback(value)
				} else {
					binding.callback(binding.capture, value)
				}
			},
		}
	}
	log.debugf("weave/stream: listener registered (batch=%d)", batch)
	stream_signal(s)
	return .None
}

// A scheduled batch owns the slot through the last callback. Recheck the
// queue under the same lock used by arrivals so the final wake cannot be lost.
@(private)
stream_signal :: proc(s: ^Stream($T), finished := false) {
	c, l := &s.channel, &s.listener
	chan_lock(c)
	if finished { l.scheduled = false }
	d := l.dispatcher
	if d == nil || l.scheduled { chan_unlock(c); return }
	dispatcher_lock(d)
	wake: Dispatcher_Wake
	data, retired: rawptr
	if c.count > 0 {
		l.scheduled = true
		d.reserved -= 1
		pump := proc(arg: rawptr) {
			stream := cast(^Stream(T))arg
			listener := &stream.listener
			for _ in 0..<listener.batch {
				value, err := chan_try_recv(&stream.channel)
				if err != .None { break }
				listener.callback(listener.user, value)
			}
			stream_signal(stream, true)
		}
		wake, data = dispatcher_push_locked(d, {fn = pump, data = s, stream = true})
	} else if c.closed {
		retired = l.user
		l^ = {}
	}
	dispatcher_unlock(d)
	chan_unlock(c)
	if retired != nil {
		dispatcher_completion_free(retired)
		dispatcher_lock(d)
		d.reserved -= 1
		d.listeners -= 1
		// An idle host waiting for shutdown has no final batch to pump.
		if !finished && d.wake != nil {
			d.active_wakes += 1
			wake, data = d.wake, d.wake_data
		}
		dispatcher_unlock(d)
	}
	dispatcher_run_wake(d, wake, data)
}
