package weave

import "core:net"
import "core:sync"
import "core:testing"
import "core:time"

Integration_Deadline_Probe :: struct { reader_started: int, sock: TCP_Socket }
Integration_Borrowed_Probe :: struct { started: int, gate: sync.Sema, bytes: [8]u8 }

integration_deadline_reader :: proc(probe: ^Integration_Deadline_Probe) -> (int, Error) {
	if err := set_deadline_ns(deadline_after(30 * time.Millisecond)); err != .None { return 0, err }
	sync.atomic_store(&probe.reader_started, 1)
	buf: [1]u8
	return recv(probe.sock, buf[:])
}

integration_deadline_progress :: proc() -> (int, Error) {
	if err := sleep(2 * time.Millisecond); err != .None { return 0, err }
	return 42, .None
}

integration_borrowed_job :: proc(probe: ^Integration_Borrowed_Probe) -> int {
	sync.atomic_store(&probe.started, 1)
	sync.sema_wait(&probe.gate)
	probe.bytes[0] = 0x5a
	return 42
}

integration_borrowed_caller :: proc(probe: ^Integration_Borrowed_Probe) -> (int, Error) {
	return blocking(integration_borrowed_job, probe)
}

integration_deadline_cancel_and_drain :: proc() -> Error {
	listener, err := listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if err != .None { return err }
	defer close(listener)
	endpoint, endpoint_err := local_endpoint(listener)
	if endpoint_err != .None { return endpoint_err }
	client, client_err := dial_tcp(endpoint)
	if client_err != .None { return client_err }
	defer close(client)
	server, _, accept_err := accept(listener)
	if accept_err != .None { return accept_err }
	defer close(server)

	probe := Integration_Deadline_Probe{sock = server}
	reader := async(integration_deadline_reader, &probe)
	if reader.failed { return reader.ready_error }
	// Let the child enter recv before launching unrelated timer work.
	reader_start_deadline := deadline_after(time.Second)
	for sync.atomic_load(&probe.reader_started) == 0 {
		if deadline_expired(reader_start_deadline) {
			_ = cancel_and_join(reader)
			return .Deadline
		}
		yield()
	}

	progress := async(integration_deadline_progress)
	progress_value, progress_err := await_until(progress, deadline_after(time.Second))
	if progress_err != .None || progress_value != 42 {
		_ = cancel_and_join(progress)
		_ = cancel_and_join(reader)
		return .Invalid
	}
	_, read_err := await_until(reader, deadline_after(time.Second))
	// If await_until hit its own watchdog, this cancels and joins the still-live
	// reader before the stack probe or its socket can go out of scope. If the
	// reader completed with its expected .Deadline, the handle is already consumed.
	_ = cancel_and_join(reader)
	if read_err != .Deadline { return .Invalid }

	borrowed: Integration_Borrowed_Probe
	busy := async(integration_borrowed_caller, &borrowed)
	if busy.failed { return busy.ready_error }
	job_start_deadline := deadline_after(2 * time.Second)
	for sync.atomic_load(&borrowed.started) == 0 {
		if deadline_expired(job_start_deadline) {
			sync.sema_post(&borrowed.gate)
			_ = cancel_and_join(busy)
			return .Deadline
		}
		if sleep_err := sleep(time.Millisecond); sleep_err != .None {
			sync.sema_post(&borrowed.gate)
			_ = cancel_and_join(busy)
			return sleep_err
		}
	}
	if cancel_err := cancel(busy); cancel_err != .None {
		sync.sema_post(&borrowed.gate)
		_ = cancel_and_join(busy)
		return cancel_err
	}
	sync.sema_post(&borrowed.gate)
	value, busy_err := await(busy)
	if busy_err != .Cancelled || value != 42 || borrowed.bytes[0] != 0x5a { return .Invalid }

	// A fresh task still runs after timeout and cancellation cleanup; this also
	// exercises worker shutdown with no outstanding socket or pool job.
	post := async(integration_deadline_progress)
	post_value, post_err := await_until(post, deadline_after(time.Second))
	if post_err != .None || post_value != 42 { return .Invalid }
	return .None
}

@(test)
integration_deadline_socket_and_busy_pool_cleanup :: proc(t: ^testing.T) {
	sync.mutex_lock(&run_lock)
	err := run(integration_deadline_cancel_and_drain, Options{workers = 1, max_tasks = 16, blocking_workers = 1, cpu_workers = 1, pool_capacity = 8})
	sync.mutex_unlock(&run_lock)
	testing.expect_value(t, err, Error.None)
}
