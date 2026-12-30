package containerfs

import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"

import w ".."

@(private)
payload_byte :: proc(i: int) -> byte { return byte((i * 7 + 3) & 0xff) }

@(private)
Fixture :: struct { dir, path: string }

@(private)
fixture_make :: proc(t: ^testing.T, size: int, base: string = "") -> (fx: Fixture, ok: bool) {
	dir, derr := os.make_directory_temp(base, "containerfs-test-*", context.allocator)
	if !testing.expect(t, derr == nil, "make temp directory") { return {}, false }
	path, _ := os.join_path({dir, "backing.bin"}, context.allocator)
	data := make([]byte, size)
	defer delete(data)
	for i in 0..<size { data[i] = payload_byte(i) }
	if !testing.expect(t, os.write_entire_file(path, data) == nil, "write backing file") {
		os.remove_all(dir)
		delete(path)
		delete(dir)
		return {}, false
	}
	return {dir, path}, true
}

@(private)
fixture_remove :: proc(fx: Fixture) {
	os.remove_all(fx.dir)
	delete(fx.path)
	delete(fx.dir)
}

@(private)
standard_entries :: proc() -> [4]Entry {
	return {{"a", 0, 100}, {"b", 100, 0}, {"c", 100, 300}, {"d", 400, 624}}
}

@(private)
expect_payload :: proc(t: ^testing.T, got: []byte, base: int) -> bool {
	for b, i in got {
		if b != payload_byte(base + i) {
			return testing.expect_value(t, b, payload_byte(base + i))
		}
	}
	return true
}

@(private)
real_api_options :: proc() -> w.Options {
	return {workers = 2, blocking_workers = 1, cpu_workers = 1, pool_capacity = 16}
}

@(private = "file")
real_api_lock: sync.Mutex
@(private = "file")
real_api_fs: w.FS

@(test)
test_mount_read_load_view_and_real_api :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)
	c: Container
	entries := standard_entries()
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.None)
	fs := filesystem(&c)

	dst := make([]byte, 100)
	defer delete(dst)
	tr := fs.read_at(fs.data, "a", dst, 0)
	testing.expect(t, tr.err == .None && tr.n == 100)
	expect_payload(t, dst, 0)

	small: [20]byte
	tr = fs.read_at(fs.data, "c", small[:], 50)
	testing.expect(t, tr.err == .None && tr.n == 20)
	expect_payload(t, small[:], 150)

	loaded, lerr := fs.load(fs.data, "c", context.allocator)
	defer delete(loaded)
	testing.expect(t, lerr == .None && len(loaded) == 300)
	expect_payload(t, loaded, 100)

	// with_view returns the same bytes zero-copy and blocks unmount while pinned.
	Probe :: struct { c: ^Container, res: w.Error, ok: bool }
	probe := Probe{c = &c}
	testing.expect_value(t, with_view(&c, "d", &probe, proc(u: rawptr, view: []byte) {
		p := (^Probe)(u)
		p.res = unmount(p.c)
		p.ok = len(view) == 624
		for b, i in view { if b != payload_byte(400 + i) { p.ok = false; break } }
	}), w.Error.None)
	testing.expect(t, probe.res == .Busy && probe.ok)

	// Zero-size entry and short EOF reads.
	empty: []byte
	tr = fs.read_at(fs.data, "b", empty, 0)
	testing.expect(t, tr.n == 0 && tr.err == .None)
	four: [4]byte
	tr = fs.read_at(fs.data, "b", four[:], 0)
	testing.expect(t, tr.n == 0 && tr.err == .EOF)
	zl, zlerr := fs.load(fs.data, "b", context.allocator)
	defer delete(zl)
	testing.expect(t, zlerr == .None && len(zl) == 0)

	short: [64]byte
	tr = fs.read_at(fs.data, "a", short[:], 60)
	testing.expect(t, tr.n == 40 && tr.err == .EOF)
	expect_payload(t, short[:40], 60)
	testing.expect(t, fs.read_at(fs.data, "a", four[:1], 100) == {0, .EOF})
	testing.expect(t, fs.read_at(fs.data, "a", four[:1], 101) == {0, .EOF})
	testing.expect_value(t, fs.read_at(fs.data, "a", four[:0], 100).err, w.Error.None)

	// Invalid names, ranges, and nil FS pointer.
	for name in ([]string{"missing", "", "A", "a ", "/a", "./a", "a\x00"}) {
		testing.expect_value(t, fs.read_at(fs.data, name, four[:], 0).err, w.Error.Invalid)
		_, e := fs.load(fs.data, name, context.allocator)
		testing.expect_value(t, e, w.Error.Invalid)
		testing.expect_value(t, with_view(&c, name, nil, proc(_: rawptr, _: []byte) {}), w.Error.Invalid)
	}
	testing.expect_value(t, fs.read_at(fs.data, "a", four[:], -1).err, w.Error.Invalid)
	testing.expect_value(t, fs.read_at(fs.data, "a", four[:], min(i64)).err, w.Error.Invalid)
	nil_fs := w.FS{data = nil, load = load, read_at = read_at}
	testing.expect_value(t, nil_fs.read_at(nil, "a", four[:], 0).err, w.Error.Invalid)

	// Public weave API over containerfs (folded from real_api_test.odin).
	sync.guard(&real_api_lock)
	real_api_fs = fs
	defer { real_api_fs = {} }
	testing.expect_value(t, w.run(proc() -> w.Error {
		fs := real_api_fs
		data, err := w.read_file("c", fs)
		defer delete(data)
		if err != .None || len(data) != 300 { return .Invalid }
		for b, i in data { if b != payload_byte(100 + i) { return .Invalid } }
		miss, merr := w.read_file("missing", fs)
		defer delete(miss)
		if merr != .Invalid || miss != nil { return .Invalid }
		dst: [64]byte
		tr := w.read_file_at("a", dst[:], 60, fs)
		if tr.n != 40 || tr.err != .EOF { return .Invalid }
		for b, i in dst[:40] { if b != payload_byte(60 + i) { return .Invalid } }
		if w.read_file_at("a", dst[:], -1, fs).err != .Invalid { return .Invalid }
		adata, aerr := w.await(w.async_read_file("d", fs))
		defer delete(adata)
		if aerr != .None || len(adata) != 624 { return .Invalid }
		for b, i in adata { if b != payload_byte(400 + i) { return .Invalid } }
		return .None
	}, real_api_options()), w.Error.None)

	// One-shot lifecycle and stale FS after unmount.
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.Busy)
	testing.expect_value(t, unmount(&c), w.Error.None)
	testing.expect_value(t, unmount(&c), w.Error.Closed)
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.Closed)
	testing.expect_value(t, fs.read_at(fs.data, "a", four[:], 0).err, w.Error.Closed)
	_, cerr := fs.load(fs.data, "a", context.allocator)
	testing.expect_value(t, cerr, w.Error.Closed)
	testing.expect_value(t, unmount(nil), w.Error.Invalid)
	fresh: Container
	testing.expect_value(t, unmount(&fresh), w.Error.Invalid)
	testing.expect_value(t, w.run(proc() -> w.Error {
		d, err := w.read_file("a", real_api_fs)
		defer delete(d)
		return .None if err == .Closed && d == nil else .Invalid
	}, real_api_options()), w.Error.None)
}

@(test)
test_empty_and_bad_mounts :: proc(t: ^testing.T) {
	fx16, ok16 := fixture_make(t, 16)
	if !ok16 { return }
	defer fixture_remove(fx16)
	c: Container
	testing.expect_value(t, mount(&c, fx16.path, nil), w.Error.None)
	fs := filesystem(&c)
	one: [1]byte
	testing.expect_value(t, fs.read_at(fs.data, "anything", one[:], 0).err, w.Error.Invalid)
	_, lerr := fs.load(fs.data, "anything", context.allocator)
	testing.expect_value(t, lerr, w.Error.Invalid)
	testing.expect_value(t, unmount(&c), w.Error.None)

	fx0, ok0 := fixture_make(t, 0)
	if !ok0 { return }
	defer fixture_remove(fx0)
	c0: Container
	testing.expect_value(t, mount(&c0, fx0.path, {{"z", 0, 0}}), w.Error.None)
	fs0 := filesystem(&c0)
	four: [4]byte
	testing.expect(t, fs0.read_at(fs0.data, "z", four[:], 0) == {0, .EOF})
	zl, zlerr := fs0.load(fs0.data, "z", context.allocator)
	testing.expect(t, zlerr == .None && len(zl) == 0 && zl != nil)
	delete(zl)
	testing.expect_value(t, unmount(&c0), w.Error.None)
	c3: Container
	testing.expect_value(t, mount(&c3, fx0.path, nil), w.Error.None)
	testing.expect_value(t, unmount(&c3), w.Error.None)
	c2: Container
	testing.expect_value(t, mount(&c2, fx0.path, {{"n", 0, 1}}), w.Error.Invalid)
	testing.expect_value(t, c2.state, State.Fresh)

	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)
	bad_sets := [][]Entry{
		{{"x", -1, 1}}, {{"x", 0, -1}}, {{"x", max(i64), 1}},
		{{"x", 1000, 100}}, {{"x", 0, 1025}}, {{"x", 0, 8}, {"x", 8, 8}},
	}
	cb: Container
	for set in bad_sets {
		testing.expect_value(t, mount(&cb, fx.path, set), w.Error.Invalid)
		testing.expect_value(t, cb.state, State.Fresh)
	}
	testing.expect_value(t, mount(&cb, fx.path, {{"x", 0, 8}}), w.Error.None)
	testing.expect_value(t, unmount(&cb), w.Error.None)

	cm: Container
	testing.expect_value(t, mount(&cm, "/nonexistent/containerfs/none.bin", {{"x", 0, 0}}), w.Error.IO)
	testing.expect_value(t, cm.state, State.Fresh)
}

@(private = "file")
Reader_Job :: struct { fs: w.FS, failures: ^int, rounds: int }

@(private = "file")
reader_body :: proc(data: rawptr) {
	job := (^Reader_Job)(data)
	dst: [64]byte
	names := [3]string{"a", "c", "d"}
	sizes := [3]int{100, 300, 624}
	bases := [3]int{0, 100, 400}
	for round in 0..<job.rounds {
		k := round % 3
		off := round % sizes[k]
		tr := job.fs.read_at(job.fs.data, names[k], dst[:], i64(off))
		if tr.err == .Closed { return }
		want := min(len(dst), sizes[k] - off)
		if (tr.err != .None && !(tr.err == .EOF && tr.n == want)) || tr.n != want {
			sync.atomic_add(job.failures, 1)
			return
		}
		for b, i in dst[:tr.n] {
			if b != payload_byte(bases[k] + off + i) {
				sync.atomic_add(job.failures, 1)
				return
			}
		}
	}
}

@(test)
test_concurrent_reads_and_unmount :: proc(t: ^testing.T) {
	for unmount_during in ([2]bool{false, true}) {
		fx, ok := fixture_make(t, 1024)
		if !ok { return }
		defer fixture_remove(fx)
		c: Container
		entries := standard_entries()
		testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.None)
		failures := 0
		jobs: [4]Reader_Job
		threads: [4]^thread.Thread
		for i in 0..<len(jobs) {
			jobs[i] = {filesystem(&c), &failures, 4000 if unmount_during else 3000}
			threads[i] = thread.create_and_start_with_data(&jobs[i], reader_body)
		}
		if unmount_during {
			res := unmount(&c)
			for res == .Busy { thread.yield(); res = unmount(&c) }
			testing.expect_value(t, res, w.Error.None)
		}
		for th in threads { thread.join(th); thread.destroy(th) }
		testing.expect_value(t, failures, 0)
		if !unmount_during { testing.expect_value(t, unmount(&c), w.Error.None) }
	}
}

@(test)
mount_populated_checks_fresh_before_and_on_publish :: proc(t: ^testing.T) {
	Probe :: struct { target: ^Container, calls: int, retire: bool, inner_err: w.Error }
	pop := proc(u: rawptr, stage: w.FS) -> w.Error {
		p := (^Probe)(u)
		p.calls += 1
		if stage.ops.change(stage.data, {op = .Create, path = "staged"}).err != .None { return .IO }
		if p.target != nil {
			p.inner_err = mount_empty(p.target)
			if p.inner_err == .None && p.retire { p.inner_err = unmount(p.target) }
		}
		return .None
	}
	c: Container
	testing.expect_value(t, mount_empty(&c), w.Error.None)
	probe := Probe{}
	testing.expect_value(t, mount_populated(&c, &probe, pop), w.Error.Busy)
	testing.expect_value(t, probe.calls, 0)
	testing.expect_value(t, unmount(&c), w.Error.None)
	probe = {}
	testing.expect_value(t, mount_populated(&c, &probe, pop), w.Error.Closed)
	testing.expect_value(t, probe.calls, 0)

	raced_mount: Container
	probe = {target = &raced_mount}
	testing.expect_value(t, mount_populated(&raced_mount, &probe, pop), w.Error.Busy)
	testing.expect(t, probe.calls == 1 && probe.inner_err == .None)
	_, err := w.stat_path("staged", filesystem(&raced_mount))
	testing.expect(t, err != .None)
	testing.expect_value(t, unmount(&raced_mount), w.Error.None)

	raced_retire: Container
	probe = {target = &raced_retire, retire = true}
	testing.expect_value(t, mount_populated(&raced_retire, &probe, pop), w.Error.Closed)
	testing.expect(t, probe.calls == 1 && probe.inner_err == .None && raced_retire.state == .Retired)
}
