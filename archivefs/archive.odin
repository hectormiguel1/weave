// Writable, in-memory TAR and ZIP filesystems. Archive parsing and encoding
// take place on workers. The source and destination can be any Weave FS.
package archivefs

import "base:runtime"
import "core:archive"
import "core:archive/tar"
import "core:archive/zip"
import "core:io"
import "core:strings"
import cf "../containerfs"
import w ".."

Format :: enum { Tar, Zip }

Options :: struct {
	max_bytes: int, // total decoded payload, default 256 MiB
	max_entries: int, // default 65536
	max_ratio: int, // default 1032
}

@(private) Mount_Job :: struct { c: ^cf.Container, format: Format, data: []byte, options: Options }

@(private) safe_path :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 4096 { return false }
	start, depth := 0, 0
	for i in 0..=len(name) {
		if i < len(name) && (name[i] == 0 || name[i] == '\\' || name[i] == ':') { return false }
		if i == len(name) || name[i] == '/' {
			part := name[start:i]
			depth += 1
			if part == "" || part == "." || part == ".." || depth > 128 { return false }
			start = i+1
		}
	}
	return true
}

@(private) populate :: proc(p: rawptr, fs: w.FS) -> w.Error {
	job := (^Mount_Job)(p)
	limit := job.options
	a, err := archive.open(job.data, {max_output_size = limit.max_bytes})
	if err != nil { return .IO }
	defer archive.close(&a)
	if (job.format == .Zip && a.format != .Zip) || (job.format == .Tar && a.format != .Tar) { return .Invalid }
	it := archive.iterator_create(&a)
	defer archive.iterator_destroy(&it)
	if it.state == nil { return .Out_Of_Memory }
	count, remaining := 0, i64(limit.max_bytes)
	for fi in archive.iterate(&it) {
		count += 1
		if count > limit.max_entries { return .Capacity }
		if fi.encrypted || !fi.supported || (fi.type != .Regular && fi.type != .Directory) { return .Unsupported }
		if fi.type == .Directory && (fi.path == "" || fi.path == ".") { continue }
		if !safe_path(fi.path) { return .Invalid }
		if fi.type == .Directory {
			fs.ops.change(fs.data, {op = .Mkdir_All, path = fi.path}).err or_return
			continue
		}
		if fi.size < 0 || fi.size > remaining { return .Capacity }
		if fi.size > 0 && fi.compressed_size >= 0 && (fi.size-1)/i64(limit.max_ratio) >= fi.compressed_size { return .Capacity }
		remaining -= fi.size
		if slash := strings.last_index_byte(fi.path, '/'); slash > 0 {
			fs.ops.change(fs.data, {op = .Mkdir_All, path = fi.path[:slash]}).err or_return
		}
		fs.ops.change(fs.data, {op = .Create, path = fi.path}).err or_return
		bytes: [dynamic]byte
		defer delete(bytes)
		if archive.extract_current(&it, &bytes) != nil || i64(len(bytes)) != fi.size { return .IO }
		if len(bytes) > 0 {
			fs.ops.change(fs.data, {op = .Write, path = fi.path, bytes = bytes[:]}).err or_return
		}
	}
	if _, e := archive.iterator_error(&it); e != nil { return .IO }
	return .None
}

@(private) mount_job :: proc(job: Mount_Job) -> w.Error {
	context.allocator = runtime.heap_allocator()
	local := job
	return cf.mount_populated(job.c, &local, populate)
}

mount :: proc(c: ^cf.Container, path: string, format: Format, source: w.FS = {}, options: Options = {}, deadline_ns: i64 = 0) -> w.Error {
	opts := options
	if format > .Zip || c == nil || opts.max_bytes < 0 || opts.max_entries < 0 || opts.max_ratio < 0 { return .Invalid }
	if opts.max_bytes == 0 { opts.max_bytes = 256<<20 }
	if opts.max_entries == 0 { opts.max_entries = 65536 }
	if opts.max_ratio == 0 { opts.max_ratio = 1032 }
	data, e := w.read_file(path, source, deadline_ns)
	defer delete(data)
	if e != .None { return e }
	result, wait_err, ran := w.blocking_until_outcome(mount_job, Mount_Job{c, format, data, opts}, deadline_ns)
	if !ran { return wait_err }
	if result != .None { return result }
	if wait_err != .None {
		cleanup, _, pool_err := w.pool_run_cleanup(.Blocking, cf.unmount, c)
		if pool_err != .None { return pool_err }
		if cleanup != .None { return cleanup }
	}
	return wait_err
}

async_mount :: proc(c: ^cf.Container, path: string, format: Format, source: w.FS = {}, options: Options = {}, deadline_ns: i64 = 0) -> w.Future(w.Unit) {
	return w.async(proc(a: struct{c: ^cf.Container, path: string, format: Format, source: w.FS, options: Options, deadline: i64}) -> (w.Unit, w.Error) {
		return {}, mount(a.c, a.path, a.format, a.source, a.options, a.deadline)
	}, {c, path, format, source, options, deadline_ns})
}

@(private) Output :: struct { data: [dynamic]byte, err: w.Error }

@(private)
sink :: proc(p: rawptr, mode: io.Stream_Mode, data: []byte, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
	o := (^Output)(p)
	#partial switch mode {
	case .Query: return io.query_utility({.Write, .Flush, .Query})
	case .Flush: return 0, nil
	case .Write:
		if _, e := append(&o.data, ..data); e != nil { o.err = .Out_Of_Memory; return 0, .Unknown }
		return i64(len(data)), nil
	}
	return 0, .Unsupported
}

@(private) Save_Job :: struct { c: ^cf.Container, format: Format }

@(private) encode_tree :: proc($Writer: typeid, c: ^cf.Container, stream: io.Stream) -> w.Error {
	create :: proc{tar.create_from_stream, zip.create_from_stream}
	close :: proc{tar.close_writer, zip.close_writer}
	commit :: proc{tar.commit, zip.commit}
	emit :: proc(p: rawptr, path: string, info: w.FS_Info, data: []byte) -> w.Error {
		write_dir :: proc{tar.write_entry_with_info, zip.write_entry_with_info}
		write_file :: proc{tar.write_entry_simple, zip.write_entry_simple}
		if !safe_path(path) { return .Invalid }
		writer := (^Writer)(p)
		if info.kind == .Directory {
			if write_dir(writer, archive.File_Info{path = path, type = .Directory}) != nil { return .IO }
		} else if write_file(writer, path, data) != nil { return .IO }
		return .None
	}
	writer: Writer
	if create(&writer, stream, {deterministic = true, no_sync = true}) != nil { return .IO }
	defer close(&writer)
	cf.visit_tree(c, &writer, emit) or_return
	return .IO if commit(&writer) != nil else .None
}

@(private) encode :: proc(job: Save_Job) -> (out: Output) {
	context.allocator = runtime.heap_allocator()
	s := io.Stream{data = &out, procedure = sink}
	err: w.Error
	switch job.format {
	case .Tar: err = encode_tree(tar.Writer, job.c, s)
	case .Zip: err = encode_tree(zip.Writer, job.c, s)
	}
	if out.err == .None { out.err = err }
	return
}

save :: proc(c: ^cf.Container, path: string, format: Format, destination: w.FS = {}, deadline_ns: i64 = 0) -> w.Error {
	if format > .Zip || c == nil { return .Invalid }
	out, err, _ := w.blocking_until_outcome(encode, Save_Job{c, format}, deadline_ns)
	defer delete(out.data)
	if err != .None { return err }
	if out.err != .None { return out.err }
	t := w.write_file(path, out.data[:], destination, deadline_ns)
	if t.err != .None { return t.err }
	if t.n != len(out.data) { return .IO }
	return .None
}

async_save :: proc(c: ^cf.Container, path: string, format: Format, destination: w.FS = {}, deadline_ns: i64 = 0) -> w.Future(w.Unit) {
	return w.async(proc(a: struct{c: ^cf.Container, path: string, format: Format, dest: w.FS, deadline: i64}) -> (w.Unit, w.Error) {
		return {}, save(a.c, a.path, a.format, a.dest, a.deadline)
	}, {c, path, format, destination, deadline_ns})
}
