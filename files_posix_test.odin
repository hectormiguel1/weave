#+test
#+build linux, darwin

package weave

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

// POSIX tests that run on both Linux and Darwin. They use a named pipe, which both platforms provide.
// count_fds_under and make_fifo are per platform: files_linux_test.odin, files_darwin_test.odin.

@(test)
test_file_cancel_during_open_releases_descriptor :: proc(t: ^testing.T) {
	test_in_dir(t, fifo_open_body)
}

// fifo_child_parked reports whether the task is parked on a pool job. The scheduler snapshot is
// the only way to observe that state from outside the task.
@(private)
fifo_child_parked :: proc(tok: Task_Token) -> bool {
	infos: [64]Task_Info
	_, err := runtime_snapshot(runtime_id(), infos[:])
	if err != .None { return false }
	for info in infos {
		if info.id.runtime == tok.runtime && info.id.slot == tok.slot && info.id.generation == tok.generation {
			return info.status == .Parked && info.wait_reason == .Pool_Job
		}
	}
	return false
}

// fifo_open_child is a wrapper because open_file has defaults that a generic async cannot take.
@(private)
fifo_open_child :: proc(path: string) -> (File, Error) {
	return open_file(path)
}

// A FIFO's read-side open blocks until a writer appears. The child is cancelled while parked in that
// open. When the writer finally arrives, the descriptor the open produced must be released, and the
// child must report .Cancelled with no File.
@(private)
fifo_open_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/pipe", dir)
	if !make_fifo(fmt.ctprintf("%s/pipe", dir)) do return fail("mkfifo", .IO)

	before, _ := count_fds_under(dir)
	fut := async(fifo_open_child, path)
	// Wait until the child is parked on its pool job, so the cancel lands after it was queued. A cancel
	// that lands earlier refuses the open outright, and then no reader ever arrives for the writer below:
	// the test would block forever with run_lock held.
	for attempts := 0; !fifo_child_parked(fut.token); attempts += 1 {
		if attempts > 5000 { return fail("child never parked in its open") }
		if err := sleep(time.Millisecond); err != .None do return fail("sleep before cancel", err)
	}
	if err := cancel(fut); err != .None do return fail("cancel child during open", err)

	// Opening the write end releases the worker's blocked open.
	wfd, werr := os.open(path, {.Write})
	if werr != nil do return fail("open fifo writer", .IO)
	f, oerr := await(fut)
	_ = os.close(wfd)
	if oerr != .Cancelled || f.handle != nil do return fail("cancelled open result", oerr)
	if fd_count_changed(dir, before) do return fail("descriptor leaked after cancel during open")
	return .None
}
