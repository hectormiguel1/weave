package weave

import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
Owned_Callback_Log :: struct {
	calls:  int,
	tag:    int,
	err:    Error,
	length: int,
	sample: [32]byte,
}

@(private = "file")
owned_record_blob :: proc(log: ^Owned_Callback_Log, tag: int, value: Blob, err: Error) {
	log.calls += 1
	log.tag = tag
	log.err = err
	log.length = len(value.bytes)
	copy(log.sample[:], value.bytes)
	blob_release(value)
}

// Plain then_on callbacks take no capture, so the test holds the active log
// pointer under dispatcher_test_mutex.
@(private = "file")
owned_plain_log: ^Owned_Callback_Log

@(private = "file")
owned_plain_cb :: proc(value: Blob, err: Error) {
	owned_record_blob(owned_plain_log, 0, value, err)
}

@(private = "file")
Owned_Cap :: struct {
	log: ^Owned_Callback_Log,
	tag: int,
}

@(private = "file")
owned_cap_cb :: proc(cap: Owned_Cap, value: Blob, err: Error) {
	owned_record_blob(cap.log, cap.tag, value, err)
}

@(private = "file")
Owned_Foreign_Ctx :: struct {
	queue: ^Dispatcher,
	f:     Future(Blob),
	err:   Error,
}

@(private = "file")
owned_foreign_then_on :: proc(ctx: ^Owned_Foreign_Ctx) {
	ctx.err = then_on(ctx.f, ctx.queue, owned_plain_cb)
}

@(private = "file")
Owned_Post_Item :: struct {
	blob:     Blob,
	calls:    int,
	cleanups: int,
}

@(private = "file")
owned_post_cb :: proc(data: rawptr) {
	item := (^Owned_Post_Item)(data)
	item.calls += 1
	blob_release(item.blob)
}

@(private = "file")
owned_post_cleanup :: proc(data: rawptr) {
	item := (^Owned_Post_Item)(data)
	item.cleanups += 1
	blob_release(item.blob)
}

@(private = "file")
Owned_Lease_Tracker :: struct {
	releases: int,
}

@(private = "file")
owned_lease_release :: proc(user: rawptr, _: []byte) {
	tracker := (^Owned_Lease_Tracker)(user)
	sync.atomic_add(&tracker.releases, 1)
}

@(private = "file")
owned_run_locked :: proc(app: proc() -> Error, options: Options) -> Error {
	sync.mutex_lock(&run_lock)
	defer sync.mutex_unlock(&run_lock)
	return run(app, options)
}

@(private = "file")
owned_opts :: proc() -> Options {
	return Options{
		workers          = 1,
		spare_workers    = 1,
		blocking_workers = 1,
		cpu_workers      = 1,
		pool_capacity    = 8,
		max_tasks        = 32,
	}
}

// ---- Plain and captured completions, refusals, delivery exactly once -------

@(private = "file")
owned_completions_app :: proc() -> (outcome: Error) {
	pool, pool_err := buffer_pool(2, 32)
	if pool_err != .None { return pool_err }
	defer {
		// Successful destruction releases the pool itself.
		if cleanup := pool->destroy(); outcome == .None { outcome = cleanup }
	}

	d: Dispatcher
	if err := dispatcher_init_counted(&d, 1); err != .None { return err }
	defer dispatcher_cleanup(&d)
	if err := dispatcher_attach(&d); err != .None { return err }

	log: Owned_Callback_Log
	owned_plain_log = &log
	defer owned_plain_log = nil

	b1, b1_err := pool->acquire()
	if b1_err != .None { return b1_err }
	copy(b1.bytes, "plain-payload")
	f1 := ready_future(b1, .IO)

	// Nil queue and nil callback refuse before consuming f1.
	if then_on(f1, (^Dispatcher)(nil), owned_plain_cb) != .Invalid { return .Invalid }
	if then_on(f1, &d, (proc(Blob, Error))(nil)) != .Invalid { return .Invalid }

	// Full queue refuses both plain and captured admissions and preserves f1.
	if dispatcher_post(&d, dispatcher_test_noop, nil) != .None { return .Invalid }
	if then_on(f1, &d, owned_plain_cb) != .Capacity { return .Invalid }
	cap_refused := Owned_Cap{log = &log, tag = 99}
	if then_on(f1, &d, cap_refused, owned_cap_cb) != .Capacity { return .Invalid }

	// Blocking region refuses without consuming f1.
	if enter_blocking() != .None { return .Invalid }
	blocked_err := then_on(f1, &d, owned_plain_cb)
	leave_blocking()
	if blocked_err != .Invalid { return .Invalid }

	// A different task cannot admit f1.
	other := Owned_Foreign_Ctx{queue = &d, f = f1}
	helper := async(owned_foreign_then_on, &other)
	if _, herr := await(helper); herr != .None || other.err != .Invalid_Future { return .Invalid }

	// Drain the blocker slot and deliver the plain completion with its .IO error once.
	ran, pump_err := dispatcher_pump(&d, 1)
	if pump_err != .None || ran != 1 { return .Invalid }
	if f1->then_on(&d, owned_plain_cb) != .None { return .Invalid }
	if then_on(f1, &d, owned_plain_cb) != .Invalid_Future { return .Invalid }
	ran, pump_err = dispatcher_pump(&d, 4)
	if pump_err != .None || ran != 1 { return .Invalid }
	if log.calls != 1 || log.err != .IO || log.length != 32 || string(log.sample[:13]) != "plain-payload" {
		return .Invalid
	}
	ran, pump_err = dispatcher_pump(&d, 4)
	if pump_err != .None || ran != 0 || log.calls != 1 { return .Invalid }

	// Captured completion (free form): mutating the caller copy does not change delivery.
	b2, b2_err := pool->acquire()
	if b2_err != .None { return b2_err }
	copy(b2.bytes, "captured-free")
	cap_free := Owned_Cap{log = &log, tag = 7}
	if then_on(ready_future(b2), &d, cap_free, owned_cap_cb) != .None { return .Invalid }
	cap_free.tag = 777
	ran, pump_err = dispatcher_pump(&d, 4)
	if pump_err != .None || ran != 1 { return .Invalid }
	if log.calls != 2 || log.tag != 7 || log.err != .None || string(log.sample[:13]) != "captured-free" {
		return .Invalid
	}

	// Captured completion (bound capture()->then_on form).
	b3, b3_err := pool->acquire()
	if b3_err != .None { return b3_err }
	copy(b3.bytes, "captured-bind")
	cap_bound := Owned_Cap{log = &log, tag = 19}
	bound := capture(ready_future(b3), cap_bound)
	cap_bound.tag = 888
	if bound->then_on(&d, owned_cap_cb) != .None { return .Invalid }
	ran, pump_err = dispatcher_pump(&d, 4)
	if pump_err != .None || ran != 1 { return .Invalid }
	if log.calls != 3 || log.tag != 19 || log.err != .None || string(log.sample[:13]) != "captured-bind" {
		return .Invalid
	}

	// Closed queue refuses before consuming the future, so await still receives the Blob.
	if dispatcher_close(&d) != .None { return .Invalid }
	b4, b4_err := pool->acquire()
	if b4_err != .None { return b4_err }
	copy(b4.bytes, "closed-ok")
	f4 := ready_future(b4)
	if then_on(f4, &d, owned_plain_cb) != .Closed { return .Invalid }
	got4, err4 := await(f4)
	if err4 != .None || string(got4.bytes[:9]) != "closed-ok" {
		blob_release(got4)
		return .Invalid
	}
	blob_release(got4)
	if log.calls != 3 { return .Invalid }
	if dispatcher_destroy(&d) != .None { return .Invalid }
	return .None
}

@(test)
owned_consumer_plain_and_captured_completions_and_refusals :: proc(t: ^testing.T) {
	sync.guard(&dispatcher_test_mutex)
	dispatcher_test_stats = {}
	err := owned_run_locked(owned_completions_app, owned_opts())
	testing.expect_value(t, err, Error.None)
	testing.expect(t, dispatcher_test_stats.allocs > 0)
	testing.expect_value(t, dispatcher_test_stats.frees, dispatcher_test_stats.allocs)
}

// ---- Discard exactly once and Promise double-resolve refusal ---------------

@(private = "file")
owned_discard_app :: proc() -> (outcome: Error) {
	pool, pool_err := buffer_pool(2, 16)
	if pool_err != .None { return pool_err }
	defer {
		// Successful destruction releases the pool itself.
		if cleanup := pool->destroy(); outcome == .None { outcome = cleanup }
	}

	d: Dispatcher
	if err := dispatcher_init_counted(&d, 3); err != .None { return err }
	defer dispatcher_cleanup(&d)
	if err := dispatcher_attach(&d); err != .None { return err }

	log: Owned_Callback_Log
	owned_plain_log = &log
	defer owned_plain_log = nil

	// dispatcher_post_owned runs cleanup exactly once and skips the callback on discard.
	post_blob, pb_err := pool->acquire()
	if pb_err != .None { return pb_err }
	post_item := Owned_Post_Item{blob = post_blob}
	if dispatcher_post_owned(&d, owned_post_cb, &post_item, owned_post_cleanup) != .None { return .Invalid }
	if dispatcher_close(&d) != .Busy { return .Invalid }
	if dispatcher_close(&d, true) != .None { return .Invalid }
	if post_item.calls != 0 || post_item.cleanups != 1 { return .Invalid }
	if dispatcher_destroy(&d) != .None { return .Invalid }

	// Discarded then_on completions free their queue header without invoking callbacks.
	// Result values remain caller-owned per Dispatcher's contract.
	if err := dispatcher_init_counted(&d, 2); err != .None { return err }
	if err := dispatcher_attach(&d); err != .None { return err }
	tracker: Owned_Lease_Tracker
	backing: [8]byte
	plain_lease, pl_err := blob_adopt({bytes = backing[:], user = &tracker, release = owned_lease_release})
	if pl_err != .None { return pl_err }
	cap_blob, cb_err := pool->acquire()
	if cb_err != .None {
		blob_release(plain_lease)
		return cb_err
	}
	raw_plain := plain_lease
	raw_cap := cap_blob
	if then_on(ready_future(plain_lease), &d, owned_plain_cb) != .None { return .Invalid }
	if then_on(ready_future(cap_blob), &d, Owned_Cap{log = &log, tag = 5}, owned_cap_cb) != .None { return .Invalid }
	if dispatcher_close(&d) != .Busy { return .Invalid }
	if dispatcher_close(&d, true) != .None { return .Invalid }
	if log.calls != 0 || sync.atomic_load(&tracker.releases) != 0 { return .Invalid }
	if pool->destroy() != .Busy { return .Invalid }
	blob_release(raw_plain)
	blob_release(raw_cap)
	if sync.atomic_load(&tracker.releases) != 1 { return .Invalid }
	if dispatcher_destroy(&d) != .None { return .Invalid }

	// Promise double-resolve refuses and leaves the second Blob with the producer.
	f, p := deferred(Blob)
	first, f_err := pool->acquire()
	if f_err != .None { return f_err }
	second, s_err := pool->acquire()
	if s_err != .None {
		blob_release(first)
		return s_err
	}
	if p->resolve(first) != .None {
		blob_release(first)
		blob_release(second)
		return .Invalid
	}
	if p->resolve(second) != .Closed {
		blob_release(second)
		_, _ = await(f)
		return .Invalid
	}
	if _, cap_err := pool->acquire(); cap_err != .Capacity { return .Invalid }
	if pool->destroy() != .Busy { return .Invalid }
	blob_release(second)
	got, gerr := await(f)
	if gerr != .None || got.state != first.state {
		blob_release(got)
		return .Invalid
	}
	if pool->destroy() != .Busy {
		blob_release(got)
		return .Invalid
	}
	blob_release(got)
	return .None
}

@(test)
owned_consumer_discard_exactly_once :: proc(t: ^testing.T) {
	sync.guard(&dispatcher_test_mutex)
	dispatcher_test_stats = {}
	err := owned_run_locked(owned_discard_app, owned_opts())
	testing.expect_value(t, err, Error.None)
	testing.expect(t, dispatcher_test_stats.allocs > 0)
	testing.expect_value(t, dispatcher_test_stats.frees, dispatcher_test_stats.allocs)
}

// ---- Borrowed input joined after timeout, cancel, and errors ---------------

@(private = "file")
Owned_Write_Probe :: struct {
	using callbacks: Provider_Ops(^Owned_Write_Probe),
	started: int,
	gate:    sync.Sema,
	offset:  i64,
	seen:    [8]byte,
}

@(private = "file")
owned_write_at :: proc(this: ^Owned_Write_Probe, path: string, src: []byte, offset: i64) -> Transfer {
	_ = path
	sync.atomic_store(&this.started, 1)
	sync.sema_wait(&this.gate)
	this.offset = offset
	copy(this.seen[:], src)
	return {n = 3, err = .IO}
}

@(private = "file")
owned_borrowed_app :: proc() -> (outcome: Error) {
	// 1. Timeout then cancel and join with existing Integration_Borrowed_Probe fixture.
	borrowed: Integration_Borrowed_Probe
	busy := async(integration_borrowed_caller, &borrowed)
	if busy.failed { return busy.ready_error }
	if !fs_wait_flag(&borrowed.started) {
		sync.sema_post(&borrowed.gate)
		_ = cancel_and_join(busy)
		return .Deadline
	}
	_, to_err, done := await_until_outcome(busy, deadline_after(15 * time.Millisecond))
	if done || to_err != .Deadline {
		sync.sema_post(&borrowed.gate)
		_ = cancel_and_join(busy)
		return .Invalid
	}
	if cancel(busy) != .None {
		sync.sema_post(&borrowed.gate)
		_ = cancel_and_join(busy)
		return .Invalid
	}
	sync.sema_post(&borrowed.gate)
	val, join_err := await(busy)
	if join_err != .Cancelled || val != 42 || borrowed.bytes[0] != 0x5a { return .Invalid }

	// 2. Borrowed Buffer_Pool slice kept live across timeout and worker .IO error.
	pool, pool_err := buffer_pool(1, 16)
	if pool_err != .None { return pool_err }
	defer {
		// Successful destruction releases the pool itself.
		if cleanup := pool->destroy(); outcome == .None { outcome = cleanup }
	}

	src_blob, sb_err := pool->acquire()
	if sb_err != .None { return sb_err }
	copy(src_blob.bytes[:8], "payload!")
	writer := Owned_Write_Probe{}
	writer.write_file_at = owned_write_at
	fs := provider_fs(&writer)

	wf := async_write_file_at("entry", src_blob.bytes[:8], 2, fs)
	if wf.failed {
		blob_release(src_blob)
		return wf.ready_error
	}
	if !fs_wait_flag(&writer.started) {
		sync.sema_post(&writer.gate)
		_ = cancel_and_join(wf)
		blob_release(src_blob)
		return .Deadline
	}
	_, wto_err, wdone := await_until_outcome(wf, deadline_after(15 * time.Millisecond))
	if wdone || wto_err != .Deadline || pool->destroy() != .Busy {
		sync.sema_post(&writer.gate)
		_ = cancel_and_join(wf)
		blob_release(src_blob)
		return .Invalid
	}
	sync.sema_post(&writer.gate)
	n, werr := await(wf)
	if n != 3 || werr != .IO || writer.offset != 2 || string(writer.seen[:8]) != "payload!" {
		blob_release(src_blob)
		return .Invalid
	}

	// 3. Same borrowed slice with timeout, cancel, and worker .IO error.
	sync.atomic_store(&writer.started, 0)
	writer.seen = {}
	wf2 := async_write_file_at("entry", src_blob.bytes[:8], 4, fs)
	if wf2.failed {
		blob_release(src_blob)
		return wf2.ready_error
	}
	if !fs_wait_flag(&writer.started) {
		sync.sema_post(&writer.gate)
		_ = cancel_and_join(wf2)
		blob_release(src_blob)
		return .Deadline
	}
	_, wto_err2, wdone2 := await_until_outcome(wf2, deadline_after(15 * time.Millisecond))
	if wdone2 || wto_err2 != .Deadline {
		sync.sema_post(&writer.gate)
		_ = cancel_and_join(wf2)
		blob_release(src_blob)
		return .Invalid
	}
	if cancel(wf2) != .None {
		sync.sema_post(&writer.gate)
		_ = cancel_and_join(wf2)
		blob_release(src_blob)
		return .Invalid
	}
	sync.sema_post(&writer.gate)
	n2, werr2 := await(wf2)
	blob_release(src_blob)
	if n2 != 3 || werr2 != .IO || writer.offset != 4 || string(writer.seen[:8]) != "payload!" {
		return .Invalid
	}
	return .None
}

@(test)
owned_consumer_borrowed_input_joined_after_timeout_cancel_and_errors :: proc(t: ^testing.T) {
	err := owned_run_locked(owned_borrowed_app, owned_opts())
	testing.expect_value(t, err, Error.None)
}

// ---- Retained subview after original release and unmount -------------------

@(private = "file")
Owned_Mount_Fixture :: struct {
	using callbacks: Provider_Ops(^Owned_Mount_Fixture),
	mu:           sync.Mutex,
	pool:         ^Buffer_Pool,
	backing:      Blob,
	pins:         int,
	releases:     int,
	closed:       bool,
	gate_enabled: bool,
	started:      int,
	gate:         sync.Sema,
}

@(private = "file")
owned_mount_release :: proc(user: rawptr, _: []byte) {
	this := (^Owned_Mount_Fixture)(user)
	blob_release(this.backing)
	sync.guard(&this.mu)
	this.releases += 1
	this.pins -= 1
}

@(private = "file")
owned_mount_borrow :: proc(this: ^Owned_Mount_Fixture, path: string) -> (Byte_Lease, Error) {
	sync.lock(&this.mu)
	if this.closed {
		sync.unlock(&this.mu)
		return {}, .Closed
	}
	if path == "fail" {
		sync.unlock(&this.mu)
		return {}, .IO
	}
	gated := this.gate_enabled
	sync.unlock(&this.mu)

	if gated {
		sync.atomic_store(&this.started, 1)
		sync.sema_wait(&this.gate)
	}

	sync.guard(&this.mu)
	if this.closed { return {}, .Closed }
	this.pins += 1
	_ = blob_retain(this.backing)
	return {bytes = this.backing.bytes, user = this, release = owned_mount_release}, .None
}

@(private = "file")
owned_mount_open :: proc(src: ^Owned_Mount_Fixture, payload: string) -> Error {
	pool, err := buffer_pool(1, len(payload))
	if err != .None { return err }
	b, berr := pool->acquire()
	if berr != .None {
		_ = pool->destroy()
		return berr
	}
	copy(b.bytes, payload)
	src^ = Owned_Mount_Fixture{pool = pool, backing = b}
	src.borrow = owned_mount_borrow
	return .None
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

@(private = "file")
owned_subview_unmount_app :: proc() -> Error {
	src: Owned_Mount_Fixture
	if err := owned_mount_open(&src, "weave-owned-subview-payload-1234"); err != .None { return err }
	fs := provider_fs(&src)

	// Provider borrow error leaves no pin or leak.
	if _, ferr := load_blob("fail", fs); ferr != .IO { return .Invalid }
	if src.pins != 0 || src.releases != 0 { return .Invalid }

	// Retained subview survives original release and blocks unmount until released.
	orig, err := async_load("entry", fs)->await()
	if err != .None { return err }
	if src.pins != 1 || src.releases != 0 { return .Invalid }

	if _, bad := orig->slice(-1, 1); bad != .Invalid { return .Invalid }
	if _, bad := orig->slice(5, 4); bad != .Invalid { return .Invalid }
	if _, bad := orig->slice(0, len(orig.bytes) + 1); bad != .Invalid { return .Invalid }

	sub, serr := orig->slice(6, 11)
	if serr != .None {
		orig->release()
		return serr
	}
	if owned_mount_unmount(&src) != .Busy { return .Invalid }
	orig->release()
	if owned_mount_unmount(&src) != .Busy { return .Invalid }
	if src.pins != 1 || src.releases != 0 || src.pool->destroy() != .Busy { return .Invalid }
	if _, cap_err := src.pool->acquire(); cap_err != .Capacity { return .Invalid }
	if string(sub.bytes) != "owned" { return .Invalid }

	sub->release()
	if src.pins != 0 || src.releases != 1 { return .Invalid }

	// Gated async_load timeout + cancel: await receives (Blob, .Cancelled) and releases once.
	src.gate_enabled = true
	sync.atomic_store(&src.started, 0)
	lf := async_load("entry", fs)
	if lf.failed { return lf.ready_error }
	if !fs_wait_flag(&src.started) {
		sync.sema_post(&src.gate)
		_ = cancel_and_join(lf)
		return .Deadline
	}
	_, lto_err, ldone := await_until_outcome(lf, deadline_after(15 * time.Millisecond))
	if ldone || lto_err != .Deadline {
		sync.sema_post(&src.gate)
		_ = cancel_and_join(lf)
		return .Invalid
	}
	if cancel(lf) != .None {
		sync.sema_post(&src.gate)
		_ = cancel_and_join(lf)
		return .Invalid
	}
	sync.sema_post(&src.gate)
	cancelled_blob, cerr := await(lf)
	if cerr != .Cancelled || cancelled_blob.state == nil {
		blob_release(cancelled_blob)
		return .Invalid
	}
	if owned_mount_unmount(&src) != .Busy {
		blob_release(cancelled_blob)
		return .Invalid
	}
	blob_release(cancelled_blob)
	if src.pins != 0 || src.releases != 2 { return .Invalid }

	// Clean unmount retires the provider and destroys the backing pool.
	if owned_mount_unmount(&src) != .None { return .Invalid }
	if owned_mount_unmount(&src) != .Closed { return .Invalid }
	if _, after_err := load_blob("entry", fs); after_err != .Closed { return .Invalid }
	if _, after_async_err := async_load("entry", fs)->await(); after_async_err != .Closed { return .Invalid }
	return .None
}

@(test)
owned_consumer_retained_subview_after_original_release_and_unmount :: proc(t: ^testing.T) {
	err := owned_run_locked(owned_subview_unmount_app, owned_opts())
	testing.expect_value(t, err, Error.None)
}
