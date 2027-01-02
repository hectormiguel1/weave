#+test
package containerfs

import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"

import w ".."

// payload_byte is the content of the backing file at index i. Readers compute expected bytes
// from it, so no test shares a buffer across threads.
@(private)
payload_byte :: proc(i: int) -> byte {
	return byte((i * 7 + 3) & 0xff)
}

@(private)
Fixture :: struct {
	dir:  string,
	path: string,
}

// fixture_make writes a backing file of `size` bytes holding payload_byte(i) at index i.
@(private)
fixture_make :: proc(t: ^testing.T, size: int, base: string = "") -> (fx: Fixture, ok: bool) {
	dir, derr := os.make_directory_temp(base, "containerfs-test-*", context.allocator)
	if !testing.expect(t, derr == nil, "make temp directory") {
		return {}, false
	}
	path, _ := os.join_path({dir, "backing.bin"}, context.allocator)
	data := make([]byte, size)
	defer delete(data)
	for i in 0 ..< size {
		data[i] = payload_byte(i)
	}
	if !testing.expect(t, os.write_entire_file(path, data) == nil, "write backing file") {
		os.remove_all(dir)
		return {}, false
	}
	return Fixture{dir = dir, path = path}, true
}

@(private)
fixture_remove :: proc(fx: Fixture) {
	os.remove_all(fx.dir)
	delete(fx.path)
	delete(fx.dir)
}

// standard_entries describes the 1024-byte fixture file.
@(private)
standard_entries :: proc() -> [4]Entry {
	return {
		{path = "a", offset = 0, size = 100},
		{path = "b", offset = 100, size = 0},
		{path = "c", offset = 100, size = 300},
		{path = "d", offset = 400, size = 624},
	}
}

@(test)
test_mount_read_roundtrip :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	c: Container
	entries := standard_entries()
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.None)
	defer testing.expect_value(t, unmount(&c), w.Error.None)

	fs := filesystem(&c)

	// Whole entry through read_at.
	dst := make([]byte, 100)
	defer delete(dst)
	tr := fs.read_at(fs.data, "a", dst, 0)
	testing.expect_value(t, tr.err, w.Error.None)
	testing.expect_value(t, tr.n, 100)
	for i in 0 ..< 100 {
		testing.expect_value(t, dst[i], payload_byte(i))
	}

	// Partial read at an offset inside the entry.
	small := make([]byte, 20)
	defer delete(small)
	tr = fs.read_at(fs.data, "c", small, 50)
	testing.expect_value(t, tr.err, w.Error.None)
	testing.expect_value(t, tr.n, 20)
	for i in 0 ..< 20 {
		testing.expect_value(t, small[i], payload_byte(100 + 50 + i))
	}

	// load returns a copy of the whole entry.
	loaded, lerr := fs.load(fs.data, "c", context.allocator)
	testing.expect_value(t, lerr, w.Error.None)
	defer delete(loaded)
	testing.expect_value(t, len(loaded), 300)
	for i in 0 ..< len(loaded) {
		testing.expect_value(t, loaded[i], payload_byte(100 + i))
	}

	// with_view gives the same bytes without a copy.
	Check :: struct {
		t:  ^testing.T,
		ok: bool,
	}
	check := Check{t = t, ok = true}
	view_err := with_view(&c, "d", &check, proc(user: rawptr, view: []byte) {
		ck := (^Check)(user)
		testing.expect_value(ck.t, len(view), 624)
		for i in 0 ..< len(view) {
			if view[i] != payload_byte(400 + i) {
				ck.ok = false
				return
			}
		}
	})
	testing.expect_value(t, view_err, w.Error.None)
	testing.expect(t, check.ok, "with_view bytes match")
}

@(test)
test_empty_entries :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 16)
	if !ok { return }
	defer fixture_remove(fx)

	c: Container
	testing.expect_value(t, mount(&c, fx.path, nil), w.Error.None)
	fs := filesystem(&c)

	dst := make([]byte, 1)
	defer delete(dst)
	testing.expect_value(t, fs.read_at(fs.data, "anything", dst, 0).err, w.Error.Invalid)
	_, lerr := fs.load(fs.data, "anything", context.allocator)
	testing.expect_value(t, lerr, w.Error.Invalid)

	testing.expect_value(t, unmount(&c), w.Error.None)
}

@(test)
test_empty_backing_file :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(fx)

	// Only zero-size entries fit an empty file, and an empty file cannot be mapped, so it is special-cased.
	c: Container
	zero := []Entry{{path = "z", offset = 0, size = 0}}
	testing.expect_value(t, mount(&c, fx.path, zero), w.Error.None)
	fs := filesystem(&c)
	dst := make([]byte, 4)
	defer delete(dst)
	tr := fs.read_at(fs.data, "z", dst, 0)
	testing.expect_value(t, tr.n, 0)
	testing.expect_value(t, tr.err, w.Error.EOF)
	loaded, lerr := fs.load(fs.data, "z", context.allocator)
	testing.expect_value(t, lerr, w.Error.None)
	testing.expect_value(t, len(loaded), 0)
	testing.expect(t, loaded != nil, "empty load result is non-nil")
	delete(loaded)
	testing.expect_value(t, unmount(&c), w.Error.None)

	// An empty file with an empty index is a valid, empty container.
	c3: Container
	testing.expect_value(t, mount(&c3, fx.path, nil), w.Error.None)
	testing.expect_value(t, unmount(&c3), w.Error.None)

	c2: Container
	nonzero := []Entry{{path = "n", offset = 0, size = 1}}
	testing.expect_value(t, mount(&c2, fx.path, nonzero), w.Error.Invalid)
	testing.expect_value(t, c2.state, State.Fresh)
}

@(test)
test_zero_size_entry :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	c: Container
	entries := standard_entries()
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.None)
	defer testing.expect_value(t, unmount(&c), w.Error.None)
	fs := filesystem(&c)

	empty: []byte
	tr := fs.read_at(fs.data, "b", empty, 0)
	testing.expect_value(t, tr.n, 0)
	testing.expect_value(t, tr.err, w.Error.None)

	four := make([]byte, 4)
	defer delete(four)
	tr = fs.read_at(fs.data, "b", four, 0)
	testing.expect_value(t, tr.n, 0)
	testing.expect_value(t, tr.err, w.Error.EOF)

	loaded, lerr := fs.load(fs.data, "b", context.allocator)
	testing.expect_value(t, lerr, w.Error.None)
	testing.expect_value(t, len(loaded), 0)
	delete(loaded)
}

@(test)
test_short_eof :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	c: Container
	entries := standard_entries()
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.None)
	defer testing.expect_value(t, unmount(&c), w.Error.None)
	fs := filesystem(&c)

	// 64 bytes asked at offset 60 of a 100-byte entry: 40 bytes, then EOF.
	dst := make([]byte, 64)
	defer delete(dst)
	tr := fs.read_at(fs.data, "a", dst, 60)
	testing.expect_value(t, tr.n, 40)
	testing.expect_value(t, tr.err, w.Error.EOF)
	for i in 0 ..< 40 {
		testing.expect_value(t, dst[i], payload_byte(60 + i))
	}

	// Exactly at the end with a non-empty buffer: nothing left.
	one := make([]byte, 1)
	defer delete(one)
	tr = fs.read_at(fs.data, "a", one, 100)
	testing.expect_value(t, tr.n, 0)
	testing.expect_value(t, tr.err, w.Error.EOF)

	// Past the end: EOF with no bytes, and an empty buffer at the end is not an error.
	tr = fs.read_at(fs.data, "a", one, 101)
	testing.expect_value(t, tr.n, 0)
	testing.expect_value(t, tr.err, w.Error.EOF)
	tr = fs.read_at(fs.data, "a", one[:0], 100)
	testing.expect_value(t, tr.err, w.Error.None)
}

@(test)
test_invalid_paths_and_ranges :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	c: Container
	entries := standard_entries()
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.None)
	defer testing.expect_value(t, unmount(&c), w.Error.None)
	fs := filesystem(&c)

	dst := make([]byte, 8)
	defer delete(dst)

	// Lookup is exact bytes: no trimming, no case folding, no path cleaning.
	for name in ([]string{"missing", "", "A", "a ", "/a", "./a", "a\x00"}) {
		testing.expect_value(t, fs.read_at(fs.data, name, dst, 0).err, w.Error.Invalid)
		_, lerr := fs.load(fs.data, name, context.allocator)
		testing.expect_value(t, lerr, w.Error.Invalid)
		testing.expect_value(t, with_view(&c, name, nil, proc(user: rawptr, view: []byte) {}), w.Error.Invalid)
	}

	testing.expect_value(t, fs.read_at(fs.data, "a", dst, -1).err, w.Error.Invalid)
	testing.expect_value(t, fs.read_at(fs.data, "a", dst, min(i64)).err, w.Error.Invalid)

	// Nil container pointer through the FS record.
	nil_fs := w.FS{data = nil, load = load, read_at = read_at}
	testing.expect_value(t, nil_fs.read_at(nil, "a", dst, 0).err, w.Error.Invalid)
}

@(test)
test_mount_rejects_bad_entries :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	bad_sets := [][]Entry{
		{{path = "x", offset = -1, size = 1}},
		{{path = "x", offset = 0, size = -1}},
		{{path = "x", offset = max(i64), size = 1}},            // offset + size overflows
		{{path = "x", offset = 1000, size = 100}},              // runs past the end of the file
		{{path = "x", offset = 0, size = 1025}},
		{{path = "x", offset = 0, size = 8}, {path = "x", offset = 8, size = 8}}, // duplicate
	}

	c: Container
	for set in bad_sets {
		testing.expect_value(t, mount(&c, fx.path, set), w.Error.Invalid)
		testing.expect_value(t, c.state, State.Fresh)
	}

	// The same container still mounts after every rejected attempt.
	good := []Entry{{path = "x", offset = 0, size = 8}}
	testing.expect_value(t, mount(&c, fx.path, good), w.Error.None)
	testing.expect_value(t, unmount(&c), w.Error.None)
}

@(test)
test_missing_backing_file :: proc(t: ^testing.T) {
	c: Container
	good := []Entry{{path = "x", offset = 0, size = 0}}
	testing.expect_value(t, mount(&c, "/nonexistent/containerfs/none.bin", good), w.Error.IO)
	testing.expect_value(t, c.state, State.Fresh)
}

@(test)
test_one_shot_lifecycle :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	c: Container
	entries := standard_entries()
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.None)
	fs := filesystem(&c)
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.Busy) // already mounted

	testing.expect_value(t, unmount(&c), w.Error.None)
	testing.expect_value(t, unmount(&c), w.Error.Closed)
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.Closed)

	// The FS taken before unmount is stale: it reports Closed and never reads old memory.
	dst := make([]byte, 4)
	defer delete(dst)
	testing.expect_value(t, fs.read_at(fs.data, "a", dst, 0).err, w.Error.Closed)
	_, lerr := fs.load(fs.data, "a", context.allocator)
	testing.expect_value(t, lerr, w.Error.Closed)
	testing.expect_value(t, unmount(nil), w.Error.Invalid)

	// A never-mounted container cannot be unmounted.
	fresh: Container
	testing.expect_value(t, unmount(&fresh), w.Error.Invalid)
}

@(test)
test_unmount_busy_while_pinned :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	c: Container
	entries := standard_entries()
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.None)

	Probe :: struct {
		c:      ^Container,
		result: w.Error,
		bytes:  bool,
	}
	probe := Probe{c = &c, result = .None, bytes = false}
	err := with_view(&c, "a", &probe, proc(user: rawptr, view: []byte) {
		p := (^Probe)(user)
		p.result = unmount(p.c) // inside the view: must refuse
		p.bytes = len(view) == 100 && view[0] == payload_byte(0) && view[99] == payload_byte(99)
	})
	testing.expect_value(t, err, w.Error.None)
	testing.expect_value(t, probe.result, w.Error.Busy)
	testing.expect(t, probe.bytes, "view bytes intact while pinned")

	// Once the pin is released, the same unmount succeeds.
	testing.expect_value(t, unmount(&c), w.Error.None)
}

@(private)
Reader_Job :: struct {
	fs:       w.FS,
	failures: ^int,
	rounds:   int,
}

@(private)
reader_body :: proc(data: rawptr) {
	job := (^Reader_Job)(data)
	dst := make([]byte, 64)
	defer delete(dst)
	for round in 0 ..< job.rounds {
		// Rotate through entries and offsets so each round reads different bytes.
		names := [3]string{"a", "c", "d"}
		sizes := [3]int{100, 300, 624}
		bases := [3]int{0, 100, 400}
		k := round % 3
		name := names[k]
		size := sizes[k]
		base := bases[k]
		off := round % size

		tr := job.fs.read_at(job.fs.data, name, dst, i64(off))
		if tr.err == .Closed {
			return // unmounted: stop, but not a failure
		}
		want := min(len(dst), size - off)
		short_eof := tr.err == .EOF && tr.n == want
		if tr.err != .None && !short_eof {
			sync.atomic_add(job.failures, 1)
			return
		}
		if tr.n != want {
			sync.atomic_add(job.failures, 1)
			return
		}
		for i in 0 ..< tr.n {
			if dst[i] != payload_byte(base + off + i) {
				sync.atomic_add(job.failures, 1)
				return
			}
		}
	}
}

@(test)
test_concurrent_reads_and_unmount :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	c: Container
	entries := standard_entries()
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.None)

	failures := 0
	jobs: [4]Reader_Job
	threads: [4]^thread.Thread
	for i in 0 ..< len(jobs) {
		jobs[i] = Reader_Job{fs = filesystem(&c), failures = &failures, rounds = 4000}
		threads[i] = thread.create_and_start_with_data(&jobs[i], reader_body)
	}

	// Retry unmount while readers are active. Busy changes nothing, so retrying is safe.
	// Readers are bounded, so this loop ends once they stop pinning.
	result := unmount(&c)
	for result == .Busy {
		thread.yield()
		result = unmount(&c)
	}
	testing.expect_value(t, result, w.Error.None)

	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	testing.expect_value(t, failures, 0)
}

@(test)
test_concurrent_reads_on_mounted :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	c: Container
	entries := standard_entries()
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.None)

	failures := 0
	jobs: [4]Reader_Job
	threads: [4]^thread.Thread
	for i in 0 ..< len(jobs) {
		jobs[i] = Reader_Job{fs = filesystem(&c), failures = &failures, rounds = 3000}
		threads[i] = thread.create_and_start_with_data(&jobs[i], reader_body)
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	testing.expect_value(t, failures, 0)
	testing.expect_value(t, unmount(&c), w.Error.None)
}

@(test)
mount_populated_checks_fresh_before_and_on_publish :: proc(t: ^testing.T) {
	Probe :: struct {
		target:    ^Container,
		calls:     int,
		retire:    bool,
		inner_err: w.Error,
	}
	record_populate :: proc(user: rawptr, stage: w.FS) -> w.Error {
		p := (^Probe)(user)
		p.calls += 1
		if stage.ops.change(stage.data, {op = .Create, path = "staged"}).err != .None {
			return .IO
		}
		if p.target != nil {
			p.inner_err = mount_empty(p.target)
			if p.inner_err == .None && p.retire {
				p.inner_err = unmount(p.target)
			}
		}
		return .None
	}

	c: Container
	testing.expect_value(t, mount_empty(&c), w.Error.None)
	probe := Probe{}
	testing.expect_value(t, mount_populated(&c, &probe, record_populate), w.Error.Busy)
	testing.expect_value(t, probe.calls, 0)

	testing.expect_value(t, unmount(&c), w.Error.None)
	probe = Probe{}
	testing.expect_value(t, mount_populated(&c, &probe, record_populate), w.Error.Closed)
	testing.expect_value(t, probe.calls, 0)

	raced_mount: Container
	probe = Probe{target = &raced_mount}
	testing.expect_value(t, mount_populated(&raced_mount, &probe, record_populate), w.Error.Busy)
	testing.expect_value(t, probe.calls, 1)
	testing.expect_value(t, probe.inner_err, w.Error.None)
	_, err := w.stat_path("staged", filesystem(&raced_mount))
	testing.expect(t, err != .None, "discarded staging tree must not publish")
	testing.expect_value(t, unmount(&raced_mount), w.Error.None)

	raced_retire: Container
	probe = Probe{target = &raced_retire, retire = true}
	testing.expect_value(t, mount_populated(&raced_retire, &probe, record_populate), w.Error.Closed)
	testing.expect_value(t, probe.calls, 1)
	testing.expect_value(t, probe.inner_err, w.Error.None)
	testing.expect_value(t, raced_retire.state, State.Retired)
}
