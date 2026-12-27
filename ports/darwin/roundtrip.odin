package weave_darwin

import kq "core:sys/kqueue"
import posix "core:sys/posix"
import "core:fmt"

Fiber_Demo :: struct {
	main_context: ^Fiber_Context,
	child_context: Fiber_Context,
	stage: int,
}

fiber_demo_entry :: proc "c" (arg: rawptr) {
	demo := (^Fiber_Demo)(arg)
	demo.stage = 1
	fiber_switch(&demo.child_context, demo.main_context^)
	for {}
}

main :: proc() {
	queue, ok := kqueue_open(0x57455645)
	assert(ok)
	defer kqueue_close(&queue)

	// Prove descriptor readiness using a real pipe and EVFILT_READ.
	pipe_fds: [2]posix.FD
	assert(posix.pipe(&pipe_fds) == .OK)
	defer posix.close(pipe_fds[0])
	defer posix.close(pipe_fds[1])
	assert(kqueue_watch_read(queue, pipe_fds[0]))
	payload := [?]byte{'r'}
	assert(posix.write(pipe_fds[1], &payload[0], 1) == 1)
	event: kq.KEvent
	assert(kqueue_wait(queue, &event))
	assert(event.filter == .Read && event.ident == uintptr(pipe_fds[0]))
	readback: [1]byte
	assert(posix.read(pipe_fds[0], &readback[0], 1) == 1 && readback[0] == 'r')

	// Prove EVFILT_USER can wake a kevent wait, including a trigger queued
	// before the wait begins.
	assert(kqueue_wake(queue))
	assert(kqueue_wait(queue, &event))
	assert(event.filter == .User && event.ident == queue.wake_ident)

	// First-entry and yield-back round trip on a dedicated, aligned stack.
	stack: [64 * 1024]byte
	main_context: Fiber_Context
	demo := Fiber_Demo{main_context = &main_context}
	demo.child_context = fiber_prepare(stack[:], fiber_demo_entry, &demo)
	assert(demo.child_context != nil)
	fiber_switch(&main_context, demo.child_context)
	assert(demo.stage == 1)
	fmt.println("darwin arm64 kqueue readiness, user wake, and fiber roundtrip: ok")
}
