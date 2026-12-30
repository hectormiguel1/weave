package containerfs

import "core:sync"
import "core:testing"
import "core:thread"

import w ".."

@(private = "file")
nested_root_entries :: proc() -> [2]Entry { return {{"L1", 100, 800}, {"top", 0, 16}} }
@(private = "file")
nested_child_entries :: proc() -> [3]Entry { return {{"L2", 50, 400}, {"zero", 800, 0}, {"head", 0, 4}} }

@(test)
test_three_levels_entry_relative :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)
	root, c1, g: Container
	re, ce := nested_root_entries(), nested_child_entries()
	testing.expect_value(t, mount(&root, fx.path, re[:]), w.Error.None)
	testing.expect_value(t, mount_child(&c1, &root, "L1", ce[:]), w.Error.None)
	testing.expect_value(t, mount_child(&g, &c1, "L2", {{"x", 10, 20}}), w.Error.None)
	c1_fs, g_fs := filesystem(&c1), filesystem(&g)

	dst := make([]byte, 400)
	defer delete(dst)
	tr := c1_fs.read_at(c1_fs.data, "L2", dst, 0)
	testing.expect(t, tr.err == .None && tr.n == 400)
	expect_payload(t, dst, 150)

	head: [8]byte
	testing.expect(t, c1_fs.read_at(c1_fs.data, "head", head[:], 0) == {4, .EOF} && head[0] == payload_byte(100))
	probe: [1]byte
	testing.expect(t, c1_fs.read_at(c1_fs.data, "zero", probe[:], 0) == {0, .EOF})

	x, xerr := g_fs.load(g_fs.data, "x", context.allocator)
	defer delete(x)
	testing.expect(t, xerr == .None && len(x) == 20)
	expect_payload(t, x, 160)

	testing.expect_value(t, c1_fs.read_at(c1_fs.data, "x", probe[:], 0).err, w.Error.Invalid)
	testing.expect_value(t, g_fs.read_at(g_fs.data, "L2", probe[:], 0).err, w.Error.Invalid)
	testing.expect_value(t, unmount(&root), w.Error.Busy)
	testing.expect_value(t, unmount(&c1), w.Error.Busy)
	testing.expect(t, g_fs.read_at(g_fs.data, "x", dst[:1], 0).err == .None && dst[0] == payload_byte(160))

	testing.expect_value(t, unmount(&g), w.Error.None)
	testing.expect_value(t, unmount(&c1), w.Error.None)
	testing.expect_value(t, unmount(&root), w.Error.None)
	testing.expect_value(t, c1_fs.read_at(c1_fs.data, "L2", probe[:], 0).err, w.Error.Closed)
	testing.expect_value(t, g_fs.read_at(g_fs.data, "x", probe[:], 0).err, w.Error.Closed)
}

@(test)
test_child_rejects_bad_mounts :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)
	root, c, unmounted: Container
	re := nested_root_entries()
	testing.expect_value(t, mount(&root, fx.path, re[:]), w.Error.None)
	good := []Entry{{"a", 0, 8}}
	testing.expect_value(t, mount_child(&root, &root, "L1", good), w.Error.Invalid)
	testing.expect_value(t, mount_child(nil, &root, "L1", good), w.Error.Invalid)
	testing.expect_value(t, mount_child(&c, nil, "L1", good), w.Error.Invalid)
	testing.expect_value(t, mount_child(&c, &unmounted, "L1", good), w.Error.Closed)
	testing.expect_value(t, mount_child(&c, &root, "nope", good), w.Error.Invalid)
	bad_sets := [][]Entry{
		{{"a", -1, 1}}, {{"a", 0, -1}}, {{"a", 790, 20}},
		{{"a", 801, 0}}, {{"a", max(i64), 1}}, {{"a", 0, 8}, {"a", 8, 8}},
	}
	for set in bad_sets {
		testing.expect_value(t, mount_child(&c, &root, "L1", set), w.Error.Invalid)
		testing.expect_value(t, c.state, State.Fresh)
	}
	testing.expect_value(t, mount_child(&c, &root, "L1", {{"tail", 780, 20}}), w.Error.None)
	testing.expect_value(t, mount_child(&c, &root, "L1", good), w.Error.Busy)
	testing.expect_value(t, unmount(&root), w.Error.Busy)
	testing.expect_value(t, unmount(&c), w.Error.None)
	testing.expect_value(t, mount_child(&c, &root, "L1", good), w.Error.Closed)
	testing.expect_value(t, unmount(&root), w.Error.None)
}

@(test)
test_child_concurrent_reads_and_unmount :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)
	root, c1: Container
	re, ce := nested_root_entries(), nested_child_entries()
	testing.expect_value(t, mount(&root, fx.path, re[:]), w.Error.None)
	testing.expect_value(t, mount_child(&c1, &root, "L1", ce[:]), w.Error.None)
	Job :: struct { fs: w.FS, failures: ^int, rounds: int }
	failures := 0
	jobs: [4]Job
	threads: [4]^thread.Thread
	for i in 0..<len(jobs) {
		jobs[i] = {filesystem(&c1), &failures, 3000}
		threads[i] = thread.create_and_start_with_data(&jobs[i], proc(d: rawptr) {
			j := (^Job)(d)
			dst: [64]byte
			for round in 0..<j.rounds {
				off := round % 400
				tr := j.fs.read_at(j.fs.data, "L2", dst[:], i64(off))
				if tr.err == .Closed { return }
				want := min(64, 400 - off)
				if tr.n != want || (tr.err != .None && !(tr.err == .EOF && tr.n == want)) {
					sync.atomic_add(j.failures, 1)
					return
				}
				for b, i in dst[:tr.n] {
					if b != payload_byte(150 + off + i) { sync.atomic_add(j.failures, 1); return }
				}
			}
		})
	}
	testing.expect_value(t, unmount(&root), w.Error.Busy)
	res := unmount(&c1)
	for res == .Busy { thread.yield(); res = unmount(&c1) }
	testing.expect_value(t, res, w.Error.None)
	for th in threads { thread.join(th); thread.destroy(th) }
	testing.expect_value(t, failures, 0)
	testing.expect_value(t, unmount(&root), w.Error.None)
}
