package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:time"
import w "../.."

app :: proc() -> w.Error {
	deadline := w.deadline_after(2 * time.Second)
	version := w.async_read_file("odin-version.txt", deadline_ns = deadline)
	license := w.async_read_file("LICENSE", deadline_ns = deadline)

	// Both joins run even if the first read fails. Errors can carry partial data.
	a, a_err := version->await()
	defer delete(a, runtime.heap_allocator())
	b, b_err := license->await()
	defer delete(b, runtime.heap_allocator())
	if a_err != .None { return a_err }
	if b_err != .None { return b_err }

	fmt.println("Compiler pin and license:", len(a) + len(b), "bytes")
	return .None
}

main :: proc() {
	if err := w.run(app, {workers = 1}); err != .None {
		fmt.eprintln("Read failed:", err)
		os.exit(1)
	}
}
