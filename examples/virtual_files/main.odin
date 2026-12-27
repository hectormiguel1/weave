package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import cf "../../containerfs"
import w "../.."

// Entry names are plain file names, so they match on every platform.
ALPHA_PATH     :: "alpha.txt"
BETA_PATH      :: "beta.txt"
GENERATED_PATH :: "generated.bin"
BROKEN_PATH    :: "broken.bin"
MISSING_PATH   :: "missing.txt"

ALPHA_TEXT :: "alpha entry, the first range of the packed file"
BETA_TEXT  :: "beta entry, the second range of the packed file"
DISK_TEXT  :: "real disk file, read through the default FS"

// The container must keep one address from mount until every read has drained,
// so it lives at package scope instead of on a short-lived stack frame.
container:   cf.Container
packed_path: string
disk_path:   string
temp_path:   string
container_mounted: bool

// The generated loader reads its seed through the FS data pointer.
generated_seed: u8 = 7

// generated_load runs on a worker thread. It builds its bytes in memory and never touches the disk.
generated_load :: proc(data: rawptr, path: string, allocator: runtime.Allocator) -> ([]byte, w.Error) {
	if path == BROKEN_PATH {
		return nil, .IO
	}
	if path != GENERATED_PATH {
		return nil, .Invalid
	}
	seed := (^u8)(data)^
	out, alloc_err := make([]byte, 8, allocator)
	if alloc_err != nil {
		return nil, .Out_Of_Memory
	}
	for i in 0 ..< len(out) {
		out[i] = seed + u8(i)
	}
	return out, .None
}

// Even a failed read can return partial data that the caller must free.
report_read :: proc(label: string, path: string, fs: w.FS, as_text: bool) -> w.Error {
	bytes, err := w.read_file(path, fs)
	defer delete(bytes)
	if err != .None {
		fmt.println(label, "failed:", err, "length:", len(bytes))
		return err
	}
	if as_text {
		fmt.println(label, "ok:", string(bytes))
	} else {
		fmt.println(label, "ok, bytes:", bytes)
	}
	return .None
}

app :: proc() -> w.Error {
	virtual_fs := cf.filesystem(&container)
	generated_fs := w.FS{data = &generated_seed, load = generated_load}

	// The zero FS reads the real disk.
	if err := report_read("disk", disk_path, w.FS{}, true); err != .None {
		return err
	}

	// Both reads start before either is awaited, so they overlap on the workers.
	alpha_future := w.async_read_file(ALPHA_PATH, virtual_fs)
	beta_future := w.async_read_file(BETA_PATH, virtual_fs)
	// Async results come from the heap, so they are freed with the heap allocator.
	alpha, alpha_err := alpha_future->await()
	defer delete(alpha, runtime.heap_allocator())
	beta, beta_err := beta_future->await()
	defer delete(beta, runtime.heap_allocator())
	if alpha_err != .None {
		return alpha_err
	}
	if beta_err != .None {
		return beta_err
	}
	fmt.println("alpha:", string(alpha))
	fmt.println("beta:", string(beta))

	// A random read starts at any offset inside its entry. Offset 5 of beta is "entry".
	middle: [5]byte
	single := w.read_file_at(BETA_PATH, middle[:], 5, virtual_fs)
	if single.err != .None { return single.err }
	fmt.println("beta at 5:", string(middle[:single.n]), "error:", single.err)

	// A batch returns one Transfer per request, in the same order as the requests.
	first: [5]byte
	second: [8]byte
	requests := [?]w.Read_Range{
		{path = ALPHA_PATH, dst = first[:], offset = 0},
		{path = BETA_PATH, dst = second[:], offset = 6},
	}
	results: [len(requests)]w.Transfer
	completed, batch_err := w.read_files_at(requests[:], results[:], virtual_fs)
	if batch_err != .None { return batch_err }
	if completed != len(requests) { return .Invalid }
	fmt.println("batch completed:", completed, "error:", batch_err)
	for i in 0 ..< len(requests) {
		if results[i].err != .None { return results[i].err }
		fmt.println("  request", i, "read:", string(requests[i].dst[:results[i].n]), "error:", results[i].err)
	}

	if report_read("missing", MISSING_PATH, virtual_fs, true) != .Invalid { return .Invalid }
	if report_read("broken", BROKEN_PATH, generated_fs, false) != .IO { return .Invalid }

	return report_read("generated", GENERATED_PATH, generated_fs, false)
}

// setup writes the real disk file and the packed backing file, then mounts the packed file.
// Mount runs outside the runtime, so it happens before w.run.
setup :: proc() -> w.Error {
	dir, dir_err := os.temp_directory(context.allocator)
	if dir_err != nil {
		return .IO
	}
	defer delete(dir)

	unique_name := fmt.tprintf("weave-virtual-files-%d-%d", os.get_pid(), time.tick_now())
	join_err: runtime.Allocator_Error
	temp_path, join_err = filepath.join({dir, unique_name})
	if join_err != nil do return .Out_Of_Memory
	if err := os.make_directory(temp_path, {.Read_User, .Write_User, .Execute_User}); err != nil {
		delete(temp_path)
		return .IO
	}
	setup_ok := false
	defer if !setup_ok do teardown()

	packed_path, join_err = filepath.join({temp_path, "packed.bin"})
	if join_err != nil {
		return .Out_Of_Memory
	}
	disk_path, join_err = filepath.join({temp_path, "disk.txt"})
	if join_err != nil {
		return .Out_Of_Memory
	}

	if err := os.write_entire_file(disk_path, DISK_TEXT); err != nil {
		return .IO
	}

	packed := strings.concatenate({ALPHA_TEXT, BETA_TEXT})
	defer delete(packed)
	if err := os.write_entire_file(packed_path, packed); err != nil {
		return .IO
	}

	entries := []cf.Entry{
		{path = ALPHA_PATH, offset = 0, size = i64(len(ALPHA_TEXT))},
		{path = BETA_PATH, offset = i64(len(ALPHA_TEXT)), size = i64(len(BETA_TEXT))},
	}
	if err := cf.mount(&container, packed_path, entries); err != .None do return err
	container_mounted = true
	setup_ok = true
	return .None
}

// teardown unmounts first, because a mapped file cannot be removed on every platform.
teardown :: proc() -> w.Error {
	if container_mounted {
		cf.unmount(&container) or_return
		container_mounted = false
	}
	_ = os.remove(packed_path)
	_ = os.remove(disk_path)
	if temp_path != "" do _ = os.remove(temp_path)
	delete(packed_path)
	delete(disk_path)
	delete(temp_path)
	return .None
}

main :: proc() {
	if err := setup(); err != .None {
		fmt.eprintln("setup failed:", err)
		os.exit(1)
	}
	err := w.run(app)
	close_err := teardown()
	if err == .None { err = close_err }
	if err != .None {
		fmt.eprintln("weave error:", err)
		os.exit(1)
	}
}
