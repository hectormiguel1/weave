package weave

import "base:runtime"
import "core:log"
import stdnet "core:net"
import "core:sync"
@require import "core:thread"

// TCP_Socket and UDP_Socket are generation checked handles. Copying a handle is
// permitted; close invalidates every copy. A handle is usable only inside the runtime
// that created it, and only while its generation matches the live table entry.
TCP_Socket :: struct { runtime: u64, fd: Socket_Fd, generation: u64 }
UDP_Socket :: struct { runtime: u64, fd: Socket_Fd, generation: u64 }

NET_DEFAULT_MAX_SOCKETS :: 4096
NET_MAX_SOCKETS_LIMIT   :: 1 << 20
// generation = (sequence << NET_SLOT_BITS) | slot. The sequence starts at 1, so a generation is never 0.
NET_SLOT_BITS           :: 20
NET_SLOT_MASK           :: (u64(1) << NET_SLOT_BITS) - 1

NET_SEND_CHUNK :: 64 << 10

Net_Runtimes :: map[u64]^Net_Runtime
net_mu: sync.Mutex
net_runtimes: Net_Runtimes
net_registry_epoch: u64 // bumped atomically on net_shutdown to invalidate worker TLS caches

@(thread_local) tls_net_id: u64
@(thread_local) tls_net_epoch: u64
@(thread_local) tls_net_rt: ^Net_Runtime

// Creates the socket table and reactor for scheduler runtime `id`. max_sockets = 0 means
// NET_DEFAULT_MAX_SOCKETS. Negative values and values above NET_MAX_SOCKETS_LIMIT are .Invalid.
net_init :: proc(id: u64, max_sockets: int = 0) -> Error {
	n := max_sockets
	if n == 0 { n = NET_DEFAULT_MAX_SOCKETS }
	if n < 0 || n > NET_MAX_SOCKETS_LIMIT {
		log.debugf("weave/net: invalid max_sockets=%d for runtime %d", max_sockets, id)
		return .Invalid
	}
	sync.lock(&net_mu)
	if _, ok := net_runtimes[id]; ok {
		sync.unlock(&net_mu)
		return .None
	}
	heap := runtime.heap_allocator()
	r, alloc_err := new(Net_Runtime, heap)
	if alloc_err != nil {
		sync.unlock(&net_mu)
		log.errorf("weave/net: failed to allocate Net_Runtime for runtime %d: %v", id, alloc_err)
		return .Out_Of_Memory
	}
	r.entries, alloc_err = make([]Net_Entry, n, heap)
	if alloc_err != nil {
		sync.unlock(&net_mu)
		log.errorf("weave/net: failed to allocate %d socket entries for runtime %d: %v", n, id, alloc_err)
		free(r, heap)
		return .Out_Of_Memory
	}
	r.free_slots, alloc_err = make([]u32, n, heap)
	if alloc_err != nil {
		sync.unlock(&net_mu)
		log.errorf("weave/net: failed to allocate %d free slots for runtime %d: %v", n, id, alloc_err)
		delete(r.entries, heap)
		free(r, heap)
		return .Out_Of_Memory
	}
	for i in 0..<n { r.free_slots[i] = u32(n - 1 - i) }
	r.free_count = n
	when ODIN_OS == .Windows {
		win.ensure_winsock_initialized()
	} else {
		r.logger = context.logger
		sync.unlock(&net_mu)
		if err := _net_open_reactor(r); err != .None {
			_net_free_table(r)
			return err
		}
		sync.lock(&net_mu)
		if _, ok := net_runtimes[id]; ok {
			sync.unlock(&net_mu)
			_net_close_reactor(r)
			_net_free_table(r)
			return .None
		}
		r.thread = thread.create(net_reactor)
		if r.thread == nil {
			sync.unlock(&net_mu)
			log.errorf("weave/net: failed to create reactor thread for runtime %d", id)
			_net_close_reactor(r)
			_net_free_table(r)
			return .Out_Of_Memory
		}
		r.thread.data = r
	}
	if net_runtimes == nil { net_runtimes = make(Net_Runtimes, heap) }
	net_runtimes[id] = r
	when ODIN_OS != .Windows { thread.start(r.thread) }
	sync.unlock(&net_mu)
	log.debugf("weave/net: initialized runtime %d (max_sockets=%d)", id, n)
	return .None
}

@(private) _net_free_table :: proc(r: ^Net_Runtime) {
	heap := runtime.heap_allocator()
	delete(r.entries, heap)
	delete(r.free_slots, heap)
	free(r, heap)
}

// Stops the reactor, closes every socket still tracked by the runtime, and frees its table.
// Called after the runtime's workers have joined, so no task is parked on these sockets.
net_shutdown :: proc(id: u64) {
	r: ^Net_Runtime
	{
		sync.guard(&net_mu)
		ok: bool
		r, ok = net_runtimes[id]
		if !ok { return }
		delete_key(&net_runtimes, id)
		_ = sync.atomic_add_explicit(&net_registry_epoch, 1, .Release)
		if tls_net_id == id { tls_net_rt = nil; tls_net_id = 0 }
	}
	when ODIN_OS != .Windows {
		when ODIN_OS == .Linux {
			sync.atomic_store_explicit(&r.stopping, true, .Release)
		} else {
			sync.lock(&r.mu)
			r.stopping = true
			sync.unlock(&r.mu)
		}
		_net_signal(r)
		thread.join(r.thread)
		thread.destroy(r.thread)
		_net_close_reactor(r)
	}
	_net_close_entries(r)
	_net_free_table(r)
	log.debugf("weave/net: shutdown complete for runtime %d", id)
}

// A worker may cache its runtime through the last task. The epoch
// invalidates any saved table pointer when a runtime is retired.
@(private) _net_runtime :: proc(id: u64) -> ^Net_Runtime {
	epoch := sync.atomic_load_explicit(&net_registry_epoch, .Acquire)
	if tls_net_rt != nil && tls_net_id == id && tls_net_epoch == epoch { return tls_net_rt }
	sync.guard(&net_mu)
	epoch = sync.atomic_load_explicit(&net_registry_epoch, .Acquire)
	r, ok := net_runtimes[id]
	if !ok {
		if tls_net_id == id { tls_net_rt = nil; tls_net_id = 0 }
		return nil
	}
	tls_net_id, tls_net_epoch, tls_net_rt = id, epoch, r
	return r
}

// The table entry a generation names, or nil for a zero or out-of-range generation.
// Whether that entry is still live for the generation is the caller's check.
@(private) _net_slot :: proc(r: ^Net_Runtime, gen: u64) -> ^Net_Entry {
	slot := gen & NET_SLOT_MASK
	if gen == 0 || slot >= u64(len(r.entries)) { return nil }
	return &r.entries[slot]
}

// Resolves the calling task's runtime and checks that the handle belongs to it.
@(private) _net_scope :: proc(owner: u64) -> (^Net_Runtime, Error) {
	cur := runtime_id()
	if cur == 0 { return nil, .No_Scope }
	if owner != cur { return nil, .Invalid }
	r := _net_runtime(cur)
	if r == nil { return nil, .No_Scope }
	return r, .None
}

@(private) _net_alloc_slot_locked :: proc(r: ^Net_Runtime) -> (slot: u32, gen: u64, err: Error) {
	if r.free_count == 0 { return 0, 0, .Capacity }
	if r.sequence >= (u64(1) << (64 - NET_SLOT_BITS)) - 1 { return 0, 0, .Capacity }
	r.free_count -= 1
	slot = r.free_slots[r.free_count]
	r.sequence += 1
	gen = (r.sequence << NET_SLOT_BITS) | u64(slot)
	return slot, gen, .None
}

close :: proc { _net_close_tcp, _net_close_udp }
_net_close_tcp :: proc(sock: TCP_Socket) { _net_close(sock.runtime, sock.fd, sock.generation) }
_net_close_udp :: proc(sock: UDP_Socket) { _net_close(sock.runtime, sock.fd, sock.generation) }

local_endpoint :: proc { _net_local_tcp, _net_local_udp }
_net_local_tcp :: proc(sock: TCP_Socket) -> (stdnet.Endpoint, Error) {
	return _net_local(sock.runtime, sock.fd, sock.generation)
}
_net_local_udp :: proc(sock: UDP_Socket) -> (stdnet.Endpoint, Error) {
	return _net_local(sock.runtime, sock.fd, sock.generation)
}

when ODIN_OS != .Linux {
	@(private) _net_is_parked :: proc(r: ^Net_Runtime, fd: Socket_Fd, gen: u64, read: bool) -> bool {
		if r == nil { return false }
		sync.guard(&r.mu)
		e := _net_entry_locked(r, fd, gen)
		return e != nil && (read ? e.read_active : e.write_active)
	}

	@(private) _net_wake_dir_locked :: proc(w: ^Wait_Token, active: ^bool, outcome: Error) {
		if active^ && w.task.runtime != 0 { _ = wait_wake(w^, outcome) }
		w^, active^ = {}, false
	}

	// Keep cancellation and the timer outside the socket table lock. Darwin
	// arms a one-shot knote. Windows keeps ownership across poll ticks.
	@(private) _net_wait :: proc(r: ^Net_Runtime, fd: Socket_Fd, gen: u64, read: bool, deadline_ns: i64) -> Error {
		deadline := deadline_ns
		when ODIN_OS == .Windows { deadline = earlier_deadline(deadline, deadline_after(NET_RETRY_INTERVAL)) }
		reason: Wait_Reason = read ? .Socket_Read : .Socket_Write
		// A Windows retry tick is a normal wake. Task and operation deadlines still win ties.
		on_timer := deadline == deadline_ns ? Error.Deadline : Error.None
		w := wait_begin(current_task(), reason = reason, deadline = deadline, on_timer = on_timer) or_return
		armed := false
		defer if !armed { wait_abort(w) }
		{
			sync.guard(&r.mu)
			when ODIN_OS == .Darwin { if r.dead { return .IO } }
			e := _net_entry_locked(r, fd, gen)
			if e == nil || r.stopping { return .Closed }
			token := read ? &e.read_wait : &e.write_wait
			when ODIN_OS == .Windows {
				_net_direction_locked(e, read, true) or_return
				token^ = w
			} else {
				active := read ? &e.read_active : &e.write_active
				if active^ { return .Busy }
				active^, token^ = true, w
				if err := _net_arm_locked(r, e); err != .None {
					active^, token^ = false, {}
					_net_unregister_locked(r, e, read)
					return err
				}
			}
		}
		armed = true
		outcome := wait_park(w)
		{
			sync.guard(&r.mu)
			e := _net_entry_locked(r, fd, gen)
			if e == nil {
				if outcome == .Cancelled || (ODIN_OS == .Darwin && outcome == .Deadline) { return outcome }
				return .Closed
			}
			token := read ? &e.read_wait : &e.write_wait
			if token^ == w {
				token^ = {}
				when ODIN_OS == .Darwin {
					if read { e.read_active = false } else { e.write_active = false }
					_net_unregister_locked(r, e, read)
				}
			}
		}
		return outcome
	}

	// These backends hold r.mu across table lookups and slot changes.
	// Linux pins each socket independently and has its own slot helpers.
	@(private) _net_find_locked :: proc(r: ^Net_Runtime, gen: u64) -> ^Net_Entry {
		e := _net_slot(r, gen)
		if e == nil || !e.used || e.generation != gen { return nil }
		return e
	}

	@(private) _net_entry_locked :: proc(r: ^Net_Runtime, fd: Socket_Fd, gen: u64) -> ^Net_Entry {
		e := _net_find_locked(r, gen)
		if e == nil || e.fd != fd { return nil }
		return e
	}

	@(private) _net_track_locked :: proc(r: ^Net_Runtime, fd: Socket_Fd) -> (gen: u64, err: Error) {
		if r.stopping { return 0, .Closed }
		slot: u32
		slot, gen = _net_alloc_slot_locked(r) or_return
		r.entries[slot] = Net_Entry{fd = fd, generation = gen, used = true}
		return gen, .None
	}

	@(private) _net_free_locked :: proc(r: ^Net_Runtime, e: ^Net_Entry) {
		when ODIN_OS == .Darwin {
			_net_unregister_locked(r, e, true)
			_net_unregister_locked(r, e, false)
		}
		slot := e.generation & NET_SLOT_MASK
		e^ = {}
		r.free_slots[r.free_count] = u32(slot)
		r.free_count += 1
	}

	@(private) _net_track :: proc(r: ^Net_Runtime, fd: Socket_Fd) -> (u64, Error) {
		sync.guard(&r.mu)
		return _net_track_locked(r, fd)
	}

	// Drop any kqueue registrations before another thread can reuse the descriptor.
	@(private) _net_retire :: proc(r: ^Net_Runtime, fd: Socket_Fd, gen: u64, close_fd: bool) {
		sync.guard(&r.mu)
		e := _net_entry_locked(r, fd, gen)
		if e == nil { return }
		_net_wake_dir_locked(&e.read_wait, &e.read_active, .Closed)
		_net_wake_dir_locked(&e.write_wait, &e.write_active, .Closed)
		_net_free_locked(r, e)
		if close_fd { _net_close_fd(fd) }
	}

	@(private) _net_close_tracked :: proc(owner: u64, fd: Socket_Fd, gen: u64) {
		r, err := _net_scope(owner)
		if err != .None { return }
		_net_retire(r, fd, gen, true)
	}
}
