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
