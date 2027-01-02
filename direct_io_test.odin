#+test
package weave
import "base:runtime"
import "core:os"
import "core:strings"
import "core:testing"

@(private)
direct_native_read :: proc(path: string) -> Error {
	fs := native_fs()
	file, e := fs->open(path, .Create)
	if e != .None {return e}
	defer file->close()
	file->write_at(transmute([]byte)string("0123456789"), 0).err or_return
	q := completion_queue(int, 10)
	defer q->destroy()
	buf: [10]byte
	for i in 0 ..< 10 {q->submit(file->async_read_at(buf[i:i + 1], i64(i))) or_return}
	for q->pending() > 0 {
		i, n, err := q->next()
		if err != .None || n != 1 || buf[i] != byte('0' + i) {return .Invalid}
	}
	data, err := fs->async_read_file(path)->await()
	defer delete(data, runtime.heap_allocator())
	if err != .None || string(data) != "0123456789" {return .IO}
	if _, r := fs->async_read_file(path, 1)->await(); r != .Deadline {return .Invalid}
	when ODIN_OS != .Windows {if tls_runtime.stack_allocations != 1 || tls_runtime.stack_reuses != 0 {return .Invalid}}
	return .None
}

@(test)
direct_native_no_extra_stacks :: proc(t: ^testing.T) {
	f, e := os.create_temp_file("", "weave-handle-*.tmp")
	if !testing.expect(t, e == nil) {return}
	path := strings.clone(os.name(f))
	_ = os.close(f)
	defer delete(path)
	defer os.remove(path)
	testing.expect_value(
		t,
		run_with_data(direct_native_read, path, Options{workers = 1}),
		Error.None,
	)
}
