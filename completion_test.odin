#+test
package weave
import "core:testing"

@(test)
completion_ring_lifetime :: proc(t: ^testing.T) {
	for count in ([2]int{1, 4}) {
		testing.expect_value(t, run(proc() -> Error {
				q := completion_queue(int, 2)
				defer q->destroy()
				id := proc(i: int) -> int {return i}
				for i in 0 ..< 200 {
					a, b := async(id, i * 2), async(id, i * 2 + 1)
					q->submit(a) or_return
					if q->submit(a) != .Invalid_Future {return .Invalid}
					q->submit(b) or_return
					c := async(id, 77)
					if q->submit(c) != .Capacity {return .Invalid}
					if v, e := c->await(); v != 77 || e != .None {return .Invalid}
					if _, e := a->await(); e != .Invalid_Future {return .Invalid}
					for _ in 0 ..< 2 {
						j, v, e := q->next()
						if e != .None || v != j || j / 2 != i {return .Invalid}
					}
					if q->pending() != 0 {return .Invalid}
				}
				child, producer := deferred(int)
				q->submit(child) or_return
				if j, _, e := q->try_next(); j != -1 || e != .Busy {return .Invalid}
				if j, _, e := q->next(1); j != -1 || e != .Deadline {return .Invalid}
				producer->resolve(42, .IO) or_return
				j, v, e := q->next()
				if j != 400 || v != 42 || e != .IO {return .Invalid}
				alias := q
				f := async(id, 12)
				q->submit(f) or_return
				q->destroy()
				if alias->submit(f) != .Closed {return .Invalid}
				if x, r := f->await(); x != 12 || r != .None {return .Invalid}
				return .None
			}, Options{workers = count, max_tasks = 6}), Error.None)
	}
}

@(test)
external_promise_and_immediate_result :: proc(t: ^testing.T) {
	testing.expect_value(t, run(proc() -> Error {
			q := completion_queue(int, 2)
			defer q->destroy()
			f, p := deferred(int)
			q->submit(f) or_return
			x := ready_future(4)
			if !x->is_ready() {return .Invalid}
			q->submit(x) or_return
			if i, v, e := q->try_next(); i != 1 || v != 4 || e != .None {return .Invalid}
			job := proc(p: Promise(int)) -> Error {return p->resolve(42)}
			e, w := blocking(job, p)
			if e != .None || w != .None || p->resolve(0) != .Closed {return .Invalid}
			if i, v, r := q->next(); i != 0 || v != 42 || r != .None {return .Invalid}
			if p->resolve(0) != .Invalid_Future {return .Invalid}
			g, later := deferred(int)
			if g->cancel_and_join() != .Cancelled ||
			   later->resolve(2) != .Invalid_Future {return .Invalid}
			return .None
		}, Options{workers = 2}), Error.None)
}
