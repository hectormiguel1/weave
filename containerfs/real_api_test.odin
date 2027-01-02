#+test
package containerfs

import "core:sync"
import "core:testing"

import w ".."

// These tests drive the public weave API (read_file, read_file_at, async_read_file) over the
// container through w.run. The scheduler is process-wide, so the runs are serialised here, as the
// root package's FS tests do. The app takes its state from a package variable set under the lock.

@(private)
real_api_lock: sync.Mutex

@(private)
real_api_fs: w.FS

@(private)
real_api_options :: proc() -> w.Options {
	return w.Options{workers = 2, blocking_workers = 1, cpu_workers = 1, pool_capacity = 16}
}

@(private)
real_api_app_read :: proc() -> w.Error {
	fs := real_api_fs

	// Whole entry through the public read_file.
	data, err := w.read_file("c", fs)
	if err != .None || len(data) != 300 {
		delete(data)
		return .Invalid
	}
	for i in 0 ..< len(data) {
		if data[i] != payload_byte(100 + i) {
			delete(data)
			return .Invalid
		}
	}
	delete(data)

	// Unknown names are refused with no data.
	missing, merr := w.read_file("missing", fs)
	if merr != .Invalid || missing != nil {
		delete(missing)
		return .Invalid
	}

	// Short read through read_file_at: 40 bytes from offset 60 of a 100-byte entry, then EOF.
	dst := make([]byte, 64)
	defer delete(dst)
	tr := w.read_file_at("a", dst, 60, fs)
	if tr.n != 40 || tr.err != .EOF {
		return .Invalid
	}
	for i in 0 ..< 40 {
		if dst[i] != payload_byte(60 + i) {
			return .Invalid
		}
	}
	if neg := w.read_file_at("a", dst, -1, fs); neg.err != .Invalid {
		return .Invalid
	}

	// Async read through the Future, awaited on the same task tree.
	fut := w.async_read_file("d", fs)
	adata, aerr := w.await(fut)
	defer delete(adata)
	if aerr != .None || len(adata) != 624 {
		return .Invalid
	}
	for i in 0 ..< len(adata) {
		if adata[i] != payload_byte(400 + i) {
			return .Invalid
		}
	}
	return .None
}

@(private)
real_api_app_closed :: proc() -> w.Error {
	fs := real_api_fs
	data, err := w.read_file("a", fs)
	defer delete(data)
	if err != .Closed || data != nil {
		return .Invalid
	}
	return .None
}

@(test)
test_real_api_read_file_paths :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	c: Container
	entries := standard_entries()
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.None)
	defer testing.expect_value(t, unmount(&c), w.Error.None)

	sync.mutex_lock(&real_api_lock)
	defer sync.mutex_unlock(&real_api_lock)
	real_api_fs = filesystem(&c)
	defer real_api_fs = {}
	testing.expect_value(t, w.run(real_api_app_read, real_api_options()), w.Error.None)
}

@(test)
test_real_api_after_unmount_is_closed :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	c: Container
	entries := standard_entries()
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.None)
	fs := filesystem(&c)
	testing.expect_value(t, unmount(&c), w.Error.None)

	sync.mutex_lock(&real_api_lock)
	defer sync.mutex_unlock(&real_api_lock)
	real_api_fs = fs
	defer real_api_fs = {}
	testing.expect_value(t, w.run(real_api_app_closed, real_api_options()), w.Error.None)
}
