#+test
package containerfs

import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import w ".."

@(private)
ring_app :: proc(c: ^Container) -> w.Error {
	r: View_Ring
	wakes: int
	expected := "abcd"
	if e := view_ring_init(&r, c, 3, proc(p: rawptr) { sync.atomic_add((^int)(p),1) }, &wakes); e != .None { return e }
	defer view_ring_destroy(&r)
	if unmount(c) != .Busy { return .Invalid }
	loop := w.async(view_ring_run, &r)
	defer w.cancel_and_join(loop)
	deadline := w.deadline_after(10*time.Second)
	for base in 0..<300 {
		for i in 0..<3 {
			offset := i64(i)
			if i == 1 { offset = 1000 }
			ticket, e := view_ring_submit(&r,"asset",offset,2)
			if e != .None || ticket != u64(base*3+i+1) { return .Invalid }
		}
		if _, e := view_ring_submit(&r, "full"); e != .Busy { return .Invalid }
		for i in 0..<3 {
			result, e := view_ring_recv(&r, deadline)
			if e != .None { return e }
			defer release_view(&result.view)
			if result.ticket != u64(base*3+i+1) { return .Invalid }
			if i == 1 {
				if result.err != .Invalid { return .Invalid }
			} else if result.err != .None || string(result.view.bytes) != expected[i:i+2] { return .Invalid }
		}
	}
	// Leave an unread view for destroy to reclaim.
	if _, e := view_ring_submit(&r, "asset"); e != .None { return e }
	view_ring_close(&r)
	if _, e := view_ring_submit(&r, "closed"); e != .Closed { return .Invalid }
	if _, e := loop->await(); e != .None { return e }
	if sync.atomic_load(&wakes) == 0 { return .Invalid }
	return .None
}

@(test)
ring_wrap_backpressure_and_drain :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(fx)
	src := transmute([]byte)string("abcdefgh")
	compressed := encode_fixture(.Zlib, src)
	defer delete(compressed)
	testing.expect(t, os.write_entire_file(fx.path,compressed[:]) == nil)
	for workers in ([2]int{1,4}) {
		c: Container
		opts := Mount_Options{compression = {{"asset", .Zlib,8}}}
		testing.expect_value(t, mount(&c, fx.path, {{"asset", 0, i64(len(compressed))}}, opts), w.Error.None)
		testing.expect_value(t, w.run_with_data(ring_app,&c,w.Options{workers = workers,blocking_workers = 1}), w.Error.None)
		testing.expect_value(t, unmount(&c), w.Error.None)
	}
}

@(private)
ring_cancel_app :: proc(c: ^Container) -> w.Error {
	r: View_Ring
	if err := view_ring_init(&r,c,1); err != .None { return err }
	defer view_ring_destroy(&r)
	loop := w.async(view_ring_run,&r)
	defer w.cancel_and_join(loop)
	if _, err := view_ring_recv(&r, w.deadline_after(time.Millisecond)); err != .Deadline { return .Invalid }
	if _, err := view_ring_submit(&r,"a"); err != .None { return err }
	item, err := view_ring_recv(&r, w.deadline_after(time.Second))
	if err != .None { return err }
	defer release_view(&item.view)
	if item.err != .None || raw_data(item.view.bytes) != raw_data(c.backing) { return .Invalid }
	if view_ring_destroy(&r) != .Busy { return .Invalid }
	if w.cancel_and_join(loop) != .Cancelled { return .Invalid }
	if _, pe := view_ring_poll(&r); pe != .Closed { return .Invalid }
	return .None
}

@(test)
ring_deadline_retry_and_idle_cancellation :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 64)
	if !ok { return }
	defer fixture_remove(fx)
	c: Container
	testing.expect_value(t, mount(&c,fx.path,{{"a",0,64}}), w.Error.None)
	testing.expect_value(t, w.run_with_data(ring_cancel_app,&c,w.Options{workers = 1}), w.Error.None)
	testing.expect_value(t, unmount(&c), w.Error.None)
}

@(private)
Ring_Host :: struct {
	ring: View_Ring,
	event: sync.Sema,
	err: w.Error,
}

@(private)
ring_host_runner :: proc(data: rawptr) {
	host := (^Ring_Host)(data)
	host.err = w.run_with_data(proc(q: ^View_Ring) -> w.Error {
		_, err := view_ring_run(q)
		return err
	}, &host.ring, w.Options{workers = 1})
}

@(private)
host_exchange :: proc(host: ^Ring_Host, c: ^Container) -> w.Error {
	defer view_ring_close(&host.ring)
	// Only the host submits and polls. The runtime signals this thread from
	// a scheduler worker. Repeat over a non-power-of-two capacity.
	for round in 0..<100 {
		for i in 0..<7 {
			_, e := view_ring_submit(&host.ring, "asset", i64(i), 1)
			if e != .None { return e }
		}
		for i in 0..<7 {
			for {
				result, err := view_ring_poll(&host.ring)
				if err == .Busy {
					if !sync.sema_wait_with_timeout(&host.event, 5*time.Second) { return .Deadline }
					continue
				}
				if err != .None { return err }
				defer release_view(&result.view)
				if result.ticket != u64(round*7+i+1) || result.err != .None ||
				   raw_data(result.view.bytes) != &c.backing[i] { return .Invalid }
				break
			}
		}
	}
	return .None
}

@(test)
ring_host_thread_submits_and_polls :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 64)
	if !ok { return }
	defer fixture_remove(fx)
	c: Container
	testing.expect_value(t, mount(&c, fx.path, {{"asset", 0, 64}}), w.Error.None)
	host: Ring_Host
	wake := proc(p: rawptr) { sync.sema_post((^sync.Sema)(p)) }
	testing.expect_value(t, view_ring_init(&host.ring, &c, 7, wake, &host.event), w.Error.None)
	runner := thread.create_and_start_with_data(&host, ring_host_runner)
	err := host_exchange(&host, &c)
	thread.join(runner)
	thread.destroy(runner)
	testing.expect_value(t, err, w.Error.None)
	testing.expect_value(t, host.err, w.Error.None)
	testing.expect_value(t, view_ring_destroy(&host.ring), w.Error.None)
	testing.expect_value(t, unmount(&c), w.Error.None)
}
