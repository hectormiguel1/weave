#+test
package weave

import "core:log"
import "core:sync"
import "core:testing"

@(private) Logger_Test_Counts :: struct {
	root, spawned, resumed, cpu_job, blocking_job, local: int,
}

@(private) logger_test_log :: proc(data: rawptr, level: log.Level, text: string, options: log.Options, location := #caller_location) {
	counts := (^Logger_Test_Counts)(data)
	// log.info borrows temporary storage for text.
	switch text {
	case "root":     sync.atomic_add(&counts.root, 1)
	case "spawn":    sync.atomic_add(&counts.spawned, 1)
	case "async":    sync.atomic_add(&counts.resumed, 1)
	case "cpu":      sync.atomic_add(&counts.cpu_job, 1)
	case "blocking": sync.atomic_add(&counts.blocking_job, 1)
	case "local":    sync.atomic_add(&counts.local, 1)
	}
}

@(private) logger_test_job :: proc(tag: string) -> bool {
	log.info(tag)
	return true
}

@(private) logger_test_children :: proc() -> Error {
	spawn(proc() { log.info("spawn") }) or_return
	f := async(proc() {
		yield()
		log.info("async")
	})
	_, err := await(f)
	if err != .None { return err }
	if _, e := cpu(logger_test_job, "cpu"); e != .None { return e }
	if _, e := blocking(logger_test_job, "blocking"); e != .None { return e }
	return .None
}

@(test)
logger_test_run_inherits_caller_logger :: proc(t: ^testing.T) {
	startup: Logger_Test_Counts
	err: Error
	{
		context.logger = {procedure = logger_test_log, data = &startup}
		err = run_serialised(proc() -> Error {
			log.info("root")
			return logger_test_children()
		}, {workers = 1})
	}
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, startup, Logger_Test_Counts{1, 1, 1, 1, 1, 0})
}

@(test)
logger_test_root_override_stays_local :: proc(t: ^testing.T) {
	startup, overridden: Logger_Test_Counts
	err: Error
	{
		sync.guard(&run_lock)
		context.logger = {procedure = logger_test_log, data = &startup}
		override := log.Logger{procedure = logger_test_log, data = &overridden}
		err = run_with_data(proc(logger: log.Logger) -> Error {
			log.info("root")
			context.logger = logger
			logger_test_children() or_return
			yield()
			log.info("local")
			return .None
		}, override, {workers = 1})
	}
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, startup, Logger_Test_Counts{1, 1, 1, 1, 1, 0})
	testing.expect_value(t, overridden, Logger_Test_Counts{local = 1})
}

@(test)
logger_test_background_threads_inherit_startup_logger :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		Logger_Probe :: struct { seen: int }
		probe_proc :: proc(
			data: rawptr, level: log.Level, text: string, options: log.Options, location := #caller_location,
		) {
			if text == "weave/net: epoll reactor started" || text == "weave/net: kqueue reactor started" {
				sync.atomic_add(&(^Logger_Probe)(data).seen, 1)
			}
		}
		sync.guard(&run_lock)
		probe: Logger_Probe
		expected := log.Logger{procedure = probe_proc, data = &probe}
		saved := context.logger
		context.logger = expected
		defer context.logger = saved
		err := run_with_data(proc(want: log.Logger) -> Error {
			when ODIN_OS != .Windows {
				nr := _net_runtime(runtime_id())
				if nr == nil || nr.logger.procedure != want.procedure || nr.logger.data != want.data {
					return .Invalid
				}
			}
			when POOL_NATIVE_RING_SUPPORTED {
				p, direct := current_pools()
				if p == nil { return .Closed }
				defer release_current_pools(p, direct)
				logger := p.uring.logger
				if p.uring.available && (logger.procedure != want.procedure || logger.data != want.data) {
					return .Invalid
				}
			}
			return .None
		}, expected, {workers = 1, enable_uring = true})
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, sync.atomic_load(&probe.seen), 1)
	}
}

when POOL_NATIVE_RING_SUPPORTED {
	@(test)
	logger_test_full_ring_logs_after_unlock :: proc(t: ^testing.T) {
		err := run_serialised(proc() -> Error {
			Probe :: struct { ring: Ring, unlocked: bool }
			probe: Probe
			for &q in probe.ring.requests { q.used = true }
			observe :: proc(
				data: rawptr, level: log.Level, text: string, options: log.Options, location := #caller_location,
			) {
				p := (^Probe)(data)
				p.unlocked = sync.mutex_try_lock(&p.ring.lock)
				if p.unlocked { sync.mutex_unlock(&p.ring.lock) }
			}
			context.logger = {procedure = observe, data = &probe}
			n, err := ring_wave(&probe.ring, -1, .Read, {{}}, {{}}, 0)
			if n != 0 || err != .Capacity || !probe.unlocked { return .Invalid }
			return .None
		}, {workers = 1})
		testing.expect_value(t, err, Error.None)
	}
}
