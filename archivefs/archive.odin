// Writable, in-memory TAR and ZIP filesystems. Archive parsing and encoding
// take place on workers. The source and destination can be any Weave FS.
package archivefs

import "base:runtime"
import "core:archive"
import "core:archive/tar"
import "core:archive/zip"
import "core:io"
import "core:log"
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
	if err != nil {
		log.debugf("archivefs: open failed (format=%v bytes=%d): %v", job.format, len(job.data), err)
		return .IO
	}
	defer archive.close(&a)
	if (job.format == .Zip && a.format != .Zip) || (job.format == .Tar && a.format != .Tar) {
		log.debugf("archivefs: format mismatch (expected=%v actual=%v)", job.format, a.format)
		return .Invalid
	}
	it := archive.iterator_create(&a)
	defer archive.iterator_destroy(&it)
	if it.state == nil {
		log.error("archivefs: failed to allocate archive iterator")
		return .Out_Of_Memory
	}
	count, remaining := 0, i64(limit.max_bytes)
	for fi in archive.iterate(&it) {
		count += 1
		if count > limit.max_entries {
			log.debugf("archivefs: entry limit exceeded (%d > %d)", count, limit.max_entries)
			return .Capacity
		}
		if fi.encrypted || !fi.supported || (fi.type != .Regular && fi.type != .Directory) {
			log.debugf("archivefs: unsupported entry %q (encrypted=%v supported=%v type=%v)",
				fi.path, fi.encrypted, fi.supported, fi.type)
			return .Unsupported
		}
		if fi.type == .Directory && (fi.path == "" || fi.path == ".") { continue }
		if !safe_path(fi.path) {
			log.debugf("archivefs: rejected unsafe entry path %q", fi.path)
			return .Invalid
		}
		if fi.type == .Directory {
			fs.ops.change(fs.data, {op = .Mkdir_All, path = fi.path}).err or_return
			continue
		}
		if fi.size < 0 || fi.size > remaining {
			log.debugf("archivefs: byte budget exceeded at %q (size=%d remaining=%d)", fi.path, fi.size, remaining)
			return .Capacity
		}
		if fi.size > 0 && fi.compressed_size >= 0 &&
		   (fi.size-1)/i64(limit.max_ratio) >= fi.compressed_size {
			log.debugf("archivefs: compression ratio exceeded at %q (size=%d compressed=%d max_ratio=%d)",
				fi.path, fi.size, fi.compressed_size, limit.max_ratio)
			return .Capacity
		}
		remaining -= fi.size
		if slash := strings.last_index_byte(fi.path, '/'); slash > 0 {
			fs.ops.change(fs.data, {op = .Mkdir_All, path = fi.path[:slash]}).err or_return
		}
		fs.ops.change(fs.data, {op = .Create, path = fi.path}).err or_return
		bytes: [dynamic]byte
		defer delete(bytes)
		if ex_err := archive.extract_current(&it, &bytes); ex_err != nil || i64(len(bytes)) != fi.size {
			log.debugf("archivefs: extract failed at %q (expected=%d got=%d err=%v)",
				fi.path, fi.size, len(bytes), ex_err)
			return .IO
		}
		if len(bytes) > 0 {
			fs.ops.change(fs.data, {op = .Write, path = fi.path, bytes = bytes[:]}).err or_return
		}
	}
	if _, e := archive.iterator_error(&it); e != nil {
		log.debugf("archivefs: iterator error: %v", e)
		return .IO
	}
	log.debugf("archivefs: populated %d entry/entries (format=%v)", count, job.format)
	return .None
}

@(private) mount_job :: proc(job: Mount_Job) -> w.Error {
	context.allocator = runtime.heap_allocator()
	local := job
	return cf.mount_populated(job.c, &local, populate)
}

mount :: proc(
	c: ^cf.Container, path: string, format: Format,
	source: w.FS = {}, options: Options = {}, deadline_ns: i64 = 0,
) -> w.Error {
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
		log.debugf("archivefs: mount %q hit late %v; rolling back", path, wait_err)
		cleanup, _, pool_err := w.pool_run_cleanup(.Blocking, cf.unmount, c)
		if pool_err != .None {
			log.errorf("archivefs: rollback dispatch failed for %q (%v)", path, pool_err)
			return pool_err
		}
		if cleanup != .None {
			log.errorf("archivefs: rollback unmount failed for %q (%v)", path, cleanup)
			return cleanup
		}
	}
	if wait_err == .None {
		log.debugf("archivefs: mounted %q (format=%v bytes=%d)", path, format, len(data))
	}
	return wait_err
}

async_mount :: proc(
	c: ^cf.Container, path: string, format: Format,
	source: w.FS = {}, options: Options = {}, deadline_ns: i64 = 0,
) -> w.Future(w.Unit) {
	return w.async(proc(a: struct {
		c: ^cf.Container, path: string, format: Format,
		source: w.FS, options: Options, deadline: i64,
	}) -> (w.Unit, w.Error) {
		return {}, mount(a.c, a.path, a.format, a.source, a.options, a.deadline)
	}, {c, path, format, source, options, deadline_ns})
}

@(private) Output :: struct { data: [dynamic]byte, err: w.Error }

@(private)
sink :: proc(
	p: rawptr, mode: io.Stream_Mode, data: []byte, offset: i64, whence: io.Seek_From,
) -> (n: i64, err: io.Error) {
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
		if !safe_path(path) {
			log.debugf("archivefs: encode rejected unsafe path %q", path)
			return .Invalid
		}
		writer := (^Writer)(p)
		if info.kind == .Directory {
			if err := write_dir(writer, archive.File_Info{path = path, type = .Directory}); err != nil {
				log.debugf("archivefs: write_dir %q failed: %v", path, err)
				return .IO
			}
		} else if err := write_file(writer, path, data); err != nil {
			log.debugf("archivefs: write_file %q failed: %v", path, err)
			return .IO
		}
		return .None
	}
	writer: Writer
	if err := create(&writer, stream, {deterministic = true, no_sync = true}); err != nil {
		log.debugf("archivefs: writer create failed: %v", err)
		return .IO
	}
	defer close(&writer)
	cf.visit_tree(c, &writer, emit) or_return
	if err := commit(&writer); err != nil {
		log.debugf("archivefs: writer commit failed: %v", err)
		return .IO
	}
	return .None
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
	if t.n != len(out.data) {
		log.debugf("archivefs: short save write to %q (%d/%d)", path, t.n, len(out.data))
		return .IO
	}
	log.debugf("archivefs: saved %q (format=%v bytes=%d)", path, format, len(out.data))
	return .None
}

async_save :: proc(
	c: ^cf.Container, path: string, format: Format,
	destination: w.FS = {}, deadline_ns: i64 = 0,
) -> w.Future(w.Unit) {
	return w.async(proc(a: struct {
		c: ^cf.Container, path: string, format: Format,
		dest: w.FS, deadline: i64,
	}) -> (w.Unit, w.Error) {
		return {}, save(a.c, a.path, a.format, a.dest, a.deadline)
	}, {c, path, format, destination, deadline_ns})
}
