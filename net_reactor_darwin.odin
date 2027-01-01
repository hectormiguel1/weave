#+build darwin

package weave

import "base:runtime"
import "core:c"
import "core:log"
import "core:sync"
import "core:thread"
import posix "core:sys/posix"
import kq "core:sys/kqueue"

@(private) Socket_Fd :: posix.FD

// EVFILT_USER identifier used to wake the reactor. It is separate from every fd identifier
// because kqueue keys knotes by (ident, filter).
NET_KQUEUE_WAKE_IDENT   :: uintptr(1)

// kqfd replaces the epoll descriptor and the eventfd. The reactor wakes through an EVFILT_USER
// event registered once with EV_CLEAR, so a trigger is observed exactly once.
Net_Runtime :: struct {
	mu:         sync.Mutex,
	kqfd:       posix.FD,
	thread:     ^thread.Thread,
	stopping:   bool,
	dead:       bool, // the reactor exited after a kevent failure; waits fail with .IO
	entries:    []Net_Entry, // indexed by slot
	free_slots: []u32, // stack of unused slots
	free_count: int,
	sequence:   u64, // last issued sequence number
	logger:     runtime.Logger,
}

// Each direction is an independent knote: EVFILT_READ and EVFILT_WRITE, both EV_ONESHOT, with
// udata holding the entry generation. The *_registered flags record that the kernel may hold
// a knote for the direction. A knote exists only while its direction waits, or until the
// reactor consumes its one-shot event.
Net_Entry :: struct {
	fd:               posix.FD,
	generation:       u64,
	used:             bool,
	read_registered:  bool, // a EVFILT_READ knote may be in the kqueue
	write_registered: bool, // a EVFILT_WRITE knote may be in the kqueue
	read_active, write_active: bool,
	read_wait, write_wait: Wait_Token,
}

@(private) _net_open_reactor :: proc(r: ^Net_Runtime) -> Error {
	kqfd, kerr := kq.kqueue()
	if kerr != .NONE {
		log.errorf("weave/net: kqueue failed: %v", kerr)
		return .IO
	}
	// kqueue has no close-on-exec flag at creation, so set it now.
	if posix.fcntl(kqfd, .SETFD, posix.FD_CLOEXEC) < 0 {
		log.errorf("weave/net: kqueue FD_CLOEXEC failed: %v", posix.errno())
		_ = posix.close(kqfd)
		return .IO
	}
	r.kqfd = kqfd
	wake := [1]kq.KEvent{{ident = NET_KQUEUE_WAKE_IDENT, filter = .User, flags = {.Add, .Clear}}}
	if _, werr := kq.kevent(kqfd, wake[:], nil, nil); werr != .NONE {
		log.errorf("weave/net: kqueue wake EV_ADD failed: %v", werr)
		_ = posix.close(kqfd)
		return .IO
	}
	return .None
}

@(private) _net_close_reactor :: proc(r: ^Net_Runtime) {
	_ = posix.close(r.kqfd)
}

@(private) _net_close_entries :: proc(r: ^Net_Runtime) {
	closed := 0
	for &e in r.entries {
		if e.used {
			_ = posix.close(e.fd)
			closed += 1
		}
	}
	if closed > 0 { log.debugf("weave/net: closed %d leaked socket(s) on shutdown", closed) }
}

// Triggers the reactor's EVFILT_USER event. The trigger persists until the reactor retrieves it,
// so it is never lost when it arrives before the reactor parks in kevent.
@(private) _net_signal :: proc(r: ^Net_Runtime) {
	trigger := [1]kq.KEvent{{ident = NET_KQUEUE_WAKE_IDENT, filter = .User, fflags = {user = {.Trigger}}}}
	for {
		_, err := kq.kevent(r.kqfd, trigger[:], nil, nil)
		if err == .EINTR { continue }
		return
	}
}

// Builds one kqueue change for the read or write knote of an entry. udata carries the generation,
// which the reactor uses to find the entry.
@(private) _net_change :: proc(fd: posix.FD, read: bool, gen: u64, flags: kq.Flags) -> kq.KEvent {
	filter := kq.Filter.Write
	if read { filter = .Read }
	return kq.KEvent{ident = uintptr(fd), filter = filter, flags = flags, udata = rawptr(uintptr(gen))}
}

// Caller holds r.mu. Adds a one-shot knote for each direction that is waiting but has no knote yet.
// EV_RECEIPT makes the kernel report each change's result, so a registration is recorded only after
// it succeeds. A kqueue add reports current readiness, so a fd that is already ready fires at once.
@(private) _net_arm_locked :: proc(r: ^Net_Runtime, e: ^Net_Entry) -> Error {
	changes: [2]kq.KEvent
	n := 0
	arm_read := e.read_active && !e.read_registered
	arm_write := e.write_active && !e.write_registered
	if !arm_read && !arm_write { return .None }
	flags := kq.Flags{.Add, .One_Shot, .Receipt}
	if arm_read { changes[n] = _net_change(e.fd, true, e.generation, flags); n += 1 }
	if arm_write { changes[n] = _net_change(e.fd, false, e.generation, flags); n += 1 }
	receipts: [2]kq.KEvent
	got: c.int
	kerr: posix.Errno
	// A zero timeout makes this call return after the receipts, never wait for readiness, while holding r.mu.
	no_wait := posix.timespec{}
	// EINTR may land after some changes were applied. Re-submitting the list is safe because EV_ADD is idempotent.
	for {
		got, kerr = kq.kevent(r.kqfd, changes[:n], receipts[:n], &no_wait)
		if kerr != .EINTR { break }
	}
	// Mark each submitted knote as possibly present before the syscall. If kevent is interrupted
	// or a batch partially fails, release will still attempt EV_DELETE for every change; deleting
	// an absent knote is harmless. This avoids losing track of a successful sibling receipt.
	if arm_read { e.read_registered = true }
	if arm_write { e.write_registered = true }
	ok := kerr == .NONE && int(got) == n
	if ok {
		for i in 0..<n {
			rc := receipts[i]
			if .Error not_in rc.flags || rc.data != 0 { ok = false }
		}
	}
	if !ok { return .IO }
	return .None
}

// Caller holds r.mu. Deletes the knote for one direction when it may still exist. The flag is
// cleared only after the knote has been removed or consumed, so a registered flag never hides a
// live knote.
@(private) _net_unregister_locked :: proc(r: ^Net_Runtime, e: ^Net_Entry, read: bool) {
	registered := &e.write_registered
	if read { registered = &e.read_registered }
	if !registered^ { return }
	registered^ = false
	// EV_DELETE returns ENOENT when the knote already fired. That result is expected and ignored.
	changes := [1]kq.KEvent{_net_change(e.fd, read, e.generation, {.Delete})}
	for {
		_, err := kq.kevent(r.kqfd, changes[:], nil, nil)
		if err == .EINTR { continue }
		break
	}
}

@(private) _net_die :: proc(r: ^Net_Runtime) {
	sync.lock(&r.mu)
	r.dead = true
	for i in 0..<len(r.entries) {
		e := &r.entries[i]
		if !e.used { continue }
		_net_wake_dir_locked(&e.read_wait, &e.read_active, .IO)
		_net_wake_dir_locked(&e.write_wait, &e.write_active, .IO)
	}
	sync.unlock(&r.mu)
}

// Socket readiness is event-driven through one-shot knotes. The one-second timeout is only a
// shutdown watchdog: if EVFILT_USER triggering fails, net_shutdown still cannot join forever.
// A delivered knote is gone, so its registered flag is cleared to match. A stale event can wake
// a newer waiter early; that wake is benign because callers retry their syscall until EAGAIN.
@(private) net_reactor :: proc(t: ^thread.Thread) {
	r := cast(^Net_Runtime)t.data
	context.logger = r.logger
	log.debug("weave/net: kqueue reactor started")
	defer log.debug("weave/net: kqueue reactor stopped")
	events: [128]kq.KEvent
	shutdown_watchdog := posix.timespec{tv_sec = 1}
	for {
		n, errno := kq.kevent(r.kqfd, nil, events[:], &shutdown_watchdog)
		if errno == .EINTR { continue }
		if errno != .NONE {
			log.errorf("weave/net: kevent failed: %v; reactor stopping", errno)
			_net_die(r)
			return
		}
		if n == 0 {
			sync.lock(&r.mu)
			stop := r.stopping
			sync.unlock(&r.mu)
			if stop { return }
			continue
		}
		for i in 0..<int(n) {
			ev := events[i]
			if ev.filter == .User {
				sync.lock(&r.mu)
				stop := r.stopping
				sync.unlock(&r.mu)
				if stop { return }
				continue
			}
			gen := u64(uintptr(ev.udata))
			sync.lock(&r.mu)
			if e := _net_find_locked(r, gen); e != nil && uintptr(e.fd) == ev.ident {
				if ev.filter == .Read {
					e.read_registered = false
					_net_wake_dir_locked(&e.read_wait, &e.read_active, .None)
				} else if ev.filter == .Write {
					e.write_registered = false
					_net_wake_dir_locked(&e.write_wait, &e.write_active, .None)
				}
			}
			sync.unlock(&r.mu)
		}
	}
}
