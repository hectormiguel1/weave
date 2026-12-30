package weave

import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
future_hits: int
@(private = "file")
future_stage: int
@(private = "file")
future_cb_value: int
@(private = "file")
future_cb_err: Error

// Shared by future_test and group_test to guard global test counters.
future_test_mutex: sync.Mutex

// Shared with group_test.odin.
run_future_app :: proc(t: ^testing.T, app: proc() -> Error, options := Options{workers = 1, max_tasks = 64}, loc := #caller_location) {
	testing.expect_value(t, run(app, options), Error.None, loc)
}

@(private = "file")
Aligned :: struct #align(64) { lanes: [8]u64 }

@(private = "file")
fut_value0 :: proc() -> int { return 40 }
@(private = "file")
fut_value1 :: proc(v: int) -> int { return v + 2 }
@(private = "file")
fut_err0 :: proc() -> (int, Error) { return 0, .IO }
@(private = "file")
fut_void0 :: proc() { sync.atomic_add(&future_hits, 1) }
@(private = "file")
fut_void1 :: proc(v: int) { sync.atomic_add(&future_hits, v) }
@(private = "file")
fut_partial :: proc() -> (int, Error) { return 5, .IO }
@(private = "file")
fut_deadline_payload :: proc() -> (int, Error) { return 0, .Deadline }
@(private = "file")
fut_sleep_value :: proc() -> (val: int, err: Error) {
	sleep(30 * time.Millisecond) or_return
	return 42, .None
}
@(private = "file")
fut_block_sleep :: proc() -> (int, Error) { return 0, sleep(5 * time.Second) }
@(private = "file")
fut_until_cancel :: proc() -> (int, Error) {
	for check_cancel() == .None { yield() }
	return 1, .Cancelled
}
@(private = "file")
fut_poll_gate :: proc() -> (int, Error) {
	sync.atomic_store(&future_stage, 1)
	for sync.atomic_load(&future_stage) != 2 { yield() }
	return 40, .None
}

@(private = "file")
Future_Case :: struct {
	app:     proc() -> Error,
	options: Options,
	want:    Error,
	hits:    int,
	max_dur: time.Duration,
}

@(private = "file")
run_future_cases :: proc(t: ^testing.T, cases: []Future_Case, loc := #caller_location) {
	sync.guard(&future_test_mutex)
	for c in cases {
		opts := c.options
		if opts.workers == 0 { opts.workers = 1 }
		if opts.max_tasks == 0 { opts.max_tasks = 64 }
		if c.hits >= 0 { sync.atomic_store(&future_hits, 0) }
		start := time.tick_now()
		err := run(c.app, opts)
		elapsed := time.tick_since(start)
		testing.expect_value(t, err, c.want, loc)
		if c.hits >= 0 { testing.expect_value(t, sync.atomic_load(&future_hits), c.hits, loc) }
		if c.max_dur > 0 {
			testing.expectf(t, elapsed < c.max_dur, "elapsed %v >= %v", elapsed, c.max_dur, loc = loc)
		}
	}
}

@(test)
test_future_cases :: proc(t: ^testing.T) {
	w2 := Options{workers = 2, max_tasks = 64}
	cases := []Future_Case{
		{app = proc() -> Error {
			a := async(fut_value0)
			b := async(fut_value1, 2)
			c := async(fut_err0)
			d := async(proc(v: int) -> (int, Error) { return v, nil }, 5)
			e := async(fut_void0)
			f := async(fut_void1, 7)
			g := async(proc() -> Aligned { return {lanes = {1, 2, 3, 4, 5, 6, 7, 8}} })
			h := async(proc(v: u64) -> (Aligned, Error) {
				al: Aligned
				al.lanes[0] = v
				return al, .None
			}, 9)
			s0 := async(proc() -> Error { return .None })
			s1 := async(proc(v: int) -> Error { return .Invalid if v > 0 else .None }, 1)
			check((await(a) or_return) == 40) or_return
			check((await(b) or_return) == 4) or_return
			cv, ce := await(c)
			check(cv == 0 && ce == .IO) or_return
			check((await(d) or_return) == 5) or_return
			s0v, s0e := await(s0)
			check(s0v == .None && s0e == .None) or_return
			s1v, s1e := await(s1)
			check(s1v == .Invalid && s1e == .None) or_return
			_ = await(e) or_return
			_ = await(f) or_return
			check(sync.atomic_load(&future_hits) == 8) or_return
			check((await(g) or_return).lanes[7] == 8) or_return
			ha, he := await(h)
			check(he == .None && ha.lanes[0] == 9) or_return
			return .None
		}, hits = 8},
		{app = proc() -> Error {
			a := async(fut_value0)
			b := a
			check((await(a) or_return) == 40) or_return
			_, e := await(b)
			check(e == .Invalid_Future && cancel(b) == .Invalid_Future) or_return
			return check(cancel_and_join(b) == .Invalid_Future)
		}, hits = -1},
		{app = proc() -> Error {
			a := async(fut_until_cancel)
			check(cancel(a) == .None) or_return
			_, e := await(a)
			check(e == .Cancelled) or_return
			b := async(fut_until_cancel)
			check(cancel_and_join(b) == .Cancelled) or_return
			_, be := await(b)
			check(be == .Invalid_Future) or_return
			c := async(fut_value0)
			return check((await(c) or_return) == 40)
		}, hits = -1},
		{app = proc() -> Error {
			f := async(fut_value0)
			r := async(proc(h: Future(int)) -> (int, Error) { return await(h) }, f)
			_, e := await(r)
			check(e == .Invalid_Future) or_return
			return check((await(f) or_return) == 40)
		}, hits = -1},
		{app = proc() -> Error {
			check(finish(Task_Token{runtime = 0}) == .Invalid) or_return
			f := async(fut_value0)
			fin := async(proc(tok: Task_Token) -> Error { return finish(tok) }, f.token)
			res, ferr := await(fin)
			check(ferr == .None && res == .None) or_return
			return check((await(f) or_return) == 40)
		}, options = w2, hits = -1},
		{app = proc() -> Error {
			f := async(fut_value0)
			check(f->status() == .Launch_Failed && f->is_ready() && !f->is_cancelled()) or_return
			check(f->cancel() == .Capacity) or_return
			_, e := await(f)
			check(e == .Capacity) or_return
			g := async(fut_void0)
			check(g->status() == .Launch_Failed && g->is_ready()) or_return
			_, ge := await(g)
			return check(ge == .Capacity)
		}, options = {workers = 1, max_tasks = 2}, hits = -1},
		{app = proc() -> Error {
			check(spawn(fut_void0) == .None) or_return
			check(spawn(fut_void1, 3) == .None) or_return
			return check(spawn(proc() -> Error { sync.atomic_add(&future_hits, 1); return .None }) == .None)
		}, options = w2, hits = 5},
		{app = proc() -> Error {
			return check(spawn(proc(v: int) -> Error {
				sync.atomic_add(&future_hits, v)
				return .Invalid
			}, 4) == .None)
		}, options = w2, want = .Invalid, hits = 4},
		{app = proc() -> Error {
			_ = async(fut_void1, 10)
			return .None
		}, hits = 10},
		{app = proc() -> Error {
			futs: [32]Future(int)
			for i in 0..<len(futs) { futs[i] = async(fut_value1, i) }
			sum := 0
			for i := len(futs) - 1; i >= 0; i -= 1 {
				v := await(futs[i]) or_return
				check(v == i + 2) or_return
				sum += v
			}
			return check(sum == 31*32/2 + 2*32)
		}, options = {workers = 4, max_tasks = 64}, hits = -1},
		{app = proc() -> Error { _ = async(fut_err0); return .None }, want = .IO, hits = -1},
		{app = proc() -> Error { _ = async(fut_err0); _ = async(fut_block_sleep); return .None },
			options = w2, want = .IO, hits = -1, max_dur = 2 * time.Second},
		{app = proc() -> Error { _ = async(fut_block_sleep); _ = async(fut_err0); return .None },
			options = w2, want = .IO, hits = -1, max_dur = 2 * time.Second},
		{app = proc() -> Error {
			av, ae := await(async(fut_partial))
			check(av == 5 && ae == .IO) or_return
			b := async(proc() -> (int, Error) { return 9, .Invalid })
			bv, be := await(b)
			check(bv == 9 && be == .Invalid) or_return
			_, bse := await(b)
			return check(bse == .Invalid_Future)
		}, hits = -1},
		{app = proc() -> Error {
			for i in 0..<8 {
				fn := proc() -> (int, Error) { return 9, .Invalid }
				want := Error.Invalid
				if i % 2 == 1 {
					fn = proc() -> (int, Error) { return 9, .Invalid_Future }
					want = .Invalid_Future
				}
				v, e := await(async(fn))
				check(v == 9 && e == want) or_return
			}
			return .None
		}, options = {workers = 1, max_tasks = 3}, hits = -1},
		{app = proc() -> Error {
			f := async(fut_sleep_value)
			v, e := await_until(f, deadline_after(time.Millisecond))
			check(v == 0 && e == .Deadline) or_return
			v2, e2 := await_until(f, deadline_after(5 * time.Second))
			check(v2 == 42 && e2 == .None) or_return
			_, e3 := await(f)
			return check(e3 == .Invalid_Future)
		}, options = w2, hits = -1},
		{app = proc() -> Error {
			v, e := await_until(async(fut_deadline_payload), deadline_after(5 * time.Second))
			return check(v == 0 && e == .Deadline)
		}, hits = -1},
		{app = proc() -> Error {
			sync.atomic_store(&future_stage, 0)
			f := async(fut_poll_gate)
			for sync.atomic_load(&future_stage) != 1 { yield() }
			check(task_cancel(current_task()) == .None) or_return
			_, te, done := await_until_outcome(f, deadline_after(5 * time.Second))
			check(te == .Cancelled && !done) or_return
			sync.atomic_store(&future_stage, 2)
			x, e := await(f)
			return check(x == 40 && e == .None)
		}, options = w2, hits = -1},
		{app = proc() -> Error {
			f := async(fut_sleep_value)
			enter_blocking() or_return
			_, ae := await(f)
			_, te := await_until(f, 0)
			ce := cancel_and_join(f)
			leave_blocking()
			check(ae == .Invalid && te == .Invalid && ce == .Invalid) or_return
			x, e := await(f)
			return check(x == 42 && e == .None)
		}, options = {workers = 1, spare_workers = 1, max_tasks = 64}, hits = -1},
		{app = proc() -> Error {
			v, e := await_until(async(fut_sleep_value), 0)
			return check(v == 42 && e == .None)
		}, options = w2, hits = -1},
		{app = proc() -> Error {
			calls := 0
			counted := proc(v: ^int) -> int { sync.atomic_add(v, 1); return v^ + 1 }
			f := async(counted, &calls)
			check(f->status() == .Pending || f->is_ready()) or_return
			check((f->await() or_return) == 2 && calls == 1 && f->status() == .Stale) or_return
			_, stale, done := f->try_await()
			check(stale == .Invalid_Future && !done) or_return
			x := async(counted, &calls)->await() or_return
			return check(x * 2 == 6 && calls == 2)
		}, options = w2, hits = -1},
		{app = proc() -> Error {
			v, err, done := async(fut_deadline_payload)->await_until_outcome(deadline_after(5 * time.Second))
			check(v == 0 && err == .Deadline && done) or_return
			g := async(fut_sleep_value)
			_, terr := g->await_timeout(0)
			check(terr == .Deadline && !g->is_ready()) or_return
			v2, e2, d2 := g->await_until_outcome(deadline_after(5 * time.Second))
			check(v2 == 42 && e2 == .None && d2) or_return
			h := async(fut_until_cancel)
			check(h->cancel() == .None) or_return
			_, ce, cd := h->await_until_outcome(deadline_after(5 * time.Second))
			return check(ce == .Cancelled && cd)
		}, options = w2, hits = -1},
		{app = proc() -> Error {
			v0: proc() -> int
			e0: proc() -> (int, Error)
			vd0: proc()
			s0: proc() -> Error
			v1: proc(int) -> int
			e1: proc(int) -> (int, Error)
			vd1: proc(int)
			s1: proc(int) -> Error
			a := async(v0)
			_, ae := a->await()
			check(ae == .Invalid && a->status() == .Launch_Failed && a->is_ready()) or_return
			errs := [6]Error{}
			_, errs[0] = async(e0)->await()
			_, errs[1] = async(vd0)->await()
			_, errs[2] = async(s0)->await()
			_, errs[3] = async(v1, 1)->await()
			_, errs[4] = async(e1, 1)->await()
			_, errs[5] = async(vd1, 1)->await()
			for err in errs { check(err == .Invalid) or_return }
			check(spawn(vd0) == .Invalid && spawn(s0) == .Invalid) or_return
			return check(spawn(vd1, 1) == .Invalid && spawn(s1, 1) == .Invalid)
		}, hits = -1},
		{app = proc() -> Error {
			sync.atomic_store(&future_stage, 0)
			f := async(fut_poll_gate)
			for sync.atomic_load(&future_stage) != 1 { yield() }
			check(f->status() == .Pending && !f->is_ready()) or_return
			check(f->cancel() == .None && f->is_cancelled()) or_return
			sync.atomic_store(&future_stage, 2)
			for !f->is_ready() { yield() }
			check(f->status() == .Ready) or_return
			x, e := f->await()
			check(x == 40 && e == .None && f->status() == .Stale) or_return
			g := async(fut_until_cancel)
			check(g->cancel() == .None) or_return
			for !g->is_ready() { yield() }
			check(g->status() == .Cancelled && g->is_cancelled()) or_return
			_, ge := g->await()
			return check(ge == .Cancelled)
		}, options = w2, hits = -1},
		{app = proc() -> Error {
			d: Dispatcher
			dispatcher_init(&d, 2) or_return
			defer {
				if !d.closed { _ = dispatcher_close(&d, true) }
				if len(d.items) > 0 { _ = dispatcher_destroy(&d) }
			}
			dispatcher_attach(&d) or_return
			future_cb_value, future_cb_err = 0, .None
			f := async(fut_partial)
			cb := proc(value: int, err: Error) {
				future_cb_value = value
				future_cb_err = err
			}
			f->then_on(&d, cb) or_return
			check(f->status() == .Stale) or_return
			ran, perr := dispatcher_pump(&d, 1)
			check(perr == .None && ran == 1 && future_cb_value == 5 && future_cb_err == .IO) or_return
			dispatcher_close(&d) or_return
			return dispatcher_destroy(&d)
		}, hits = -1},
	}
	run_future_cases(t, cases)
}

@(test)
test_future_outside_runtime :: proc(t: ^testing.T) {
	sync.guard(&future_test_mutex)
	_, e := await(async(fut_value0))
	testing.expect_value(t, e, Error.Invalid)
	testing.expect_value(t, spawn(fut_void0), Error.Invalid)
}
