package weave

import "core:fmt"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
io_async_files_and_ranges :: proc(t: ^testing.T) {
	for ring in ([?]bool{false, true}) {
		err := run(proc() -> Error {
			return whole_file_in_temp_dir(io_async_ranges_body)
		}, {workers = 1, enable_uring = ring})
		testing.expect_value(t, err, Error.None)
	}
}

io_async_ranges_body :: proc(dir: string) -> Error {
	path := fmt.aprintf("%s/io.bin", dir)
	defer delete(path)
	f: File
	_, e := async_open_file_into(&f, path, {.Read, .Write, .Create, .Trunc})->await()
	if e != .None { return e }
	defer if f.handle != nil { _ = close_file_cleanup(&f) }
	if _, err := async_open_file_into(&f, path)->await(); err != .Busy { return .Invalid }

	data := make([]byte, (4<<20)+9)
	defer delete(data)
	for &b, i in data { b = byte(i) }
	if n, err := async_write_at(&f, data, 0)->await(); n != len(data) || err != .None { return .IO }
	ops := [?]File_Range{{data[7:10], 0}, {data[21:23], 1}}
	results: [4]Transfer
	if n, err := async_write_ranges_at(&f, ops[:], results[:])->await(); n != 2 || err != .None { return .IO }
	if results[0] != (Transfer{3, .None}) || results[1] != (Transfer{2, .None}) { return .IO }
	if _, err := async_file_sync(&f)->await(); err != .None { return err }
	if info, err := async_file_stat(&f)->await(); err != .None || info.size != i64(len(data)) { return .IO }
	buf: [8]byte
	end := i64(len(data)-2)
	reads := [?]File_Range{{buf[:3], 0}, {buf[3:6], end}, {buf[6:], -1}, {nil, 0}}
	results[0] = {999, .Busy}
	if n, err := read_ranges_at(&f, reads[:], results[:3]); n != 0 || err != .Invalid { return .IO }
	if n, err := read_ranges_at(&f, reads[:], results[:], 1); n != 0 || err != .Deadline || results[0].n != 999 { return .IO }
	start := batch_test_wait_count()
	if n, err := read_ranges_at(&f, reads[:], results[:]); n != 4 || err != .None { return .IO }
	if !whole_file_ring_enabled() && batch_test_wait_count()-start != 1 { return .Invalid }
	if results[0] != (Transfer{3,.None}) || results[1] != (Transfer{2,.EOF}) || results[2].err != .Invalid || results[3] != (Transfer{}) { return .IO }
	if buf != ([8]byte{7,21,22,7,8,0,0,0}) { return .IO }
	if n, err := async_read_ranges_at(&f, reads[:], results[:])->await(); n != 4 || err != .None { return .IO }
	if n, err := async_read_at(&f, buf[:], end)->await(); n != 2 || err != .EOF { return .IO }
	if _, err := async_close_file(&f)->await(); err != .None || f.handle != nil { return .Closed }
	start = batch_test_wait_count()
	got, err := read_entire_file(path)
	defer delete(got)
	if !whole_file_ring_enabled() && batch_test_wait_count()-start != 1 { return .Invalid }
	if err != .None || len(got) != len(data) || got[1] != 21 || got[len(got)-1] != 8 { return .IO }
	paths := [?]Read_Range{{path, buf[:3], 0}, {path, buf[3:6], end}}
	if n, e2 := async_read_files_at(paths[:], results[:])->await(); n != 2 || e2 != .None || results[1].err != .EOF { return .IO }
	return .None
}

IO_Test_Gate :: struct { entered, released: int }

io_async_slow_read :: proc(data: rawptr, path: string, dst: []byte, offset: i64) -> Transfer {
	g := cast(^IO_Test_Gate)data
	start := time.tick_now()
	sync.atomic_store(&g.entered, 1)
	for sync.atomic_load(&g.released) == 0 {
		if time.tick_diff(start, time.tick_now()) > 5*time.Second { return {err = .Deadline} }
		thread.yield()
	}
	dst[0] = 73
	return {n = 1}
}

@(test)
io_async_progress_while_only_blocking_worker_is_busy :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		g: IO_Test_Gate
		buf: [1]byte
		f := async_read_file_at("slow", buf[:], 0, {data = &g, read_at = io_async_slow_read})
		defer cancel_and_join(f)
		defer sync.atomic_store(&g.released, 1)
		until := deadline_after(5*time.Second)
		for sync.atomic_load(&g.entered) == 0 {
			if is_ready(f) || deadline_expired(until) { return .Invalid }
			yield()
		}
		start := batch_test_wait_count()
		addr, err := resolve("127.0.0.1:1234")
		if err != .None || addr.ip4.port != 1234 || batch_test_wait_count() != start { return .Invalid }
		if _, e := resolve_until("127.0.0.1", 1); e != .Deadline { return .Invalid }
		if a, e := async_resolve("[::1]:9")->await(); e != .None || a.ip6.port != 9 { return .Invalid }
		if is_ready(f) || cancel(f) != .None { return .Invalid }
		sync.atomic_store(&g.released, 1)
		n, e := await(f)
		if e != .Cancelled || n != 1 || buf[0] != 73 { return .Invalid }
		return .None
	}, {workers = 1, blocking_workers = 1})
	testing.expect_value(t, err, Error.None)
}

@(test)
io_async_streams :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		until := deadline_after(10*time.Second)
		r, w, e := pipe_make()
		if e != .None { return e }
		defer pipe_reader_close(&r)
		defer pipe_writer_close(&w)
		src := [1]byte{42}
		dst: [1]byte
		get := async_pipe_read(&r, dst[:], until)
		put := async_pipe_write(&w, src[:], until)
		nr, er := await(get)
		nw, ew := await(put)
		if er != .None || ew != .None || nr != 1 || nw != 1 || src != dst { return .IO }

		l, le := listen_tcp(net_loopback_endpoint())
		if le != .None { return le }
		defer close(l)
		ep, ee := local_endpoint(l)
		if ee != .None { return ee }
		dial := async_dial_tcp(ep, until)
		s, _, se := accept(l, until)
		c, ce := await(dial)
		defer if se == .None { close(s) }
		defer if ce == .None { close(c) }
		if se != .None || ce != .None { return .IO }
		dst[0] = 0
		input := async_recv(s, dst[:], until)
		output := async_send_all(c, src[:], until)
		nr, er = await(input)
		nw, ew = await(output)
		if er != .None || ew != .None || nr != 1 || nw != 1 || src != dst { return .IO }
		return .None
	}, {workers = 1})
	testing.expect_value(t, err, Error.None)
}

@(test)
io_async_process :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		argv := []string{"/bin/echo", "ok"}
		when ODIN_OS == .Windows { argv = []string{"cmd.exe", "/d", "/c", "echo ok"} }
		out: Process_Result
		if _, e := async_process_into(&out, argv, 1)->await(); e != .Deadline { return .Invalid }
		_, e := async_process_into(&out, argv, deadline_after(10*time.Second))->await()
		defer delete(out.stdout)
		defer delete(out.stderr)
		if e != .None || !out.state.success || len(out.stdout) < 2 || string(out.stdout[:2]) != "ok" { return .IO }
		return .None
	}, {workers = 1})
	testing.expect_value(t, err, Error.None)
}

@(test)
io_async_discarded_connections_release_slots :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		l, e := listen_tcp(net_loopback_endpoint())
		if e != .None { return e }
		defer close(l)
		ep, ee := local_endpoint(l)
		if ee != .None { return ee }
		until := deadline_after(10*time.Second)
		for _ in 0..<12 {
			peer := ep
			a := async_accept(l, &peer, until)
			d := async_dial_tcp(ep, until)
			defer cancel_and_join(a)
			defer cancel_and_join(d)
			for !is_ready(a) || !is_ready(d) {
				if deadline_expired(until) { return .Deadline }
				yield()
			}
			if cancel_and_join(d) != .None { return .Invalid }
			sock, err := await(a)
			if err != .None { return err }
			close(sock)
			if peer.port == 0 || peer.port == ep.port { return .Invalid }
		}
		return .None
	}, {workers = 2, max_sockets = 3})
	testing.expect_value(t, err, Error.None)
}

@(test)
io_async_udp :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		s, e := udp_socket(net_loopback_endpoint())
		if e != .None { return e }
		defer close(s)
		ep, ee := local_endpoint(s)
		if ee != .None { return ee }
		until := deadline_after(5*time.Second)
		src := [1]byte{51}
		dst: [1]byte
		peer := net_loopback_endpoint()
		input := async_recv_from(s, dst[:], &peer, until)
		output := async_send_to(s, src[:], ep, until)
		nr, er := await(input)
		nw, ew := await(output)
		if nr != 1 || nw != 1 || er != .None || ew != .None || dst != src || peer.port != ep.port { return .IO }
		return .None
	}, {workers = 1})
	testing.expect_value(t, err, Error.None)
}
