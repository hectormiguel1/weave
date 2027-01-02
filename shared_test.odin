#+test
package weave
import "base:runtime"
import "core:sync"
import "core:testing"

@(test)
shared_continuation_and_parallel :: proc(t: ^testing.T) {
	testing.expect_value(t, run(proc() -> Error {
			s := shared(async(proc() -> int {yield();return 7}))
			defer s->release()
			wait := proc(x: Shared_Future(int)) -> (int, Error) {return x->await()}
			a, b := async(wait, s), async(wait, s)
			if v, e := a->await(); e != .None || v != 7 {return .Invalid}
			if v, e := b->await(); e != .None || v != 7 {return .Invalid}
			f := async(proc() -> int {return 5})->then(
			proc(i: int) -> (int, Error) {return i * 3, .None},
			)
			g := then(f, proc(i: int) -> (bool, Error) {return i == 15, .None})
			if v, e := g->await(); e != .None || !v {return .Invalid}
			counts: [1000]int
			work: [1000]^int
			for &p, i in work {p = &counts[i]}
			parallel_for(
				work[:],
				proc(p: ^int) -> Error {sync.atomic_add(p, 1);return .None},
				{concurrency = 3},
			) or_return
			for n in counts {if n != 1 {return .Invalid}}
			return .None
		}, Options{workers = 4, max_tasks = 12}), Error.None)
}

@(test)
shared_buffer_stays_live_until_last_slice :: proc(t: ^testing.T) {
	testing.expect_value(t, run(proc() -> Error {
			p, e := buffer_pool(1, 64)
			if e != .None {return e}
			b, ae := p->acquire()
			if ae != .None {return ae}
			b.bytes[5] = 91
			s := shared(ready_future(b))
			x, xe := s->await()
			y, ye := s->await()
			if xe != .None || ye != .None {return .Invalid}
			part, se := x->slice(5, 6)
			if se != .None {return .Invalid}
			x->release()
			s->release()
			y->release()
			if _, r := p->acquire();
			   r != .Capacity || part.bytes[0] != 91 || p->destroy() != .Busy {return .Invalid}
			part->release()
			z, ze := p->acquire()
			if ze != .None || raw_data(z.bytes) != raw_data(b.bytes) {return .Invalid}
			z->release()
			return p->destroy()
		}), Error.None)
}

@(test)
shared_timeout_retry_and_cancellation :: proc(t: ^testing.T) {
	testing.expect_value(t, run(proc() -> Error {
			f, p := deferred(int)
			s := shared(f)
			defer s->release()
			if _, e := s->await(1); e != .Deadline {return .Invalid}
			waiter := async(proc(x: Shared_Future(int)) -> (int, Error) {return x->await()}, s)
			yield()
			if waiter->cancel_and_join() != .Cancelled {return .Invalid}
			p->resolve(7) or_return
			if v, e := s->await(); e != .None || v != 7 {return .Invalid}
			return .None
		}, Options{workers = 1}), Error.None)
}

@(test)
load_many_shares_only_identical_keys :: proc(t: ^testing.T) {
	testing.expect_value(t, run(proc() -> Error {
			calls: int
			fs := bind_fs({
				data = &calls,
				load = proc(p: rawptr, name: string, a: runtime.Allocator) -> ([]byte, Error) {
					sync.atomic_add((^int)(p), 1)
					if name == "missing" {return nil, .IO}
					b := make([]byte, 1, a)
					b[0] = name[0]
					return b, .None
				},
			})
			names := [5]string{"z", "a", "missing", "z", "missing"}
			out: [5]Load_Result
			defer {for r in out {blob_release(r.blob)}}
			if fs->load_many(names[:], out[:], 2) != .IO || calls != 3 {return .Invalid}
			if out[0].blob.state != out[3].blob.state ||
			   out[2].err != .IO ||
			   out[4].err != .IO {return .Invalid}
			if out[0].blob.bytes[0] != 'z' || out[1].blob.bytes[0] != 'a' {return .Invalid}
			return .None
		}), Error.None)
}
