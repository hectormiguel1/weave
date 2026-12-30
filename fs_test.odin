package weave

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"

// Serialised because the unclaimed-release counter is process-wide.
@(private = "file")
fs_run :: proc(app: proc() -> Error) -> Error {
	return run_serialised(app, Options{workers = 2, blocking_workers = 1, cpu_workers = 1, pool_capacity = 16})
}

@(private = "file")
Fs_Probe :: struct {
	loads, reads, started, release, heap_ok: int,
	returned:                                rawptr,
}

@(private = "file")
fs_ok_text :: "custom payload"

@(private = "file")
fs_make_text :: proc(text: string, allocator: runtime.Allocator) -> ([]byte, Error) {
	out, merr := make([]byte, len(text), allocator)
	if merr != nil { return nil, .Out_Of_Memory }
	copy(out, text)
	return out, .None
}

@(private = "file")
fs_ok_load :: proc(data: rawptr, _: string, allocator: runtime.Allocator) -> ([]byte, Error) {
	p := (^Fs_Probe)(data)
	_ = sync.atomic_add(&p.loads, 1)
	if allocator == runtime.heap_allocator() { _ = sync.atomic_add(&p.heap_ok, 1) }
	out, err := fs_make_text(fs_ok_text, allocator)
	p.returned = rawptr(raw_data(out))
	return out, err
}

@(private = "file")
fs_slow_load :: proc(data: rawptr, _: string, allocator: runtime.Allocator) -> ([]byte, Error) {
	p := (^Fs_Probe)(data)
	_ = sync.atomic_add(&p.loads, 1)
	sync.atomic_store(&p.started, 1)
	for i := 0; i < 5000 && sync.atomic_load(&p.release) == 0; i += 1 { time.sleep(time.Millisecond) }
	return fs_make_text("partial", allocator)
}

@(private = "file")
fs_partial_load :: proc(_: rawptr, _: string, allocator: runtime.Allocator) -> ([]byte, Error) {
	out, _ := fs_make_text("abcd", allocator)
	return out, .IO
}

@(private = "file")
fs_read_at_custom :: proc(data: rawptr, _: string, dst: []byte, _: i64) -> Transfer {
	_ = sync.atomic_add(&(^Fs_Probe)(data).reads, 1)
	return {n = copy(dst, fs_ok_text)}
}

@(test)
test_fs_cases :: proc(t: ^testing.T) {
	cases := []proc() -> Error{
		// Native fallback, missing path and invalid offset.
		proc() -> Error {
			return in_temp_dir(proc(dir: string) -> Error {
				path := fmt.tprintf("%s/native.bin", dir)
				payload := make([]byte, 100 * 1024 + 3)
				defer delete(payload)
				for i in 0..<len(payload) { payload[i] = u8((i * 13) & 255) }
				if os.write_entire_file(path, payload) != nil { return fail("write fixture", .IO) }
				got, gerr := read_file(path)
				defer delete(got)
				want, serr := read_entire_file(path)
				defer delete(want)
				check(gerr == .None && serr == .None && string(got) == string(payload) && string(want) == string(payload)) or_return
				buf := make([]byte, 16)
				defer delete(buf)
				tr := read_file_at(path, buf, 5)
				end := read_file_at(path, buf, i64(len(payload)))
				check(tr.err == .None && tr.n == len(buf) && string(buf) == string(payload[5:21])) or_return
				check(end.n == 0 && end.err == .EOF) or_return
				absent := fmt.tprintf("%s/absent.bin", dir)
				miss, merr := read_file(absent)
				defer delete(miss)
				check(merr != .None && miss == nil && read_file_at(absent, buf[:4], 0).err != .None) or_return
				return check(read_file_at(absent, buf[:4], -1).err == .Invalid)
			})
		},
		// Custom load bypasses host; incomplete FS returns Unsupported; partial progress survives error.
		proc() -> Error {
			return in_temp_dir(proc(dir: string) -> Error {
				p: Fs_Probe
				data, err := read_file("virtual/never-on-disk.txt", FS{data = &p, load = fs_ok_load})
				defer delete(data)
				check(err == .None && string(data) == fs_ok_text &&
					sync.atomic_load(&p.loads) == 1 && sync.atomic_load(&p.heap_ok) == 1) or_return

				host := fmt.tprintf("%s/host.txt", dir)
				if os.write_entire_file(host, transmute([]byte)string("host bytes")) != nil { return fail("write fixture", .IO) }
				p = {}
				buf: [8]byte
				empty := FS{data = &p}
				read_only := FS{data = &p, read_at = fs_read_at_custom}
				load_only := FS{data = &p, load = fs_ok_load}
				for fs in ([2]FS{empty, read_only}) {
					d, e := read_file(host, fs)
					check(e == .Unsupported && d == nil) or_return
				}
				for fs in ([2]FS{empty, load_only}) {
					tr := read_file_at(host, buf[:4], 0, fs)
					check(tr.err == .Unsupported && tr.n == 0) or_return
				}
				check(read_file_at(host, buf[:4], -1, read_only).err == .Invalid) or_return
				check(sync.atomic_load(&p.loads) == 0 && sync.atomic_load(&p.reads) == 0) or_return

				pd, perr := read_file("virtual.txt", FS{data = &p, load = fs_partial_load})
				defer delete(pd)
				check(perr == .IO && string(pd) == "abcd") or_return
				pt := read_file_at("virtual.txt", buf[:], 0, FS{
					read_at = proc(_: rawptr, _: string, dst: []byte, _: i64) -> Transfer { return {n = copy(dst, "xyz"), err = .EOF} },
				})
				return check(pt.err == .EOF && pt.n == 3 && string(buf[:3]) == "xyz")
			})
		},
		// Expired deadline skips callbacks; queued deadline skips; cancel keeps partial bytes.
		proc() -> Error {
			p: Fs_Probe
			fs := FS{data = &p, load = fs_ok_load, read_at = fs_read_at_custom}
			expired := deadline_now_ns() - 1
			d, derr := read_file("virtual.txt", fs, expired)
			defer delete(d)
			buf: [4]byte
			tr := read_file_at("virtual.txt", buf[:], 0, fs, expired)
			check(derr == .Deadline && d == nil && tr.err == .Deadline && tr.n == 0) or_return
			check(sync.atomic_load(&p.loads) == 0 && sync.atomic_load(&p.reads) == 0) or_return

			p = {}
			slow := async_read_file("virtual.txt", FS{data = &p, load = fs_slow_load})
			if !wait_flag(&p.started) { _, _ = await(slow); return fail("slow callback never started") }
			queued := async_read_file("virtual.txt", FS{data = &p, load = fs_ok_load}, deadline_after(10 * time.Millisecond))
			if err := sleep(50 * time.Millisecond); err != .None { _, _ = await(slow); return err }
			sync.atomic_store(&p.release, 1)
			sd, serr := await(slow)
			defer delete(sd, runtime.heap_allocator())
			_, qerr := await(queued)
			check(serr == .None && string(sd) == "partial" && qerr == .Deadline && sync.atomic_load(&p.loads) == 1) or_return

			p = {}
			cf := async_read_file("virtual.txt", FS{data = &p, load = fs_slow_load})
			if !wait_flag(&p.started) { _, _ = await(cf); return fail("slow callback never started") }
			check(cancel(cf) == .None) or_return
			sync.atomic_store(&p.release, 1)
			cd, cerr := await(cf)
			defer delete(cd, runtime.heap_allocator())
			return check(cerr == .Cancelled && string(cd) == "partial")
		},
		// Context allocator ownership, scratch freed on error, no copy when allocators match.
		proc() -> Error {
			heap := runtime.heap_allocator()
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, heap)
			defer mem.tracking_allocator_destroy(&track)
			saved := context.allocator
			context.allocator = mem.tracking_allocator(&track)
			p: Fs_Probe
			data, err := read_file("virtual.txt", FS{data = &p, load = fs_ok_load})
			_, owned := track.allocation_map[rawptr(raw_data(data))]
			check(err == .None && string(data) == fs_ok_text && owned) or_return
			delete(data)
			check(len(track.allocation_map) == 0) or_return
			context.allocator = saved

			pd, perr := fs_read_file_with("virtual.txt", FS{data = &p, load = fs_partial_load}, 0, heap, mem.tracking_allocator(&track))
			defer delete(pd, heap)
			check(perr == .IO && string(pd) == "abcd" && len(track.allocation_map) == 0) or_return

			p = {}
			nc, ncerr := fs_read_file_with("virtual.txt", FS{data = &p, load = fs_ok_load}, 0, heap, heap)
			defer delete(nc, heap)
			return check(ncerr == .None && string(nc) == fs_ok_text &&
				p.returned == rawptr(raw_data(nc)) && sync.atomic_load(&p.heap_ok) == 1)
		},
		// Async chaining and unclaimed result release (cancel_and_join and dropped owner).
		proc() -> Error {
			return in_temp_dir(proc(dir: string) -> Error {
				b_path := fmt.tprintf("%s/b.bin", dir)
				a_path := fmt.tprintf("%s/a.txt", dir)
				b := make([]byte, 3000)
				defer delete(b)
				for i in 0..<len(b) { b[i] = u8(i & 255) }
				if os.write_entire_file(b_path, b) != nil || os.write_entire_file(a_path, transmute([]byte)b_path) != nil {
					return fail("write chain fixture", .IO)
				}
				n, nerr := await(async(proc(ap: string) -> (int, Error) {
					heap := runtime.heap_allocator()
					name, err := await(async_read_file(ap))
					defer delete(name, heap)
					if err != .None { return 0, err }
					body, berr := await(async_read_file(string(name)))
					defer delete(body, heap)
					return len(body), berr
				}, a_path))
				check(nerr == .None && n == len(b)) or_return

				heap := runtime.heap_allocator()
				p: Fs_Probe
				fs := FS{data = &p, load = fs_ok_load}
				f := async_read_file("virtual.txt", fs)
				ready := false
				for _ in 0..<5000 {
					if is_ready(f) { ready = true; break }
					if sleep(time.Millisecond) != .None { break }
				}
				if !ready { _ = cancel_and_join(f); return fail("unawaited read never finished") }
				before := fs_unclaimed_count()
				check(cancel_and_join(f) == .None && fs_unclaimed_count() == before + 1) or_return

				g := async_read_file("virtual.txt", fs)
				gd, gerr := await(g)
				defer delete(gd, heap)
				check(gerr == .None && string(gd) == fs_ok_text && fs_unclaimed_count() == before + 1) or_return

				_, derr := await(async(proc(pr: ^Fs_Probe) -> (int, Error) {
					_ = async_read_file("virtual.txt", FS{data = pr, load = fs_ok_load})
					return 0, .None
				}, &p))
				return check(derr == .None && fs_unclaimed_count() == before + 2)
			})
		},
	}
	for c in cases {
		testing.expect_value(t, fs_run(c), Error.None)
	}
}
