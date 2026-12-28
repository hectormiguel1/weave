package weave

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

stream_make :: proc($T: typeid, capacity: int) -> (Stream(T), Error) {
	channel, err := chan_make(T, capacity)
	if err != .None { return {}, err }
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
receive_many :: proc(s: Source($T), dst: []T, deadline_ns: i64 = 0) -> (int, Error) {
	if s.stream == nil || len(dst) == 0 { return 0, .Invalid }
	value, err := receive(s, deadline_ns)
	if err != .None { return 0, err }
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
	ready := s.channel.closed && s.channel.count == 0 && s.listener.dispatcher == nil
	chan_unlock(&s.channel)
	if !ready { return .Busy }
	return chan_destroy(&s.channel)
}

// One dispatcher slot belongs to the listener until the stream closes and
// its last batch returns. Always take the channel lock before the dispatcher.
listen :: proc(src: Source($T), d: ^Dispatcher, user: ^$U, $callback: proc(^U, T), batch: int = 32) -> Error {
	s := src.stream
	if s == nil || d == nil || callback == nil || batch <= 0 { return .Invalid }
	c := &s.channel
	{
		chan_lock(c); defer chan_unlock(c)
		if c.closed { return .Closed }
		if c.capacity == 0 { return .Invalid }
		if s.listener.dispatcher != nil { return .Busy }
		dispatcher_lock(d); defer dispatcher_unlock(d)
		if err := dispatcher_storage_error(d); err != .None { return err }
		if d.count+d.reserved == len(d.items) { return .Capacity }
		d.reserved += 1
		d.listeners += 1
		s.listener = {
			dispatcher = d, user = user, batch = batch,
			callback = proc(data: rawptr, value: T) { callback(cast(^U)data, value) },
		}
	}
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
	data: rawptr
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
		l^ = {}
		d.reserved -= 1
		d.listeners -= 1
	}
	dispatcher_unlock(d)
	chan_unlock(c)
	dispatcher_run_wake(d, wake, data)
}
