package weave

import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
Owned_Callback_Log :: struct {
	calls, tag, length: int,
	err:                Error,
	sample:             [32]byte,
}

@(private = "file")
owned_plain_log: ^Owned_Callback_Log

@(private = "file")
owned_record_blob :: proc(log: ^Owned_Callback_Log, tag: int, value: Blob, err: Error) {
	log.calls += 1
	log.tag = tag
	log.err = err
	log.length = len(value.bytes)
	copy(log.sample[:], value.bytes)
	blob_release(value)
}

@(private = "file")
owned_plain_cb :: proc(value: Blob, err: Error) { owned_record_blob(owned_plain_log, 0, value, err) }

@(private = "file")
Owned_Cap :: struct { log: ^Owned_Callback_Log, tag: int }

@(private = "file")
owned_cap_cb :: proc(cap: Owned_Cap, value: Blob, err: Error) { owned_record_blob(cap.log, cap.tag, value, err) }

@(private = "file")
owned_opts :: proc() -> Options {
	return {workers = 1, spare_workers = 1, blocking_workers = 1, cpu_workers = 1, pool_capacity = 8, max_tasks = 32}
}

@(private = "file")
owned_wait_timeout :: proc(f: Future($T), started: ^int, gate: ^sync.Sema, do_cancel: bool) -> (val: T, err: Error) {
	if f.failed {
		sync.sema_post(gate)
		return {}, f.ready_error
	}
	if !wait_flag(started) {
		sync.sema_post(gate)
		_ = cancel_and_join(f)
		return {}, .Deadline
	}
	_, to_err, done := await_until_outcome(f, deadline_after(15 * time.Millisecond))
	if done || to_err != .Deadline {
		sync.sema_post(gate)
		_ = cancel_and_join(f)
		return {}, .Invalid
	}
	if do_cancel && cancel(f) != .None {
		sync.sema_post(gate)
		_ = cancel_and_join(f)
		return {}, .Invalid
	}
	return {}, .None
}

@(private = "file")
owned_pool_blob :: proc(pool: ^Buffer_Pool, text: string) -> (b: Blob, err: Error) {
	b = pool->acquire() or_return
	copy(b.bytes, text)
	return b, .None
}

@(test)
owned_consumer_plain_and_captured_completions_and_refusals :: proc(t: ^testing.T) {
	sync.guard(&dispatcher_test_mutex)
	dispatcher_test_stats = {}
	err := run_serialised(proc() -> (outcome: Error) {
		pool := buffer_pool(2, 32) or_return
		defer if cleanup := pool->destroy(); outcome == .None { outcome = cleanup }
		d: Dispatcher
		dispatcher_init_counted(&d, 1) or_return
		defer dispatcher_cleanup(&d)
		dispatcher_attach(&d) or_return

		log: Owned_Callback_Log
		owned_plain_log = &log
		defer owned_plain_log = nil

		b1 := owned_pool_blob(pool, "plain-payload") or_return
		f1 := ready_future(b1, .IO)
		check(then_on(f1, nil, owned_plain_cb) == .Invalid) or_return
		check(then_on(f1, &d, (proc(Blob, Error))(nil)) == .Invalid) or_return
		check(dispatcher_post(&d, dispatcher_test_noop, nil) == .None) or_return
		check(then_on(f1, &d, owned_plain_cb) == .Capacity) or_return
		check(then_on(f1, &d, Owned_Cap{&log, 99}, owned_cap_cb) == .Capacity) or_return

		enter_blocking() or_return
		blocked_err := then_on(f1, &d, owned_plain_cb)
		leave_blocking()
		check(blocked_err == .Invalid) or_return

		Foreign :: struct { queue: ^Dispatcher, f: Future(Blob), err: Error }
		other := Foreign{queue = &d, f = f1}
		_, herr := await(async(proc(ctx: ^Foreign) { ctx.err = then_on(ctx.f, ctx.queue, owned_plain_cb) }, &other))
		check(herr == .None && other.err == .Invalid_Future) or_return

		ran, perr := dispatcher_pump(&d, 1)
		check(perr == .None && ran == 1) or_return
		check(f1->then_on(&d, owned_plain_cb) == .None) or_return
		check(then_on(f1, &d, owned_plain_cb) == .Invalid_Future) or_return
		ran, perr = dispatcher_pump(&d, 4)
		check(perr == .None && ran == 1 && log.calls == 1 && log.err == .IO &&
			log.length == 32 && string(log.sample[:13]) == "plain-payload") or_return
		ran, perr = dispatcher_pump(&d, 4)
		check(perr == .None && ran == 0 && log.calls == 1) or_return

		// Captured completions (free and bound forms) keep the value at capture time.
		b2 := owned_pool_blob(pool, "captured-free") or_return
		cap_free := Owned_Cap{&log, 7}
		check(then_on(ready_future(b2), &d, cap_free, owned_cap_cb) == .None) or_return
		cap_free.tag = 777
		ran, perr = dispatcher_pump(&d, 4)
		check(perr == .None && ran == 1 && log.calls == 2 && log.tag == 7 &&
			log.err == .None && string(log.sample[:13]) == "captured-free") or_return

		b3 := owned_pool_blob(pool, "captured-bind") or_return
		cap_bound := Owned_Cap{&log, 19}
		bound := capture(ready_future(b3), cap_bound)
		cap_bound.tag = 888
		check(bound->then_on(&d, owned_cap_cb) == .None) or_return
		ran, perr = dispatcher_pump(&d, 4)
		check(perr == .None && ran == 1 && log.calls == 3 && log.tag == 19 &&
			log.err == .None && string(log.sample[:13]) == "captured-bind") or_return

		// Closed queue refuses before consuming the future, so await still receives the Blob.
		check(dispatcher_close(&d) == .None) or_return
		b4 := owned_pool_blob(pool, "closed-ok") or_return
		f4 := ready_future(b4)
		check(then_on(f4, &d, owned_plain_cb) == .Closed) or_return
		got4, err4 := await(f4)
		blob_release(got4)
		check(err4 == .None && string(got4.bytes[:9]) == "closed-ok" && log.calls == 3) or_return
		return dispatcher_destroy(&d)
	}, owned_opts())
	testing.expect_value(t, err, Error.None)
	testing.expect(t, dispatcher_test_stats.allocs > 0)
	testing.expect_value(t, dispatcher_test_stats.frees, dispatcher_test_stats.allocs)
}

@(test)
owned_consumer_discard_exactly_once :: proc(t: ^testing.T) {
	sync.guard(&dispatcher_test_mutex)
	dispatcher_test_stats = {}
	err := run_serialised(proc() -> (outcome: Error) {
		pool := buffer_pool(2, 16) or_return
		defer if cleanup := pool->destroy(); outcome == .None { outcome = cleanup }
		d: Dispatcher
		dispatcher_init_counted(&d, 3) or_return
		defer dispatcher_cleanup(&d)
		dispatcher_attach(&d) or_return

		log: Owned_Callback_Log
		owned_plain_log = &log
		defer owned_plain_log = nil

		// dispatcher_post_owned runs cleanup once and skips the callback on discard.
		Post_Item :: struct { blob: Blob, calls, cleanups: int }
		post_blob := pool->acquire() or_return
		item := Post_Item{blob = post_blob}
		post_cb := proc(data: rawptr) { it := (^Post_Item)(data); it.calls += 1; blob_release(it.blob) }
		post_cl := proc(data: rawptr) { it := (^Post_Item)(data); it.cleanups += 1; blob_release(it.blob) }
		check(dispatcher_post_owned(&d, post_cb, &item, post_cl) == .None) or_return
		check(dispatcher_close(&d) == .Busy && dispatcher_close(&d, true) == .None) or_return
		check(item.calls == 0 && item.cleanups == 1) or_return
		check(dispatcher_destroy(&d) == .None) or_return

		// Discarded then_on completions free their queue header without running callbacks.
		dispatcher_init_counted(&d, 2) or_return
		dispatcher_attach(&d) or_return
		releases := 0
		backing: [8]byte
		plain_lease := blob_adopt({
			bytes   = backing[:],
			user    = &releases,
			release = proc(u: rawptr, _: []byte) { sync.atomic_add((^int)(u), 1) },
		}) or_return
		cap_blob, cb_err := pool->acquire()
		if cb_err != .None { blob_release(plain_lease); return cb_err }
		raw_plain, raw_cap := plain_lease, cap_blob
		check(then_on(ready_future(plain_lease), &d, owned_plain_cb) == .None) or_return
		check(then_on(ready_future(cap_blob), &d, Owned_Cap{&log, 5}, owned_cap_cb) == .None) or_return
		check(dispatcher_close(&d) == .Busy && dispatcher_close(&d, true) == .None) or_return
		check(log.calls == 0 && sync.atomic_load(&releases) == 0 && pool->destroy() == .Busy) or_return
		blob_release(raw_plain)
		blob_release(raw_cap)
		check(sync.atomic_load(&releases) == 1 && dispatcher_destroy(&d) == .None) or_return

		// Promise double-resolve refuses and leaves the second Blob with the producer.
		f, p := deferred(Blob)
		first := pool->acquire() or_return
		second, s_err := pool->acquire()
		if s_err != .None { blob_release(first); return s_err }
		if p->resolve(first) != .None { blob_release(first); blob_release(second); return .Invalid }
		if p->resolve(second) != .Closed { blob_release(second); _, _ = await(f); return .Invalid }
		_, cap_err := pool->acquire()
		check(cap_err == .Capacity && pool->destroy() == .Busy) or_return
		blob_release(second)
		got, gerr := await(f)
		defer blob_release(got)
		return check(gerr == .None && got.state == first.state && pool->destroy() == .Busy)
	}, owned_opts())
	testing.expect_value(t, err, Error.None)
	testing.expect(t, dispatcher_test_stats.allocs > 0)
	testing.expect_value(t, dispatcher_test_stats.frees, dispatcher_test_stats.allocs)
}

@(private = "file")
Owned_Write_Probe :: struct {
	using callbacks: Provider_Ops(^Owned_Write_Probe),
	started:         int,
	gate:            sync.Sema,
	offset:          i64,
	seen:            [8]byte,
}

@(test)
owned_consumer_borrowed_input_joined_after_timeout_cancel_and_errors :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> (outcome: Error) {
		borrowed: Integration_Borrowed_Probe
		busy := async(integration_borrowed_caller, &borrowed)
		_, werr := owned_wait_timeout(busy, &borrowed.started, &borrowed.gate, true)
		if werr != .None { return werr }
		sync.sema_post(&borrowed.gate)
		val, join_err := await(busy)
		check(join_err == .Cancelled && val == 42 && borrowed.bytes[0] == 0x5a) or_return

		pool := buffer_pool(1, 16) or_return
		defer if cleanup := pool->destroy(); outcome == .None { outcome = cleanup }
		src_blob := owned_pool_blob(pool, "payload!") or_return
		defer blob_release(src_blob)
		writer := Owned_Write_Probe{}
		writer.write_file_at = proc(this: ^Owned_Write_Probe, _: string, src: []byte, offset: i64) -> Transfer {
			sync.atomic_store(&this.started, 1)
			sync.sema_wait(&this.gate)
			this.offset = offset
			copy(this.seen[:], src)
			return {n = 3, err = .IO}
		}
		fs := provider_fs(&writer)

		for do_cancel, i in ([2]bool{false, true}) {
			off := i64(2 + i * 2)
			sync.atomic_store(&writer.started, 0)
			writer.seen = {}
			wf := async_write_file_at("entry", src_blob.bytes[:8], off, fs)
			_, ferr := owned_wait_timeout(wf, &writer.started, &writer.gate, do_cancel)
			if ferr != .None { return ferr }
			if !do_cancel && pool->destroy() != .Busy {
				sync.sema_post(&writer.gate)
				_ = cancel_and_join(wf)
				return .Invalid
			}
			sync.sema_post(&writer.gate)
			n, res_err := await(wf)
			check(n == 3 && res_err == .IO && writer.offset == off && string(writer.seen[:8]) == "payload!") or_return
		}
		return .None
	}, owned_opts())
	testing.expect_value(t, err, Error.None)
}

@(private = "file")
Owned_Mount_Fixture :: struct {
	using callbacks: Provider_Ops(^Owned_Mount_Fixture),
	mu:              sync.Mutex,
	pool:            ^Buffer_Pool,
	backing:         Blob,
	pins, releases:  int,
	closed:          bool,
	gate_enabled:    bool,
	started:         int,
	gate:            sync.Sema,
}

@(private = "file")
owned_mount_unmount :: proc(src: ^Owned_Mount_Fixture) -> Error {
	sync.guard(&src.mu)
	if src.closed { return .Closed }
	if src.pins != 0 { return .Busy }
	src.closed = true
	blob_release(src.backing)
	src.backing = {}
	err := src.pool->destroy()
	src.pool = nil
	return err
}

@(test)
owned_consumer_retained_subview_after_original_release_and_unmount :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		pool := buffer_pool(1, len("weave-owned-subview-payload-1234")) or_return
		b, berr := owned_pool_blob(pool, "weave-owned-subview-payload-1234")
		if berr != .None { _ = pool->destroy(); return berr }
		src := Owned_Mount_Fixture{pool = pool, backing = b}
		src.borrow = proc(this: ^Owned_Mount_Fixture, path: string) -> (Byte_Lease, Error) {
			sync.lock(&this.mu)
			if this.closed { sync.unlock(&this.mu); return {}, .Closed }
			if path == "fail" { sync.unlock(&this.mu); return {}, .IO }
			gated := this.gate_enabled
			sync.unlock(&this.mu)
			if gated { sync.atomic_store(&this.started, 1); sync.sema_wait(&this.gate) }
			sync.guard(&this.mu)
			if this.closed { return {}, .Closed }
			this.pins += 1
			_ = blob_retain(this.backing)
			return {
				bytes   = this.backing.bytes,
				user    = this,
				release = proc(u: rawptr, _: []byte) {
					m := (^Owned_Mount_Fixture)(u)
					blob_release(m.backing)
					sync.guard(&m.mu)
					m.releases += 1
					m.pins -= 1
				},
			}, .None
		}
		fs := provider_fs(&src)
		_, ferr := load_blob("fail", fs)
		check(ferr == .IO && src.pins == 0 && src.releases == 0) or_return

		orig := async_load("entry", fs)->await() or_return
		check(src.pins == 1 && src.releases == 0) or_return
		_, e1 := orig->slice(-1, 1)
		_, e2 := orig->slice(5, 4)
		_, e3 := orig->slice(0, len(orig.bytes) + 1)
		check(e1 == .Invalid && e2 == .Invalid && e3 == .Invalid) or_return

		sub, serr := orig->slice(6, 11)
		if serr != .None { orig->release(); return serr }
		check(owned_mount_unmount(&src) == .Busy) or_return
		orig->release()
		_, cap_err := src.pool->acquire()
		check(owned_mount_unmount(&src) == .Busy && src.pins == 1 && src.releases == 0 &&
			src.pool->destroy() == .Busy && cap_err == .Capacity && string(sub.bytes) == "owned") or_return
		sub->release()
		check(src.pins == 0 && src.releases == 1) or_return

		src.gate_enabled = true
		sync.atomic_store(&src.started, 0)
		lf := async_load("entry", fs)
		_, lerr := owned_wait_timeout(lf, &src.started, &src.gate, true)
		if lerr != .None { return lerr }
		sync.sema_post(&src.gate)
		cb, cerr := await(lf)
		if cerr != .Cancelled || cb.state == nil || owned_mount_unmount(&src) != .Busy {
			blob_release(cb)
			return .Invalid
		}
		blob_release(cb)
		check(src.pins == 0 && src.releases == 2) or_return
		check(owned_mount_unmount(&src) == .None && owned_mount_unmount(&src) == .Closed) or_return
		_, after1 := load_blob("entry", fs)
		_, after2 := async_load("entry", fs)->await()
		return check(after1 == .Closed && after2 == .Closed)
	}, owned_opts())
	testing.expect_value(t, err, Error.None)
}
