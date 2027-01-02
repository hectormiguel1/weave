#+test
package consumer

import w "../.."
import "core:testing"

@(test)
failed_transform_preserves_future :: proc(t: ^testing.T) {
	testing.expect_value(t, w.run(proc() -> w.Error {
		f := w.ready_future(42)
		g := f->then(proc(v: int) -> (int, w.Error) { return v + 1, .None })
		if _, err := g->await(); err != .Capacity { return .Invalid }
		if v, err := f->await(); v != 42 || err != .None { return .Invalid }
		return .None
	}, w.Options{workers = 1, max_tasks = 3}), w.Error.None)
}

@(test)
public_completion_and_shared_views :: proc(t: ^testing.T) {
	testing.expect_value(t, w.run(proc() -> w.Error {
		q := w.completion_queue(int, 2)
		if q.err != .None { return q.err }
		defer q->destroy()
		a, producer := w.deferred(int)
		q->submit(a) or_return
		q->submit(w.ready_future(7)) or_return
		if i, v, err := q->try_next(); i != 1 || v != 7 || err != .None { return .Invalid }
		producer->resolve(42) or_return
		if i, v, err := q->next(); i != 0 || v != 42 || err != .None { return .Invalid }
		pool, e := w.buffer_pool(1, 128)
		if e != .None { return e }
		b, ae := pool->acquire()
		if ae != .None { return ae }
		b.bytes[0] = 19
		s := w.shared(w.ready_future(b))
		if s.err != .None { return s.err }
		data, de := s->await()
		s->release()
		if de != .None || data.bytes[0] != 19 { return .Invalid }
		data->release()
		return pool->destroy()
	}), w.Error.None)
}
