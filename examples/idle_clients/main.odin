package main

// Keeps 10,000 loopback TCP connections open with one Weave worker. Every
// server-side reader parks in recv while the clients stay idle, then all clients
// send a one-byte challenge in one burst and verify their echoed byte.

import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:sys/linux"
import "core:time"
import w "../.."

Idle_Context :: struct {
	listener: w.TCP_Socket,
	accepted: []w.TCP_Socket,
	count: int,
}

Idle_Snapshot_Context :: struct {
	runtime: u64,
	tasks: []w.Task_Info,
	expected: int,
}

IDLE_CLIENT_LIMIT :: (1_048_576 - 32) / 2

idle_count: int

accept_all :: proc(ctx: ^Idle_Context) -> (int, w.Error) {
	for i in 0..<ctx.count {
		sock, _, err := w.accept(ctx.listener)
		if err != .None { return i, err }
		ctx.accepted[i] = sock
	}
	return ctx.count, .None
}

echo_once :: proc(sock: w.TCP_Socket) -> (int, w.Error) {
	buf: [1]u8
	n, err := w.recv(sock, buf[:])
	if err != .None { return 0, err }
	if n != 1 { return 0, .IO }
	if _, err = w.send_all(sock, buf[:n]); err != .None { return 0, err }
	return n, .None
}

wait_for_parked_readers :: proc(ctx: ^Idle_Snapshot_Context) -> (int, w.Error) {
	for {
		info, err := w.runtime_snapshot(ctx.runtime, ctx.tasks)
		if err != .None { return 0, err }
		parked_reads := 0
		for task in ctx.tasks[:info.written] {
			if task.status == .Parked && task.wait_reason == .Socket_Read { parked_reads += 1 }
		}
		if parked_reads == ctx.expected { return parked_reads, .None }
		if err := w.sleep(time.Millisecond); err != .None { return parked_reads, err }
	}
}

app :: proc(count: int) -> w.Error {
	if err := w.set_deadline_ns(w.deadline_after(120 * time.Second)); err != .None { return err }
	defer _ = w.set_deadline_ns(0)

	listener, err := w.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if err != .None { return err }
	defer w.close(listener)
	endpoint, endpoint_err := w.local_endpoint(listener)
	if endpoint_err != .None { return endpoint_err }

	clients, clients_err := make([]w.TCP_Socket, count)
	if clients_err != nil { return .Out_Of_Memory }
	defer delete(clients)
	defer { for &sock in clients { w.close(sock) } }
	accepted, accepted_err := make([]w.TCP_Socket, count)
	if accepted_err != nil { return .Out_Of_Memory }
	defer delete(accepted)
	defer { for &sock in accepted { w.close(sock) } }
	ctx := Idle_Context{listener = listener, accepted = accepted, count = count}
	accept_future := w.async(accept_all, &ctx)

	for i in 0..<count {
		clients[i], err = w.dial_tcp(endpoint)
		if err != .None {
			_ = w.cancel_and_join(accept_future)
			return err
		}
	}
	if _, err = w.await_until(accept_future, w.deadline_after(120 * time.Second)); err != .None {
		_ = w.cancel_and_join(accept_future)
		return err
	}

	readers, readers_err := make([]w.Future(int), count)
	if readers_err != nil {
		return .Out_Of_Memory
	}
	defer delete(readers)
	for i in 0..<count { readers[i] = w.async(echo_once, accepted[i]) }
	snapshot_tasks, snapshot_err := make([]w.Task_Info, count+16)
	if snapshot_err != nil { return .Out_Of_Memory }
	defer delete(snapshot_tasks)
	snapshot_ctx := Idle_Snapshot_Context{runtime=w.runtime_current_id(), tasks=snapshot_tasks, expected=count}
	parked_future := w.async(wait_for_parked_readers, &snapshot_ctx)
	parked, parked_err := w.await_until(parked_future, w.deadline_after(31*time.Second))
	if parked_err != .None || parked != count {
		_ = w.cancel_and_join(parked_future)
		return .Invalid
	}

	// Let the entire set remain connected and idle at once.
	if err = w.sleep(1 * time.Second); err != .None { return err }
	// Send one byte to all clients first, then verify each distinct challenge.
	for i in 0..<count {
		challenge: [1]u8 = {u8((i*73 + 19) % 251)}
		if _, err = w.send_all(clients[i], challenge[:]); err != .None { return err }
	}
	for i in 0..<count {
		response: [1]u8
		n, recv_err := w.recv(clients[i], response[:])
		expected: u8 = u8((i*73 + 19) % 251)
		if recv_err != .None { return recv_err }
		if n != 1 || response[0] != expected { return .Invalid }
	}

	for &sock in clients { w.close(sock) }
	for &sock in accepted { w.close(sock) }
	for i in 0..<count {
		read_count, read_err := w.await_until(readers[i], w.deadline_after(30 * time.Second))
		if read_err != .None || read_count != 1 { return .Invalid }
	}
	fmt.printfln("held %d parked Socket_Read tasks for 1s; sent and verified %d one-byte echoes", count, count)
	return .None
}

main :: proc() {
	count := 10_000
	if len(os.args) > 1 {
		n, ok := strconv.parse_int(os.args[1])
		if !ok || n < 1 || n > IDLE_CLIENT_LIMIT {
			fmt.eprintfln("usage: idle_clients [count 1..%d]", IDLE_CLIENT_LIMIT)
			os.exit(2)
		}
		count = n
	}
	limit: linux.RLimit
	if linux.getrlimit(.NOFILE, &limit) != .NONE || limit.cur < uint(2*count+32) {
		fmt.eprintfln("need at least %d open descriptors for %d clients; raise the process nofile limit", 2*count+32, count)
		os.exit(2)
	}
	fmt.printfln("testing %d loopback clients (fd limit %d)", count, limit.cur)
	idle_count = count
	options := w.Options{workers = 1, stack_size = 65_536, max_tasks = count + 32, max_sockets = 2*count + 32}
	if err := w.run(idle_app, options); err != .None {
		fmt.eprintln("weave error:", err)
		os.exit(1)
	}
}

idle_app :: proc() -> w.Error { return app(idle_count) }
