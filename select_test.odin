package weave

import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
Select_Ctx :: struct { c: ^Chan(int), n, base: int }

@(private = "file")
select_producer :: proc(ctx: ^Select_Ctx) -> (int, Error) {
	for i in 0..<ctx.n {
		if err := chan_send(ctx.c, ctx.base + i); err != .None { return i, err }
	}
	return ctx.n, .None
}

@(private = "file")
select_close_all :: proc(c: ^Chan(int)) {
	_ = close_channel(c)
	_ = chan_destroy(c)
}

// Shared with sync_test.odin.
dl_idle :: proc(c: ^Chan($T)) -> bool {
	if !sync.mutex_try_lock(&c.mutex) { return false }
	defer sync.mutex_unlock(&c.mutex)
	return c.senders.first == nil && c.receivers.first == nil
}

@(test)
select_channel_matrix :: proc(t: ^testing.T) {
	Case :: struct { app: proc() -> Error, max_w: int, max_tasks: int }
	cases := []Case{
		// Unbuffered rendezvous.
		{max_w = 2, app = proc() -> Error {
			c := chan_make(int, 0) or_return
			defer select_close_all(&c)
			ctx := Select_Ctx{c = &c, n = 200}
			f := async(select_producer, &ctx)
			for i in 0..<200 {
				v := chan_recv(&c) or_return
				check(v == i) or_return
			}
			return check((await(f) or_return) == 200)
		}},
		// Ready channel among two.
		{max_w = 2, app = proc() -> Error {
			a := chan_make(int, 0) or_return
			b := chan_make(int, 0) or_return
			defer select_close_all(&a)
			defer select_close_all(&b)
			ctx := Select_Ctx{c = &b, n = 1, base = 40}
			f := async(select_producer, &ctx)
			cases := [2]Select_Case(int){{chan = &a, op = .Recv}, {chan = &b, op = .Recv}}
			idx, v, err := chan_select(cases[:])
			check(err == .None && idx == 1 && v == 40) or_return
			_, perr := await(f)
			return perr
		}},
		// Duplicate cases deliver each value once.
		{max_w = 2, app = proc() -> Error {
			c := chan_make(int, 0) or_return
			defer select_close_all(&c)
			ctx := Select_Ctx{c = &c, n = 100}
			f := async(select_producer, &ctx)
			cases := [2]Select_Case(int){{chan = &c, op = .Recv}, {chan = &c, op = .Recv}}
			seen: [100]int
			for _ in 0..<100 {
				idx, v, err := chan_select(cases[:])
				check(err == .None && (idx == 0 || idx == 1) && v >= 0 && v < 100) or_return
				seen[v] += 1
			}
			_, perr := await(f)
			if perr != .None { return perr }
			for count in seen { check(count == 1) or_return }
			return .None
		}},
		// Cancel blocked self-pair leaves no registration.
		{max_w = 2, app = proc() -> Error {
			c := chan_make(int, 0) or_return
			defer select_close_all(&c)
			ctx := Select_Ctx{c = &c}
			for step in 0..<24 {
				f := async(proc(ctx: ^Select_Ctx) -> (int, Error) {
					cases := [2]Select_Case(int){{chan = ctx.c, op = .Send, value = 7}, {chan = ctx.c, op = .Recv}}
					idx, _, err := chan_select(cases[:])
					return idx, err
				}, &ctx)
				sleep(time.Duration(step) * 15 * time.Microsecond) or_return
				cancel(f) or_return
				_, err := await(f)
				check(err == .Cancelled && dl_idle(&c)) or_return
			}
			return .None
		}},
		// Close wakes blocked select with .Closed and winning case index.
		{max_w = 2, app = proc() -> Error {
			c := chan_make(int, 0) or_return
			defer select_close_all(&c)
			ctx := Select_Ctx{c = &c}
			f := async(proc(ctx: ^Select_Ctx) -> (int, Error) {
				cases := [1]Select_Case(int){{chan = ctx.c, op = .Recv}}
				idx, _, err := chan_select(cases[:])
				return idx, err
			}, &ctx)
			sleep(5 * time.Millisecond) or_return
			close_channel(&c) or_return
			idx, err := await(f)
			return check(err == .Closed && idx == 0)
		}},
		// Buffered FIFO order.
		{max_w = 2, app = proc() -> Error {
			c := chan_make(int, 3) or_return
			defer select_close_all(&c)
			ctx := Select_Ctx{c = &c, n = 100}
			f := async(select_producer, &ctx)
			cases := [1]Select_Case(int){{chan = &c, op = .Recv}}
			for i in 0..<100 {
				idx, v, rerr := chan_select(cases[:])
				check(rerr == .None && idx == 0 && v == i) or_return
			}
			_, perr := await(f)
			return perr
		}},
		// Multi-producer stress across unbuffered and buffered channels.
		{max_w = 4, max_tasks = 64, app = proc() -> Error {
			PER :: 150
			PRODUCERS :: 3
			unb := chan_make(int, 0) or_return
			buf := chan_make(int, 4) or_return
			defer select_close_all(&unb)
			defer select_close_all(&buf)
			ctxs: [PRODUCERS]Select_Ctx
			futs: [PRODUCERS]Future(int)
			for p in 0..<PRODUCERS {
				ctxs[p] = {c = &unb if p % 2 == 0 else &buf, n = PER, base = p * 1000}
				futs[p] = async(select_producer, &ctxs[p])
			}
			cases := [2]Select_Case(int){{chan = &unb, op = .Recv}, {chan = &buf, op = .Recv}}
			sum := 0
			for _ in 0..<PRODUCERS * PER {
				idx, v, err := chan_select(cases[:])
				check(err == .None && (idx == 0 || idx == 1)) or_return
				sum += v
			}
			for p in 0..<PRODUCERS { _ = await(futs[p]) or_return }
			want := 0
			for p in 0..<PRODUCERS {
				for i in 0..<PER { want += p * 1000 + i }
			}
			return check(sum == want)
		}},
	}
	for c in cases {
		max_tasks := c.max_tasks if c.max_tasks > 0 else 16
		for workers in 1..=c.max_w {
			testing.expect_value(t, run(c.app, Options{workers = workers, max_tasks = max_tasks}), Error.None)
		}
	}
}

@(test)
select_default_closed_and_invalid_outside_run :: proc(t: ^testing.T) {
	c, _ := chan_make(int, 0)
	defer select_close_all(&c)
	idx, _, err := chan_select([]Select_Case(int){{chan = &c, op = .Recv}}, true)
	testing.expect(t, idx == -1 && err == .None)
	b, _ := chan_make(int, 1)
	defer select_close_all(&b)
	testing.expect_value(t, chan_try_send(&b, 5), Error.None)
	bidx, val, rerr := chan_select([]Select_Case(int){{chan = &b, op = .Recv}}, true)
	testing.expect(t, bidx == 0 && val == 5 && rerr == .None)
	testing.expect_value(t, close_channel(&c), Error.None)
	idx, _, err = chan_select([]Select_Case(int){{chan = &c, op = .Send, value = 1}})
	testing.expect(t, idx == 0 && err == .Closed)

	empty: []Select_Case(int)
	idx, _, err = chan_select(empty)
	testing.expect(t, idx == -1 && err == .Invalid)
	idx, _, err = chan_select([]Select_Case(int){{chan = nil, op = .Recv}}, true)
	testing.expect(t, idx == -1 && err == .Invalid)
}

@(test)
deadline_breaks_mutual_wait_cycle :: proc(t: ^testing.T) {
	app := proc() -> Error {
		Cycle :: struct { ch: ^Chan(int), send: bool, deadline: i64 }
		task := proc(p: ^Cycle) -> (int, Error) {
			if p.send { return 0, chan_send_deadline(p.ch, 1, p.deadline) }
			_, err := chan_recv_deadline(p.ch, p.deadline)
			return 0, err
		}
		for send in ([2]bool{false, true}) {
			a := chan_make(int, 0) or_return
			b := chan_make(int, 0) or_return
			defer select_close_all(&a)
			defer select_close_all(&b)
			dl := deadline_after(3 * time.Millisecond)
			left, right := Cycle{&a, send, dl}, Cycle{&b, send, dl}
			fl, fr := async(task, &left), async(task, &right)
			_, le := await(fl)
			_, re := await(fr)
			check(le == .Deadline && re == .Deadline && dl_idle(&a) && dl_idle(&b)) or_return
		}
		return .None
	}
	testing.expect_value(t, run(app, Options{workers = 2, max_tasks = 16}), Error.None)
}
