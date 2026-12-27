package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import w "../.."

N :: 3000
SIZE :: 4096
report :: proc(name: string, start: time.Tick, n: int) {
	ns := time.tick_diff(start, time.tick_now())
	fmt.printf("%s %.1f\n", name, f64(ns)/f64(n))
}

ping :: proc(r: ^w.Pipe_Reader, writer: ^w.Pipe_Writer, count: int) -> w.Error {
	b: [1]byte
	for i in 0..<count {
		n, err := w.pipe_read(r,b[:],w.deadline_after(5*time.Second))
		if n != 1 || err != .None || b[0] != u8(i) { return .IO }
		n, err = w.pipe_write(writer,b[:],w.deadline_after(5*time.Second))
		if n != 1 || err != .None { return .IO }
	}
	return .None
}

app :: proc(path: string) -> w.Error {
	for pass in 0..<2 {
		count := N if pass == 1 else 64
		start := time.tick_now()
		for i in 0..<count {
			bytes, err := w.read_entire_file(path)
			defer delete(bytes)
			if err != .None || len(bytes)!=SIZE || bytes[i%SIZE]!=u8(i) { return .IO }
		}
		if pass == 1 { report("whole", start, count) }
		start = time.tick_now()
		for i in 0..<count {
			bytes, err := w.async_read_file(path)->await()
			defer delete(bytes,runtime.heap_allocator())
			if err != .None || len(bytes)!=SIZE || bytes[i%SIZE]!=u8(i) { return .IO }
		}
		if pass == 1 { report("async_whole", start, count) }
		f, err := w.open_file(path)
		if err != .None { return err }
		defer w.close_file_cleanup(&f)
		buf: [SIZE]byte
		start = time.tick_now()
		for i in 0..<count {
			t := w.read_at(&f,buf[:],0)
			if t.err != .None || t.n != SIZE || buf[i%SIZE]!=u8(i) { return .IO }
		}
		if pass == 1 { report("read_at", start, count) }
		start = time.tick_now()
		for _ in 0..<count {
			a, e := w.resolve("127.0.0.1:8080")
			if e != .None || !a.has_ip4 || a.ip4.port != 8080 { return .IO }
		}
		if pass == 1 { report("literal", start, count) }
		r1, w1, e1 := w.pipe_make()
		if e1 != .None { return e1 }
		defer w.pipe_reader_close(&r1)
		defer w.pipe_writer_close(&w1)
		r2, w2, e2 := w.pipe_make()
		if e2 != .None { return e2 }
		defer w.pipe_reader_close(&r2)
		defer w.pipe_writer_close(&w2)
		pipes := 250 if pass == 1 else 10
		echo := w.async(proc(args: struct{r: ^w.Pipe_Reader, writer: ^w.Pipe_Writer, n:int}) -> (w.Unit,w.Error) {
			return {}, ping(args.r,args.writer,args.n)
		}, {&r1,&w2,pipes})
		defer w.cancel_and_join(echo)
		start = time.tick_now()
		for i in 0..<pipes {
			b := [1]byte{u8(i)}
			n, e := w.pipe_write(&w1,b[:],w.deadline_after(5*time.Second))
			if e != .None || n != 1 { return .IO }
			b[0] = 0
			n, e = w.pipe_read(&r2,b[:],w.deadline_after(5*time.Second))
			if e != .None || n != 1 || b[0] != u8(i) { return .IO }
		}
		if _, e := w.await(echo); e != .None { return e }
		if pass == 1 { report("pipe_roundtrip", start,pipes) }
	}
	return .None
}

main :: proc() {
	file, err := os.create_temp_file("", "weave-io-*")
	if err != nil { os.exit(1) }
	path := strings.clone(os.name(file))
	defer delete(path)
	defer os.remove(path)
	data: [SIZE]byte
	for &b, i in data { b = u8(i) }
	n, we := os.write(file, data[:])
	ce := os.close(file)
	if n != SIZE || we != nil || ce != nil { os.exit(1) }
	if e := w.run_with_data(app,path,w.Options{workers=1,blocking_workers=2}); e != .None {
		fmt.eprintln(e)
		_ = os.remove(path)
		os.exit(1)
	}
}
