package weave_darwin

import kq "core:sys/kqueue"
import posix "core:sys/posix"

// KQueue owns one kqueue descriptor and a user event reserved for wakeups.
KQueue :: struct {
	fd: kq.KQ,
	wake_ident: uintptr,
}

kqueue_open :: proc(wake_ident: uintptr = 1) -> (KQueue, bool) {
	fd, err := kq.kqueue()
	if err != .NONE { return {}, false }
	change := kq.KEvent{ident = wake_ident, filter = .User, flags = {.Add, .Clear}}
	changes := [?]kq.KEvent{change}
	_, err = kq.kevent(fd, changes[:], nil, nil)
	if err != .NONE { _ = posix.close(posix.FD(fd)); return {}, false }
	return {fd, wake_ident}, true
}

// kqueue_wait returns at most one event. A nil timeout blocks indefinitely.
kqueue_wait :: proc(q: KQueue, event: ^kq.KEvent, timeout: ^posix.timespec = nil) -> bool {
	if event == nil { return false }
	out := [1]kq.KEvent{}
	n, err := kq.kevent(q.fd, nil, out[:], timeout)
	if err != .NONE || n != 1 { return false }
	event^ = out[0]
	return true
}

// kqueue_wake triggers the reserved EVFILT_USER event. The trigger persists
// until consumed by kevent, so it safely wakes a waiter already in kevent and
// is observable by the next waiter when issued just before it parks.
kqueue_wake :: proc(q: KQueue) -> bool {
	change := kq.KEvent{ident = q.wake_ident, filter = .User, fflags = {user = {.Trigger}}}
	changes := [?]kq.KEvent{change}
	_, err := kq.kevent(q.fd, changes[:], nil, nil)
	return err == .NONE
}

// kqueue_watch_read registers a descriptor for level-triggered read readiness.
kqueue_watch_read :: proc(q: KQueue, fd: posix.FD, token: rawptr = nil) -> bool {
	change := kq.KEvent{ident = uintptr(fd), filter = .Read, flags = {.Add, .Enable}, udata = token}
	changes := [?]kq.KEvent{change}
	_, err := kq.kevent(q.fd, changes[:], nil, nil)
	return err == .NONE
}

kqueue_close :: proc(q: ^KQueue) -> bool {
	if q == nil { return false }
	if posix.close(posix.FD(q.fd)) != .OK { return false }
	q^ = {}
	return true
}
