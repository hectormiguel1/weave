#+test
package weave

import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"

// Shared by every root test. The test runner is multi-threaded, and a runtime start or stop
// cannot overlap another, so tests that call `run` go through run_serialised. Each app owns its state.
@(private)
run_lock: sync.Mutex

@(private)
run_serialised :: proc(app: proc() -> Error, options := Options{}) -> Error {
	sync.guard(&run_lock)
	return run(app, options)
}

@(private)
test_in_dir :: proc(t: ^testing.T, $body: proc(dir: string) -> Error, options := Options{}, loc := #caller_location) {
	err := run_serialised(proc() -> Error { return in_temp_dir(body) }, options)
	testing.expect_value(t, err, Error.None, loc)
}

// fail logs a failed check under `label` and returns the error it was given, or .Invalid when there was none.
@(private)
fail :: proc(what: string, err: Error = .None, label := "weave test", loc := #caller_location) -> Error {
	fmt.eprintfln("%s: %s (%v) at %s:%d", label, what, err, loc.file_path, loc.line)
	if err != .None {
		return err
	}
	return .Invalid
}

// check returns .None when cond holds. Otherwise it logs the call site and returns .Invalid.
@(private)
check :: proc(cond: bool, loc := #caller_location) -> Error {
	if cond { return .None }
	return fail("check failed", .None, "weave test", loc)
}

// in_temp_dir creates a fresh directory matching `pattern`, runs `body` inside it, and removes the directory afterwards.
@(private)
in_temp_dir :: proc(body: proc(dir: string) -> Error, pattern := "weave-test-*", loc := #caller_location) -> Error {
	dir, merr := os.make_directory_temp("", pattern, context.allocator)
	if merr != nil do return fail("make temp directory", .IO, "weave test", loc)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	return body(dir)
}

// wait_flag polls an atomic flag through weave's sleep, for a bounded time.
@(private)
wait_flag :: proc(flag: ^int) -> bool {
	deadline := deadline_after(100 * time.Millisecond)
	for deadline_now_ns() < deadline {
		if sync.atomic_load(flag) != 0 {
			return true
		}
		if err := sleep(time.Millisecond); err != .None {
			return false
		}
	}
	return false
}
