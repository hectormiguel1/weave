#+test
package containerfs

import "core:sync"
import "core:testing"
import "core:thread"

import w ".."

// Layout for the nested tests, all relative to the 1024-byte fixture file:
//   root entry "L1"          offset 100, size 800   -> file bytes [100, 900)
//   child entry "L2" in L1   offset 50,  size 400   -> file bytes [150, 550)
//   grandchild entry "x" in L2  offset 10, size 20  -> file bytes [160, 180)
@(private)
nested_root_entries :: proc() -> [2]Entry {
	return {
		{path = "L1", offset = 100, size = 800},
		{path = "top", offset = 0, size = 16},
	}
}

@(private)
nested_child_entries :: proc() -> [3]Entry {
	return {
		{path = "L2", offset = 50, size = 400},
		{path = "zero", offset = 800, size = 0}, // zero-size at the very end of L1 is valid
		{path = "head", offset = 0, size = 4},
	}
}

@(test)
test_three_levels_entry_relative :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	root: Container
	root_entries := nested_root_entries()
	testing.expect_value(t, mount(&root, fx.path, root_entries[:]), w.Error.None)

	c1: Container
	c1_entries := nested_child_entries()
	testing.expect_value(t, mount_child(&c1, &root, "L1", c1_entries[:]), w.Error.None)

	g: Container
	g_entries := []Entry{{path = "x", offset = 10, size = 20}}
	testing.expect_value(t, mount_child(&g, &c1, "L2", g_entries), w.Error.None)

	// Each level sees its own names, and offsets count from the start of its parent entry.
	c1_fs := filesystem(&c1)
	g_fs := filesystem(&g)

	dst := make([]byte, 400)
	defer delete(dst)
	tr := c1_fs.read_at(c1_fs.data, "L2", dst, 0)
	testing.expect_value(t, tr.err, w.Error.None)
	testing.expect_value(t, tr.n, 400)
	for i in 0 ..< 400 {
		if !testing.expect_value(t, dst[i], payload_byte(150 + i)) { break }
	}

	head := make([]byte, 8)
	defer delete(head)
	tr = c1_fs.read_at(c1_fs.data, "head", head, 0)
	testing.expect_value(t, tr.n, 4)
	testing.expect_value(t, tr.err, w.Error.EOF)
	testing.expect_value(t, head[0], payload_byte(100))

	zero := make([]byte, 1)
	defer delete(zero)
	tr = c1_fs.read_at(c1_fs.data, "zero", zero, 0)
	testing.expect_value(t, tr.n, 0)
	testing.expect_value(t, tr.err, w.Error.EOF)

	// Grandchild: relative to C1's "L2", so absolute file offset is 100 + 50 + 10 = 160.
	x, xerr := g_fs.load(g_fs.data, "x", context.allocator)
	testing.expect_value(t, xerr, w.Error.None)
	testing.expect_value(t, len(x), 20)
	for i in 0 ..< len(x) {
		if !testing.expect_value(t, x[i], payload_byte(160 + i)) { break }
	}
	delete(x)

	// Entries of the grandchild are not visible at the top level.
	probe := make([]byte, 1)
	defer delete(probe)
	testing.expect_value(t, c1_fs.read_at(c1_fs.data, "x", probe, 0).err, w.Error.Invalid)
	testing.expect_value(t, g_fs.read_at(g_fs.data, "L2", probe, 0).err, w.Error.Invalid)

	// Busy close: each level refuses to unmount while its child is mounted.
	testing.expect_value(t, unmount(&root), w.Error.Busy)
	testing.expect_value(t, unmount(&c1), w.Error.Busy)

	// Still readable after the refused closes.
	testing.expect_value(t, g_fs.read_at(g_fs.data, "x", dst[:1], 0).err, w.Error.None)
	testing.expect_value(t, dst[0], payload_byte(160))

	testing.expect_value(t, unmount(&g), w.Error.None)
	testing.expect_value(t, unmount(&c1), w.Error.None)
	testing.expect_value(t, unmount(&root), w.Error.None)

	// Stale FS after the whole chain is gone.
	testing.expect_value(t, c1_fs.read_at(c1_fs.data, "L2", probe, 0).err, w.Error.Closed)
	testing.expect_value(t, g_fs.read_at(g_fs.data, "x", probe, 0).err, w.Error.Closed)
}

@(test)
test_child_rejects_bad_mounts :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	root: Container
	root_entries := nested_root_entries()
	testing.expect_value(t, mount(&root, fx.path, root_entries[:]), w.Error.None)

	c: Container
	good := []Entry{{path = "a", offset = 0, size = 8}}

	// Self, nil, and parent not mounted.
	testing.expect_value(t, mount_child(&root, &root, "L1", good), w.Error.Invalid)
	testing.expect_value(t, mount_child(nil, &root, "L1", good), w.Error.Invalid)
	testing.expect_value(t, mount_child(&c, nil, "L1", good), w.Error.Invalid)
	testing.expect_value(t, c.state, State.Fresh)

	unmounted_parent: Container
	testing.expect_value(t, mount_child(&c, &unmounted_parent, "L1", good), w.Error.Closed)
	testing.expect_value(t, c.state, State.Fresh)

	// Missing parent name: refused, and the parent pin taken for the attempt is released.
	testing.expect_value(t, mount_child(&c, &root, "nope", good), w.Error.Invalid)
	testing.expect_value(t, c.state, State.Fresh)

	// Bad ranges, measured against the 800-byte parent entry "L1". Each leaves c Fresh.
	bad_sets := [][]Entry{
		{{path = "a", offset = -1, size = 1}},
		{{path = "a", offset = 0, size = -1}},
		{{path = "a", offset = 790, size = 20}},             // runs past the parent entry
		{{path = "a", offset = 801, size = 0}},              // starts past the parent entry
		{{path = "a", offset = max(i64), size = 1}},         // offset + size overflows
		{{path = "a", offset = 0, size = 8}, {path = "a", offset = 8, size = 8}}, // duplicate
	}
	for set in bad_sets {
		testing.expect_value(t, mount_child(&c, &root, "L1", set), w.Error.Invalid)
		testing.expect_value(t, c.state, State.Fresh)
	}

	// Parent pin must be back to zero after all those refusals.
	// Boundary ranges that end exactly at the parent entry's end are accepted.
	edge := []Entry{{path = "tail", offset = 780, size = 20}}
	testing.expect_value(t, mount_child(&c, &root, "L1", edge), w.Error.None)

	// Already mounted: Busy, and the extra parent pin is released.
	testing.expect_value(t, mount_child(&c, &root, "L1", good), w.Error.Busy)
	testing.expect_value(t, unmount(&root), w.Error.Busy)
	testing.expect_value(t, unmount(&c), w.Error.None)

	// Retired child cannot mount again.
	testing.expect_value(t, mount_child(&c, &root, "L1", good), w.Error.Closed)

	// With the child gone and no leaked pin, the parent closes cleanly.
	testing.expect_value(t, unmount(&root), w.Error.None)
}

@(private)
Child_Reader_Job :: struct {
	fs:       w.FS,
	failures: ^int,
	rounds:   int,
}

// Reads "L2" from a child (file bytes [150, 550)) in 64-byte windows that move every round.
@(private)
child_reader_body :: proc(data: rawptr) {
	job := (^Child_Reader_Job)(data)
	dst := make([]byte, 64)
	defer delete(dst)
	for round in 0 ..< job.rounds {
		off := round % 400
		tr := job.fs.read_at(job.fs.data, "L2", dst, i64(off))
		if tr.err == .Closed {
			return // unmounted: stop, not a failure
		}
		want := min(64, 400 - off)
		if tr.n != want || (tr.err != .None && !(tr.err == .EOF && tr.n == want)) {
			sync.atomic_add(job.failures, 1)
			return
		}
		for i in 0 ..< tr.n {
			if dst[i] != payload_byte(150 + off + i) {
				sync.atomic_add(job.failures, 1)
				return
			}
		}
	}
}

@(test)
test_child_concurrent_reads_and_unmount :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	root: Container
	root_entries := nested_root_entries()
	testing.expect_value(t, mount(&root, fx.path, root_entries[:]), w.Error.None)

	c1: Container
	c1_entries := nested_child_entries()
	testing.expect_value(t, mount_child(&c1, &root, "L1", c1_entries[:]), w.Error.None)

	failures := 0
	jobs: [4]Child_Reader_Job
	threads: [4]^thread.Thread
	for i in 0 ..< len(jobs) {
		jobs[i] = Child_Reader_Job{fs = filesystem(&c1), failures = &failures, rounds = 3000}
		threads[i] = thread.create_and_start_with_data(&jobs[i], child_reader_body)
	}

	// The parent cannot close while the child and its readers exist.
	testing.expect_value(t, unmount(&root), w.Error.Busy)

	// Retry the child's unmount while readers pin it. Busy changes nothing, so retrying is safe.
	result := unmount(&c1)
	for result == .Busy {
		thread.yield()
		result = unmount(&c1)
	}
	testing.expect_value(t, result, w.Error.None)

	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	testing.expect_value(t, failures, 0)
	testing.expect_value(t, unmount(&root), w.Error.None)
}
