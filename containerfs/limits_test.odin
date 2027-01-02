#+test
package containerfs

import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import w ".."

@(test)
ratio_and_normalized_index :: proc(t: ^testing.T) {
	f, ok := fixture_make(t, 16)
	if !ok { return }
	defer fixture_remove(f)
	c: Container
	entries := []Entry{{"Dir/File", 0, 3}}
	opts := Mount_Options{paths = .Archive, compression = {{"DIR\\FILE", .Zlib, 3*MAX_RATIO+1}}}
	testing.expect_value(t, mount(&c, f.path, entries, opts), w.Error.Invalid)
	opts.compression[0].decoded_size = 3*MAX_RATIO
	opts.max_ratio = 2
	testing.expect_value(t, mount(&c, f.path, entries, opts), w.Error.Invalid)
	opts.max_ratio = MAX_RATIO
	testing.expect_value(t, mount(&c, f.path, entries, opts), w.Error.None)
	testing.expect_value(t, unmount(&c), w.Error.None)
	d: Container
	testing.expect_value(t, mount(&d, f.path, {{"A/B",0,2},{"//a\\b",2,1}}, {paths = .Archive}), w.Error.Invalid)
	testing.expect_value(t, mount(&d, f.path, entries), w.Error.None)
	_, e := try_view(&d, "DIR/FILE")
	testing.expect_value(t, e, w.Error.Invalid)
	testing.expect_value(t, unmount(&d), w.Error.None)
}

@(test)
shared_budget_eviction_and_retirement :: proc(t: ^testing.T) {
	f, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(f)
	z := encode_fixture(.Zlib, transmute([]byte)string("test"))
	defer delete(z)
	testing.expect(t, os.write_entire_file(f.path,z[:]) == nil)
	b := Cache_Budget{limit = 8}
	opts := Mount_Options{budget = &b, compression = {{"data", .Zlib, 4}}}
	cs: [3]Container
	for &c in cs {
		testing.expect_value(t, mount(&c, f.path, {{"data",0,i64(len(z))}}, opts), w.Error.None)
	}
	buf: [4]byte
	for i in 0..<2 {
		testing.expect_value(t, read_at(&cs[i],"data",buf[:],0).err, w.Error.None)
	}
	testing.expect_value(t, cache_usage(&b), 8)
	a, ea := try_view(&cs[0],"data")
	bb, eb := try_view(&cs[1],"data")
	testing.expect_value(t, ea, w.Error.None)
	testing.expect_value(t, eb, w.Error.None)
	testing.expect_value(t, read_at(&cs[2],"data",buf[:],0).err, w.Error.Capacity)
	release_view(&bb)
	testing.expect_value(t, read_at(&cs[2],"data",buf[:],0).err, w.Error.None)
	testing.expect_value(t, string(a.bytes), "test")
	_, evicted := try_view(&cs[1],"data")
	testing.expect_value(t, evicted, w.Error.Busy)
	release_view(&a)
	for &c in cs { testing.expect_value(t, unmount(&c), w.Error.None) }
	testing.expect_value(t, cache_usage(&b), 0)
	testing.expect(t, b.hand == nil && b.count == 0)
}

// Hold one slot in the decoding state. A serial suffix worker cannot
// populate the second slot until the simulated first decoder is released.
@(private)
parallel_ring_app :: proc(c: ^Container) -> w.Error {
	r: View_Ring
	if err := view_ring_init(&r, c, 5, options = {order = .Ready_First, parallelism = 2}); err != .None { return err }
	defer view_ring_destroy(&r)
	for name in ([5]string{"cold","warm","cold","other","warm"}) {
		if _, e := view_ring_submit(&r,name); e != .None { return e }
	}
	view_ring_close(&r)
	held := &c.cache.slots[0]
	sync.atomic_store(&held.refs, -1)
	release := proc(cache: ^Decode_Cache) {
		sync.lock(&cache.budget.mu)
		sync.atomic_store(&cache.slots[0].refs, 0)
		sync.cond_broadcast(&cache.ready)
		sync.unlock(&cache.budget.mu)
	}
	loop := w.async(view_ring_run, &r)
	defer w.cancel_and_join(loop)
	pending := true
	defer if pending { release(&c.cache) }
	deadline := w.deadline_after(5*time.Second)
	for ticket in ([2]u64{2,5}) {
		item, err := view_ring_recv(&r, deadline)
		if err != .None { return err }
		defer release_view(&item.view)
		if item.err != .None || item.ticket != ticket { return .Invalid }
	}
	start := time.tick_now()
	for sync.atomic_load(&c.cache.slots[1].refs) < 1 {
		if time.tick_diff(start, time.tick_now()) > 5*time.Second { return .Deadline }
		w.yield()
	}
	release(&c.cache)
	pending = false
	seen: int
	for _ in 0..<3 {
		item, err := view_ring_recv(&r, deadline)
		if err != .None { return err }
		defer release_view(&item.view)
		if item.err != .None || string(item.view.bytes) != "test" { return .Invalid }
		seen |= 1 << item.ticket
	}
	if seen != (1<<1 | 1<<3 | 1<<4) { return .Invalid }
	_, err := w.await(loop)
	return err
}

@(test)
parallel_cold_and_ready_first :: proc(t: ^testing.T) {
	f, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(f)
	z := encode_fixture(.Zlib, transmute([]byte)string("test"))
	defer delete(z)
	testing.expect(t, os.write_entire_file(f.path,z[:]) == nil)
	c: Container
	n := i64(len(z))
	opts := Mount_Options{compression = {{"cold",.Zlib,4},{"other",.Zlib,4}}}
	testing.expect_value(t, mount(&c,f.path,{{"cold",0,n},{"other",0,n},{"warm",0,1}},opts), w.Error.None)
	testing.expect_value(t, w.run_with_data(parallel_ring_app,&c,w.Options{workers = 1,blocking_workers = 2}), w.Error.None)
	testing.expect_value(t, unmount(&c), w.Error.None)
}
