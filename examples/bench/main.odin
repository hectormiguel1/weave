package main

import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import w "../.."

mode: string
count: int

Ping_Args :: struct { out, back: ^w.Chan(int), rounds: int }
Server_Args :: struct { listener: w.TCP_Socket, clients: int }
Client_Args :: struct { endpoint: net.Endpoint, value: u8 }
Park_State :: struct { gate: ^w.Chan(w.Unit), resumed: int }
Park_Args :: struct { state: ^Park_State }
Load_State :: struct { stop: int } // read and written with sync.atomic_* only

TIMER_LOAD :: 64 // busy yielding tasks sharing the single worker with the timer probe
TIMER_REQUEST :: time.Millisecond
CYCLE_CHILDREN :: 8
CYCLE_WARMUP :: 10
YIELD_LIMIT :: 1_000_000
PARK_TIMEOUT :: 30 * time.Second
PARK_POLL_YIELDS :: 64
THREAD_SETTLE_POLLS :: 200 // 200 x 5 ms = 1 s for worker threads to leave /proc/self/status

ping_pong :: proc(args: Ping_Args) -> w.Error {
	for i in 0..<args.rounds {
		value, err := w.chan_recv(args.out)
		if err != .None { return err }
		if value != i { return .Invalid }
		if err = w.chan_send(args.back, value); err != .None { return err }
	}
	return .None
}

join_work :: proc(value: int) -> int { return value }

park_work :: proc(args: Park_Args) -> (int, w.Error) {
	state := args.state
	_, err := w.chan_recv(state.gate)
	if err != .Closed { return 0, err }
	state.resumed += 1
	return 1, .None
}

// Runs until the probe sets stop. Each yield is one switch through the worker.
busy_load :: proc(state: ^Load_State) {
	for sync.atomic_load(&state.stop) == 0 { w.yield() }
}

// Reads the scheduler's own task table. A child counts only when the scheduler
// reports it Parked with wait reason Channel_Receive, i.e. after chan_recv has
// registered the wait. The caller's task is Running, so it is never counted.
parked_on_gate :: proc(runtime_id: u64, infos: []w.Task_Info, want: int) -> (bool, w.Error) {
	info, err := w.runtime_snapshot(runtime_id, infos)
	if err != .None { return false, err }
	if info.written != info.tasks_in_use { return false, .Capacity }
	receiving := 0
	for entry in infos[:info.written] {
		if entry.status == .Parked && entry.wait_reason == .Channel_Receive { receiving += 1 }
	}
	return info.parked == want && receiving == want, .None
}

echo_one :: proc(sock: w.TCP_Socket) -> w.Error {
	defer w.close(sock)
	buf: [1]u8
	n, recv_err := w.recv(sock, buf[:])
	if recv_err != .None { return recv_err }
	if n != 1 { return .Invalid }
	_, send_err := w.send_all(sock, buf[:])
	return send_err
}

serve_clients :: proc(args: Server_Args) -> w.Error {
	for _ in 0..<args.clients {
		conn, _, err := w.accept(args.listener)
		if err != .None { return err }
		echo := w.async(echo_one, conn)
		if _, err = w.await(echo); err != .None { return err }
	}
	return .None
}

client_once :: proc(args: Client_Args) -> w.Error {
	sock, err := w.dial_tcp(args.endpoint)
	if err != .None { return err }
	defer w.close(sock)
	msg := []u8{args.value}
	if _, err = w.send_all(sock, msg); err != .None { return err }
	buf: [1]u8
	n, recv_err := w.recv(sock, buf[:])
	if recv_err != .None { return recv_err }
	if n != 1 || buf[0] != args.value { return .Invalid }
	return .None
}

// Sleep latency = measured sleep - requested. Signed, so an early wake shows as negative.
timer_probe :: proc(latencies: []i64) -> w.Error {
	for i in 0..<len(latencies) {
		start := time.tick_now()
		if err := w.sleep(TIMER_REQUEST); err != .None { return err }
		elapsed := time.duration_nanoseconds(time.tick_diff(start, time.tick_now()))
		latencies[i] = elapsed - i64(TIMER_REQUEST)
	}
	return .None
}

// Nearest-rank percentile over sorted values.
nearest_rank :: proc(sorted: []i64, percent: int) -> i64 {
	idx := (len(sorted) * percent + 99) / 100 - 1
	return sorted[clamp(idx, 0, len(sorted) - 1)]
}

report_timer :: proc(latencies: []i64) {
	sorted := slice.clone(latencies)
	defer delete(sorted)
	slice.sort(sorted)
	fmt.printfln("mode=timer samples=%d load_tasks=%d request_ns=%d latency_min_ns=%d latency_p50_ns=%d latency_p99_ns=%d latency_max_ns=%d",
		len(sorted), TIMER_LOAD, i64(TIMER_REQUEST), sorted[0], nearest_rank(sorted, 50), nearest_rank(sorted, 99), sorted[len(sorted) - 1])
}

// Children that were submitted are awaited even after a failure, so none is left
// referring to this frame's state. Returns the first error seen.
join_all_parked :: proc(futures: []w.Future(int), submitted: int, first: w.Error) -> w.Error {
	err_out := first
	for i in 0..<submitted {
		value, err := w.await(futures[i])
		if err != .None && err_out == .None { err_out = err }
		if err == .None && value != 1 && err_out == .None { err_out = .Invalid }
	}
	return err_out
}

app :: proc() -> w.Error {
	start := time.tick_now()
	if mode == "yield" {
		out, err := w.chan_init(int, 0)
		if err != .None { return err }
		back, init_err := w.chan_init(int, 0)
		if init_err != .None { return init_err }
		peer := w.async(ping_pong, Ping_Args{&out, &back, count})
		for i in 0..<count {
			if err = w.chan_send(&out, i); err != .None { return err }
			value, recv_err := w.chan_recv(&back)
			if recv_err != .None { return recv_err }
			if value != i { return .Invalid }
		}
		if _, err = w.await(peer); err != .None { return err }
	} else if mode == "joins" {
		futures := make([]w.Future(int), count)
		defer delete(futures)
		for i in 0..<count { futures[i] = w.async(join_work, i) }
		for i in 0..<count {
			value, err := w.await(futures[i])
			if err != .None { return err }
			if value != i { return .Invalid }
		}
	} else if mode == "parked" {
		gate, err := w.chan_init(w.Unit, 0)
		if err != .None { return err }
		gate_destroyed := false
		defer {
			if !gate_destroyed {
				if !w.chan_closed(&gate) { _ = w.close_channel(&gate) }
				_ = w.chan_destroy(&gate)
			}
		}
		state := Park_State{gate = &gate}
		futures := make([]w.Future(int), count)
		defer delete(futures)

		submitted := 0
		submit_err := w.Error.None
		for i in 0..<count {
			futures[i] = w.async(park_work, Park_Args{state = &state})
			if futures[i].failed { submit_err = futures[i].ready_error; break }
			submitted += 1
		}
		if submit_err != .None {
			// Release whatever was submitted so nothing stays parked on this frame.
			_ = w.close_channel(&gate)
			return join_all_parked(futures, submitted, submit_err)
		}

		id := w.runtime_current_id()
		infos := make([]w.Task_Info, count + 2) // every task slot, the root included
		defer delete(infos)
		wait_start := time.tick_now()
		reached := false
		gate_err := w.Error.None
		for {
			reached, gate_err = parked_on_gate(id, infos, count)
			if gate_err != .None || reached { break }
			if time.duration_nanoseconds(time.tick_diff(wait_start, time.tick_now())) >= i64(PARK_TIMEOUT) { break }
			// A snapshot walks every task slot under the scheduler lock, so poll once per
			// PARK_POLL_YIELDS yields rather than after every yield.
			for _ in 0..<PARK_POLL_YIELDS { w.yield() }
		}

		// Release on every path, so the children can finish and be joined.
		close_err := w.close_channel(&gate)
		first := gate_err
		if first == .None { first = close_err }
		join_err := join_all_parked(futures, submitted, first)
		if join_err != .None { return join_err }
		if gate_err != .None { return gate_err }
		if !reached { return .Deadline }
		if state.resumed != count { return .Invalid }

		after, after_err := w.runtime_snapshot(id, infos)
		if after_err != .None { return after_err }
		if after.parked != 0 { return .Invalid }
		if err = w.chan_destroy(&gate); err != .None { return err }
		gate_destroyed = true
	} else if mode == "yields" {
		for _ in 0..<count { w.yield() }
	} else if mode == "timer" {
		load_state := Load_State{}
		loads := make([]w.Future(w.Unit), TIMER_LOAD)
		defer delete(loads)
		submitted := 0
		submit_err := w.Error.None
		for i in 0..<TIMER_LOAD {
			loads[i] = w.async(busy_load, &load_state)
			if loads[i].failed { submit_err = loads[i].ready_error; break }
			submitted += 1
		}
		latencies := make([]i64, count)
		defer delete(latencies)
		probe_err := submit_err
		if probe_err == .None { probe_err = timer_probe(latencies) }
		sync.atomic_store(&load_state.stop, 1)
		for i in 0..<submitted {
			if _, err := w.await(loads[i]); err != .None && probe_err == .None { probe_err = err }
		}
		if probe_err != .None { return probe_err }
		report_timer(latencies)
	} else if mode == "tcp" {
		listener, err := w.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
		if err != .None { return err }
		defer w.close(listener)
		endpoint, endpoint_err := w.local_endpoint(listener)
		if endpoint_err != .None { return endpoint_err }
		server := w.async(serve_clients, Server_Args{listener, count})
		for i in 0..<count {
			client := w.async(client_once, Client_Args{endpoint, u8(i % 251 + 1)})
			if _, err = w.await(client); err != .None { return err }
		}
		if _, err = w.await(server); err != .None { return err }
	} else {
		return .Invalid
	}
	elapsed := time.duration_nanoseconds(time.tick_diff(start, time.tick_now()))
	status, status_err := os.read_entire_file_from_path("/proc/self/status", context.allocator)
	if status_err != nil { fmt.printfln("mode=%s count=%d elapsed_ns=%d peak_rss_kb=unavailable", mode, count, elapsed); return .None }
	defer delete(status)
	peak_kb := -1
	text := string(status)
	for line in strings.split_lines_iterator(&text) {
		if strings.has_prefix(line, "VmHWM:") {
			fields := strings.fields(line)
			if len(fields) >= 2 { peak_kb, _ = strconv.parse_int(fields[1]) }
			break
		}
	}
	fmt.printfln("mode=%s count=%d elapsed_ns=%d peak_rss_kb=%d", mode, count, elapsed, peak_kb)
	return .None
}

cycle_app :: proc() -> w.Error {
	futures: [CYCLE_CHILDREN]w.Future(int)
	for i in 0..<CYCLE_CHILDREN { futures[i] = w.async(join_work, i) }
	for i in 0..<CYCLE_CHILDREN {
		value, err := w.await(futures[i])
		if err != .None { return err }
		if value != i { return .Invalid }
	}
	return .None
}

Proc_Stats :: struct { fds, threads, maps, mapped_kib: int }

// Counts open fds, threads and mappings for this process. Reads /proc/self only.
proc_stats :: proc() -> (stats: Proc_Stats, ok: bool) {
	dir, open_err := os.open("/proc/self/fd")
	if open_err != nil { return {}, false }
	entries, read_err := os.read_dir(dir, -1, context.allocator)
	os.close(dir)
	if read_err != nil { return {}, false }
	stats.fds = len(entries)
	os.file_info_slice_delete(entries, context.allocator)

	status, status_err := os.read_entire_file_from_path("/proc/self/status", context.allocator)
	if status_err != nil { return {}, false }
	defer delete(status)
	text := string(status)
	for line in strings.split_lines_iterator(&text) {
		if strings.has_prefix(line, "Threads:") {
			fields := strings.fields(line)
			if len(fields) >= 2 { stats.threads, _ = strconv.parse_int(fields[1]) }
			break
		}
	}

	maps, maps_err := os.read_entire_file_from_path("/proc/self/maps", context.allocator)
	if maps_err != nil { return {}, false }
	defer delete(maps)
	mapped: u64
	map_text := string(maps)
	for line in strings.split_lines_iterator(&map_text) {
		stats.maps += 1
		dash := strings.index_byte(line, '-')
		space := strings.index_byte(line, ' ')
		if dash < 0 || space < dash { continue }
		lo, lo_ok := strconv.parse_u64_of_base(line[:dash], 16)
		hi, hi_ok := strconv.parse_u64_of_base(line[dash + 1:space], 16)
		if lo_ok && hi_ok && hi > lo { mapped += hi - lo }
	}
	stats.mapped_kib = int(mapped / 1024)
	return stats, true
}

// Worker and pool threads are joined before run returns, but /proc can still list a
// thread for a moment after pthread_join. Poll briefly and report how long it took.
settled_stats :: proc(threads_max: int) -> (stats: Proc_Stats, polls: int, ok: bool) {
	for polls = 0; polls <= THREAD_SETTLE_POLLS; polls += 1 {
		stats, ok = proc_stats()
		if !ok || stats.threads <= threads_max { return }
		time.sleep(5 * time.Millisecond)
	}
	return
}

// Repeated runtime startup and shutdown in one process. Each cycle is a full w.run
// with a fresh runtime. The first CYCLE_WARMUP cycles warm the allocator: glibc can
// create a per-thread malloc arena (about 64 MiB of mapping) on a thread's first
// allocation, a one-time step. After warm-up, every cycle must keep fds and threads
// at the pre-run baseline, and mappings must not exceed the warm-up level. Any
// violation fails the run with a nonzero exit.
run_cycles :: proc(cycles: int) -> w.Error {
	base, base_ok := proc_stats()
	if !base_ok { fmt.eprintln("cannot read /proc/self"); return .IO }
	fmt.printfln("cycles_baseline fds=%d threads=%d maps=%d mapped_kib=%d", base.fds, base.threads, base.maps, base.mapped_kib)
	warm_at := min(CYCLE_WARMUP, cycles)
	warm: Proc_Stats
	last: Proc_Stats
	max_settle := 0
	violations := 0
	for i in 1..=cycles {
		if err := w.run(cycle_app, w.Options{workers = 1, max_tasks = CYCLE_CHILDREN + 2, stack_size = 256 * 1024}); err != .None {
			fmt.eprintfln("cycle=%d weave error: %v", i, err)
			return err
		}
		stats, polls, ok := settled_stats(base.threads)
		if !ok { return .IO }
		max_settle = max(max_settle, polls)
		fmt.printfln("cycle=%d fds=%d threads=%d maps=%d mapped_kib=%d settle_polls=%d", i, stats.fds, stats.threads, stats.maps, stats.mapped_kib, polls)
		if i == warm_at { warm = stats }
		if i > warm_at && (stats.fds != base.fds || stats.threads != base.threads || stats.maps > warm.maps || stats.mapped_kib > warm.mapped_kib) {
			violations += 1
		}
		last = stats
	}
	fmt.printfln("cycles_summary cycles=%d warmup=%d violations=%d max_settle_polls=%d fds_delta_vs_baseline=%d threads_delta_vs_baseline=%d maps_delta_vs_warmup=%d mapped_kib_delta_vs_warmup=%d",
		cycles, warm_at, violations, max_settle, last.fds - base.fds, last.threads - base.threads, last.maps - warm.maps, last.mapped_kib - warm.mapped_kib)
	if violations > 0 { return .Invalid }
	return .None
}

mode_limits :: proc(name: string) -> (limit, default_count: int, ok: bool) {
	switch name {
	case "yield", "joins", "parked": return 10000, 10000, true
	case "tcp":                      return 1000, 100, true
	case "yields":                   return YIELD_LIMIT, YIELD_LIMIT, true
	case "timer":                    return 10000, 1000, true
	case "cycles":                   return 1000, 50, true
	}
	return 0, 0, false
}

usage :: proc() -> ! {
	fmt.eprintln("usage: bench [yield|joins|parked|tcp|yields|timer|cycles] [count]")
	fmt.eprintln("  counts: yield/joins/parked 1..10000 (default 10000); tcp 1..1000 (default 100);")
	fmt.eprintln("          yields 1..1000000 (default 1000000); timer 1..10000 samples (default 1000);")
	fmt.eprintln("          cycles 1..1000 (default 50)")
	os.exit(2)
}

main :: proc() {
	mode = "yield"
	if len(os.args) > 1 { mode = os.args[1] }
	limit, default_count, ok := mode_limits(mode)
	if !ok { usage() }
	count = default_count
	if len(os.args) > 2 {
		n, parse_ok := strconv.parse_int(os.args[2])
		if !parse_ok || n < 1 || n > limit { usage() }
		count = n
	}
	if len(os.args) > 3 { usage() }

	if mode == "cycles" {
		fmt.printfln("mode=cycles count=%d", count)
		if err := run_cycles(count); err != .None {
			fmt.eprintln("weave error:", err)
			os.exit(1)
		}
		return
	}

	// Slot 0 is unused and slot 1 belongs to the root task.
	max_tasks := 3
	stack_size := 256 * 1024
	switch mode {
	case "joins":  max_tasks = count + 2
	case "parked": max_tasks, stack_size = count + 2, 64 * 1024
	case "tcp":    max_tasks = 8
	case "timer":  max_tasks = TIMER_LOAD + 2
	}
	fmt.printfln("mode=%s count=%d", mode, count)
	if err := w.run(app, w.Options{workers = 1, max_tasks = max_tasks, stack_size = stack_size}); err != .None {
		fmt.eprintln("weave error:", err)
		os.exit(1)
	}
}
