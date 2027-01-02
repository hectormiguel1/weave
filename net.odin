#+build linux

package weave

import "base:runtime"
import "core:log"
import stdnet "core:net"
import "core:sync"
import "core:thread"
import "core:sys/linux"

@(private) Socket_Fd :: linux.Fd

// Net_Entry.state bit layout (atomic):
//   bit 0:      NET_STATE_OPEN (1 while entry is live and accepting new operations)
//   bits 1..63: in-flight nonblocking syscall refcount (each pin adds NET_STATE_REF)
// An entry's fd and generation are immutable while OPEN is set or in-flight > 0.
// close() clears OPEN under e.mu and waits for in-flight to reach 0 before closing fd
// and recycling the slot, so a descriptor can never be closed or reused mid-syscall.
NET_STATE_OPEN :: u64(1) << 0
NET_STATE_REF  :: u64(1) << 1

Net_Runtime :: struct {
	table_mu:   sync.Mutex, // protects free_slots, free_count, sequence
	epoll:      linux.Fd,
	wake:       linux.Fd,
	thread:     ^thread.Thread,
	stopping:   bool, // atomic
	dead:       bool, // atomic; the reactor exited after an epoll_wait failure; waits fail with .IO
	entries:    []Net_Entry, // indexed by slot; stable for the runtime's lifetime
	free_slots: []u32, // stack of unused slots
	free_count: int,
	sequence:   u64, // last issued sequence number
	logger:     runtime.Logger,
}

// Aligned to 64 bytes so adjacent sockets do not share cache lines across workers.
// Sockets are registered once in epoll with EPOLLET on their first wait. The reactor
// increments read_seq / write_seq under e.mu on every edge, and callers snapshot the
// sequence before a syscall and recheck it under e.mu before parking, eliminating both
// per-wait epoll_ctl(.MOD) syscalls and lost wakeups.
Net_Entry :: struct #align(64) {
	state:        u64,      // atomic: OPEN bit + in-flight refcount
	generation:   u64,      // immutable while OPEN or in-flight > 0
	fd:           linux.Fd, // immutable while OPEN or in-flight > 0
	read_seq:     u64,      // atomic; bumped by net_reactor on read/err/hup edge
	write_seq:    u64,      // atomic; bumped by net_reactor on write/err/hup edge
	mu:           sync.Mutex,
	registered:   bool,     // fd is registered in epoll with EPOLLET
	read_active, write_active: bool,
	read_wait, write_wait: Wait_Token,
}

@(private) _net_open_reactor :: proc(r: ^Net_Runtime) -> Error {
	epfd, errno := linux.epoll_create1({.FDCLOEXEC})
	if errno != .NONE {
		log.errorf("weave/net: epoll_create1 failed: %v", errno)
		return .IO
	}
	r.epoll = epfd
	wake_fd: linux.Fd
	wake_fd, errno = linux.eventfd(0, {.CLOEXEC, .NONBLOCK})
	if errno != .NONE {
		log.errorf("weave/net: wake eventfd failed: %v", errno)
		linux.close(r.epoll)
		return .IO
	}
	r.wake = wake_fd
	wev := linux.EPoll_Event{events = {.IN}, data = {u64 = 0}}
	if err := linux.epoll_ctl(r.epoll, .ADD, r.wake, &wev); err != .NONE {
		log.errorf("weave/net: epoll_ctl wake ADD failed: %v", err)
		linux.close(r.wake)
		linux.close(r.epoll)
		return .IO
	}
	return .None
}

@(private) _net_close_reactor :: proc(r: ^Net_Runtime) {
	linux.close(r.wake)
	linux.close(r.epoll)
}

@(private) _net_close_entries :: proc(r: ^Net_Runtime) {
	closed := 0
	for &e in r.entries {
		if (sync.atomic_load_explicit(&e.state, .Acquire) & NET_STATE_OPEN) != 0 {
			linux.close(e.fd)
			closed += 1
		}
	}
	if closed > 0 { log.debugf("weave/net: closed %d leaked socket(s) on shutdown", closed) }
}

@(private) _net_signal :: proc(r: ^Net_Runtime) {
	one: [8]u8 = {1,0,0,0,0,0,0,0}
	_, _ = linux.write(r.wake, one[:])
}

// Lock-free pin of a live entry for one nonblocking syscall. Prevents close() from
// closing or recycling fd until the matching _net_unpin(e).
@(private) _net_pin :: proc(r: ^Net_Runtime, fd: linux.Fd, gen: u64) -> ^Net_Entry {
	e := _net_slot(r, gen)
	if e == nil { return nil }
	for {
		s := sync.atomic_load_explicit(&e.state, .Acquire)
		if (s & NET_STATE_OPEN) == 0 { return nil }
		if _, ok := sync.atomic_compare_exchange_weak_explicit(&e.state, s, s + NET_STATE_REF, .Acquire, .Relaxed); ok {
			if e.generation == gen && e.fd == fd { return e }
			_ = sync.atomic_sub_explicit(&e.state, NET_STATE_REF, .Release)
			return nil
		}
	}
}

@(private) _net_unpin :: proc(e: ^Net_Entry) {
	_ = sync.atomic_sub_explicit(&e.state, NET_STATE_REF, .Release)
}

// Caller holds e.mu. Valid only when open and both generation and descriptor match.
@(private) _net_entry_open_locked :: proc(e: ^Net_Entry, fd: linux.Fd, gen: u64) -> bool {
	return (sync.atomic_load_explicit(&e.state, .Acquire) & NET_STATE_OPEN) != 0 && e.generation == gen && e.fd == fd
}

// Allocates a free slot and publishes the entry as open.
@(private) _net_track :: proc(r: ^Net_Runtime, fd: linux.Fd) -> (u64, Error) {
	sync.lock(&r.table_mu)
	slot, gen, err := _net_alloc_slot_locked(r)
	sync.unlock(&r.table_mu)
	if err != .None { return 0, err }

	e := &r.entries[slot]
	sync.lock(&e.mu)
	e.fd = fd
	e.generation = gen
	e.registered = false
	e.read_active = false
	e.write_active = false
	e.read_wait = {}
	e.write_wait = {}
	sync.atomic_store_explicit(&e.read_seq, 0, .Relaxed)
	sync.atomic_store_explicit(&e.write_seq, 0, .Relaxed)
	sync.atomic_store_explicit(&e.state, NET_STATE_OPEN, .Release)
	sync.unlock(&e.mu)
	return gen, .None
}

// Caller holds e.mu. Registers the descriptor once with edge-triggered readiness for both
// directions. Subsequent waits need no epoll_ctl syscall.
@(private) _net_arm_et_locked :: proc(r: ^Net_Runtime, e: ^Net_Entry) -> Error {
	if e.registered { return .None }
	ev := linux.EPoll_Event{
		events = {.IN, .OUT, .RDHUP, .ERR, .HUP, .ET},
		data   = {u64 = e.generation},
	}
	if linux.epoll_ctl(r.epoll, .ADD, e.fd, &ev) != .NONE { return .IO }
	e.registered = true
	return .None
}

@(private) _net_is_parked :: proc(r: ^Net_Runtime, fd: linux.Fd, gen: u64, read: bool) -> bool {
	e := _net_slot(r, gen) if r != nil else nil
	if e == nil { return false }
	sync.guard(&e.mu)
	return _net_entry_open_locked(e, fd, gen) && (read ? e.read_active : e.write_active)
}

// Parks the calling task until the handle's fd is ready in the given direction, the deadline
// passes, the task is cancelled, or the handle is closed. Returns (parked, .None) when the fd
// may be ready so the caller must retry its syscall.
@(private)
_net_wait :: proc(
	r: ^Net_Runtime, fd: linux.Fd, gen: u64, read: bool, seq: u64, deadline_ns: i64,
) -> (parked: bool, err: Error) {
	e := _net_slot(r, gen)
	if e == nil { return false, .Closed }

	// Lock-free fast path: if an EPOLLET edge already arrived since seq was snapshotted
	// before the syscall, retry immediately without acquiring scheduler or entry locks.
	edges := read ? &e.read_seq : &e.write_seq
	if sync.atomic_load_explicit(edges, .Acquire) != seq { return false, .None }
	reason: Wait_Reason = read ? .Socket_Read : .Socket_Write
	w := wait_begin(current_task(), reason = reason, deadline = deadline_ns) or_return
	armed := false
	defer if !armed { wait_abort(w) }
	active := read ? &e.read_active : &e.write_active
	token := read ? &e.read_wait : &e.write_wait
	{
		arming := false
		defer if arming && err != .None {
			log.debugf("weave/net: epoll arm failed for fd=%d gen=%d", fd, gen)
		}
		sync.guard(&e.mu)
		if sync.atomic_load_explicit(&r.dead, .Acquire) { return false, .IO }
		if !_net_entry_open_locked(e, fd, gen) { return false, .Closed }
		if active^ { return false, .Busy }
		if e.registered && sync.atomic_load_explicit(edges, .Acquire) != seq { return false, .None }
		// The reactor takes e.mu before advancing either edge sequence or consuming a waiter.
		arming = true
		_net_arm_et_locked(r, e) or_return
		active^, token^ = true, w
	}
	armed = true
	outcome := wait_park(w)
	// On readiness the reactor already cleared our token.
	if outcome == .None { return true, .None }
	sync.guard(&e.mu)
	if !_net_entry_open_locked(e, fd, gen) {
		if outcome == .Cancelled || outcome == .Deadline { return true, outcome }
		return true, .Closed
	}
	if token^ == w { active^, token^ = false, {} }
	return true, outcome
}

// Readiness and reactor failure both detach waiters under the entry
// lock. Scheduler callbacks must run after the lock is released.
@(private) _net_notify :: proc(e: ^Net_Entry, gen: u64, read, write: bool, outcome: Error) {
	rw, ww: Wait_Token
	{
		sync.guard(&e.mu)
		if sync.atomic_load_explicit(&e.state, .Acquire) & NET_STATE_OPEN == 0 { return }
		if outcome == .None && e.generation != gen { return }
		if read {
			if outcome == .None { sync.atomic_store_explicit(&e.read_seq, e.read_seq + 1, .Release) }
			if e.read_active { rw, e.read_wait, e.read_active = e.read_wait, {}, false }
		}
		if write {
			if outcome == .None { sync.atomic_store_explicit(&e.write_seq, e.write_seq + 1, .Release) }
			if e.write_active { ww, e.write_wait, e.write_active = e.write_wait, {}, false }
		}
	}
	if rw.task.slot != 0 { wait_wake(rw, outcome) }
	if ww.task.slot != 0 { wait_wake(ww, outcome) }
}

@(private) _net_die :: proc(r: ^Net_Runtime) {
	sync.atomic_store_explicit(&r.dead, true, .Release)
	for &e in r.entries { _net_notify(&e, 0, true, true, .IO) }
}

@(private) net_reactor :: proc(t: ^thread.Thread) {
	r := cast(^Net_Runtime)t.data
	context.logger = r.logger
	log.debug("weave/net: epoll reactor started")
	defer log.debug("weave/net: epoll reactor stopped")
	events: [256]linux.EPoll_Event
	for {
		n, errno := linux.epoll_wait(r.epoll, &events[0], len(events), -1)
		if errno == .EINTR { continue }
		if errno != .NONE {
			log.errorf("weave/net: epoll_wait failed: %v; reactor stopping", errno)
			_net_die(r)
			return
		}
		for i in 0..<int(n) {
			gen := events[i].data.u64
			if gen == 0 {
				buf: [8]u8
				_, _ = linux.read(r.wake, buf[:])
				if sync.atomic_load_explicit(&r.stopping, .Acquire) { return }
				continue
			}
			ev := events[i].events
			e := _net_slot(r, gen)
			if e == nil { continue }
			read := (ev & {.IN, .RDHUP, .ERR, .HUP}) != {}
			write := (ev & {.OUT, .ERR, .HUP}) != {}
			_net_notify(e, gen, read, write, .None)
		}
	}
}

_net_address :: proc(ep: stdnet.Endpoint) -> (linux.Sock_Addr_Any, Error) {
	a: linux.Sock_Addr_Any
	if ep.port < 0 || ep.port > 65535 { return a, .Invalid }
	switch x in ep.address {
	case stdnet.IP4_Address:
		a.ipv4 = linux.Sock_Addr_In{sin_family=.INET, sin_port=u16be(ep.port), sin_addr=([4]u8)(x)}
		return a, .None
	case stdnet.IP6_Address:
		a.ipv6 = linux.Sock_Addr_In6{sin6_family=.INET6, sin6_port=u16be(ep.port), sin6_addr=transmute([16]u8)x}
		return a, .None
	}
	return a, .Invalid
}

_net_endpoint :: proc(a: linux.Sock_Addr_Any) -> stdnet.Endpoint {
	if a.family == .INET { return {address=stdnet.IP4_Address(a.ipv4.sin_addr), port=int(a.ipv4.sin_port)} }
	return {address=stdnet.IP6_Address(transmute([8]u16be)a.ipv6.sin6_addr), port=int(a.ipv6.sin6_port)}
}


@(private) Net_Sockaddr :: linux.Sock_Addr_Any
@(private) _net_close_fd :: proc(fd: Socket_Fd) { linux.close(fd) }

@(private) _net_open :: proc(a: ^Net_Sockaddr, tcp, bind: bool, reuse := false) -> (Socket_Fd, Error) {
	fd, err := linux.socket(a.family, tcp ? .STREAM : .DGRAM, {.NONBLOCK, .CLOEXEC}, tcp ? .TCP : .UDP)
	if err != .NONE {
		log.debugf("weave/net: socket failed (tcp=%v): %v", tcp, err)
		return {}, .IO
	}
	if bind {
		if reuse { _ = stdnet.set_option(stdnet.TCP_Socket(fd), .Reuse_Address, true) }
		if berr := linux.bind(fd, a); berr != .NONE {
			log.debugf("weave/net: bind failed (fd=%d tcp=%v): %v", fd, tcp, berr)
			linux.close(fd)
			return {}, .IO
		}
		if tcp {
			if lerr := linux.listen(fd, 256); lerr != .NONE {
				log.debugf("weave/net: listen failed (fd=%d): %v", fd, lerr)
				linux.close(fd)
				return {}, .IO
			}
		}
	}
	return fd, .None
}

@(private) _net_try :: proc(
	fd: Socket_Fd, $op: Net_Op, buf: []byte, a: ^Net_Sockaddr, resumed: bool,
) -> (int, Net_Step) {
	n: int
	err: linux.Errno
	switch op {
	case .Receive: n, err = linux.recv(fd, buf, {})
	case .Send: n, err = linux.send(fd, buf, {.NOSIGNAL})
	case .Receive_From: n, err = linux.recvfrom(fd, buf, {}, a)
	case .Send_To: n, err = linux.sendto(fd, buf, {}, a)
	case .Accept:
		child, errno := linux.accept(fd, a, {.NONBLOCK, .CLOEXEC})
		n, err = int(child), errno
	case .Connect:
		// A zero SO_ERROR alone does not prove connection. Retry connect after each wake.
		if resumed {
			code: i32
			_, e := linux.getsockopt_base(fd, int(linux.Socket_API_Level.SOCKET), linux.Socket_Option.ERROR, &code)
			if e != .NONE || code != 0 {
				log.debugf("weave/net: connect failed (fd=%d getsockopt=%v so_error=%d)", fd, e, code)
				return 0, .Failed
			}
		}
		err = linux.connect(fd, a)
		if err == .EISCONN { return 0, .Done }
		if err == .EINTR || err == .EINPROGRESS || err == .EALREADY { return 0, .Wait }
		if err != .NONE {
			log.debugf("weave/net: connect failed (fd=%d): %v", fd, err)
			return 0, .Failed
		}
	}
	if err == .NONE { return n, .Done }
	if err == .EINTR { return 0, .Retry }
	if err == .EAGAIN || err == .EWOULDBLOCK { return 0, .Wait }
	log.debugf("weave/net: %v failed (fd=%d): %v", op, fd, err)
	return 0, .Failed
}

// Closes the descriptor and wakes any parked waiters with .Closed. Clearing OPEN under e.mu
// prevents new pins and epoll registrations; waiting for in-flight pins to drain ensures the
// descriptor cannot be closed or reused while another worker is still inside a syscall on it.
// A handle from another runtime, or a stale handle, is a no-op.
_net_close :: proc(owner: u64, fd: linux.Fd, gen: u64) {
	r, err := _net_scope(owner)
	if err != .None { return }
	_net_retire(r, fd, gen, true)
}

// Shared with transient pipe registrations. Even a stale socket handle can
// briefly pin a reused slot while comparing generations. Drain those pins
// before recycling the slot whether or not the reactor owns the descriptor.
@(private) _net_retire :: proc(r: ^Net_Runtime, fd: linux.Fd, gen: u64, close_fd: bool) {
	e := _net_slot(r, gen)
	if e == nil { return }

	sync.lock(&e.mu)
	if !_net_entry_open_locked(e, fd, gen) {
		sync.unlock(&e.mu)
		return
	}
	prev := sync.atomic_and_explicit(&e.state, ~NET_STATE_OPEN, .Acq_Rel)
	rw, ra := e.read_wait, e.read_active
	ww, wa := e.write_wait, e.write_active
	e.read_wait, e.read_active = {}, false
	e.write_wait, e.write_active = {}, false
	was_registered := e.registered
	e.registered = false
	sync.unlock(&e.mu)

	if was_registered {
		_ = linux.epoll_ctl(r.epoll, .DEL, fd, nil)
	}
	if (prev & ~NET_STATE_OPEN) != 0 {
		for sync.atomic_load_explicit(&e.state, .Acquire) != 0 {
			sync.cpu_relax()
		}
	}
	if close_fd { linux.close(fd) }

	sync.lock(&r.table_mu)
	r.free_slots[r.free_count] = u32(gen & NET_SLOT_MASK)
	r.free_count += 1
	sync.unlock(&r.table_mu)

	if ra { _ = wait_wake(rw, .Closed) }
	if wa { _ = wait_wake(ww, .Closed) }
}

_net_local :: proc(owner: u64, fd: linux.Fd, gen: u64) -> (ep: stdnet.Endpoint, err: Error) {
	r := _net_scope(owner) or_return
	e := _net_pin(r, fd, gen)
	if e == nil { return {}, .Closed }
	a: linux.Sock_Addr_Any
	errno := linux.getsockname(fd, &a)
	_net_unpin(e)
	if errno != .NONE {
		log.debugf("weave/net: getsockname failed (fd=%d): %v", fd, errno)
		return {}, .IO
	}
	return _net_endpoint(a), .None
}
