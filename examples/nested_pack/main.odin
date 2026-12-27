package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"

import cf "../../containerfs"
import w "../.."

// The synthetic file is PREFIX, BODY, SUFFIX. Nonzero ends make a misplaced base show up as wrong bytes.
PREFIX :: "##HEAD##"
ALPHA  :: "alpha payload"
BETA   :: "beta payload"
SUFFIX :: "##TAIL##"
BODY   :: ALPHA + BETA

BODY_PATH  :: "body.bin" // parent entry; the child mounts over it
TAIL_PATH  :: "tail.bin"
ALPHA_PATH :: "alpha.txt" // child entries: offsets relative to the body entry
BETA_PATH  :: "beta.txt"

// Set by setup before w.run. Owned, and removed by teardown.
synthetic_path: string

// setup writes the synthetic file to a unique temp path, so concurrent runs never collide.
setup :: proc() -> w.Error {
	f, create_err := os.create_temp_file("", "weave_nested_pack_*.bin")
	if create_err != nil {
		return .IO
	}
	synthetic_path = strings.clone(os.name(f))
	packed := PREFIX + BODY + SUFFIX
	n, write_err := os.write_string(f, packed)
	close_err := os.close(f)
	if write_err != nil || n != len(packed) || close_err != nil {
		_ = os.remove(synthetic_path)
		delete(synthetic_path)
		return .IO
	}
	return .None
}

teardown :: proc() -> bool {
	defer delete(synthetic_path)
	if err := os.remove(synthetic_path); err != nil {
		fmt.eprintln("remove failed:", err)
		return false
	}
	return true
}

// app runs on the root task. Containers live in its frame, which outlives every child it launches.
app :: proc() -> (err: w.Error) {
	outer, inner: cf.Container
	outer_mounted, inner_mounted := false, false

	// Last-in first-out: the inner unmount runs before the outer one, since a mounted child pins its parent.
	defer if outer_mounted {
		if e := cf.unmount(&outer); e != .None && err == .None { err = e }
	}
	defer if inner_mounted {
		if e := cf.unmount(&inner); e != .None && err == .None { err = e }
	}

	// Parent first: the child mounts over the parent's entry, so it starts only after the parent await.
	// A failed mount leaves the flag false, so nothing is unmounted.
	parent_entries := []cf.Entry{
		{path = BODY_PATH, offset = i64(len(PREFIX)), size = i64(len(BODY))},
		{path = TAIL_PATH, offset = i64(len(PREFIX) + len(BODY)), size = i64(len(SUFFIX))},
	}
	if _, e := cf.async_mount(&outer, synthetic_path, parent_entries)->await(); e != .None {
		return e
	}
	outer_mounted = true

	child_entries := []cf.Entry{
		{path = ALPHA_PATH, offset = 0, size = i64(len(ALPHA))},
		{path = BETA_PATH, offset = i64(len(ALPHA)), size = i64(len(BETA))},
	}
	if _, e := cf.async_mount_child(&inner, &outer, BODY_PATH, child_entries)->await(); e != .None {
		return e
	}
	inner_mounted = true

	inner_fs := cf.filesystem(&inner)

	// Both reads launch before either is awaited. Each future is joined by a defer, so an early return
	// cannot leave a child running after the unmounts above.
	alpha_fut := w.async_read_file(ALPHA_PATH, inner_fs)
	defer { _ = w.cancel_and_join(alpha_fut) }

	// The child writes its length through seen. Read seen only after the await: nothing synchronizes it earlier.
	seen: int
	beta_fut := w.async(proc(job: struct {
		fs:   w.FS,
		seen: ^int,
	}) -> (int, w.Error) {
		bytes, e := w.read_file(BETA_PATH, job.fs)
		defer delete(bytes)
		if e != .None {
			return 0, e
		}
		if string(bytes) != BETA {
			return 0, .Invalid
		}
		job.seen^ = len(bytes)
		return len(bytes), .None
	}, {fs = inner_fs, seen = &seen})
	defer { _ = w.cancel_and_join(beta_fut) }

	alpha, alpha_err := alpha_fut->await()
	defer delete(alpha, runtime.heap_allocator())
	if alpha_err != .None {
		return alpha_err
	}
	beta_len, beta_err := beta_fut->await()
	if beta_err != .None {
		return beta_err
	}
	if string(alpha) != ALPHA || beta_len != len(BETA) || seen != len(BETA) {
		fmt.eprintln("payload mismatch:", string(alpha), beta_len, seen)
		return .Invalid
	}

	// A ranged read is relative to the child's entry: offset 5 of beta is "payload".
	middle: [7]byte
	tr := w.read_file_at(BETA_PATH, middle[:], 5, inner_fs)
	if tr.err != .None || string(middle[:tr.n]) != "payload" {
		fmt.eprintln("ranged read mismatch:", tr.n, tr.err)
		return .Invalid
	}

	tail, tail_err := w.read_file(TAIL_PATH, cf.filesystem(&outer))
	defer delete(tail)
	if tail_err != .None || string(tail) != SUFFIX {
		fmt.eprintln("tail mismatch:", string(tail), tail_err)
		return .Invalid
	}

	fmt.println("alpha:", string(alpha), "| beta at 5:", string(middle[:tr.n]), "| tail:", string(tail))
	return .None
}

run :: proc() -> int {
	if err := setup(); err != .None {
		fmt.eprintln("setup failed:", err)
		return 1
	}
	code := 0
	if err := w.run(app); err != .None {
		fmt.eprintln("nested_pack failed:", err)
		code = 1
	}
	if !teardown() {
		code = 1
	}
	return code
}

main :: proc() {
	os.exit(run())
}
