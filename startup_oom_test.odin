#+test
package weave

import "core:log"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

Startup_OOM_Allocator :: struct {
	backing:   mem.Allocator,
	fail_size: int,
	failed:    bool,
}

startup_oom_allocator_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	probe := (^Startup_OOM_Allocator)(data)
	if !probe.failed && (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == probe.fail_size {
		probe.failed = true
		return nil, .Out_Of_Memory
	}
	return probe.backing.procedure(probe.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

startup_oom_allocator :: proc(probe: ^Startup_OOM_Allocator) -> mem.Allocator {
	return mem.Allocator{procedure = startup_oom_allocator_proc, data = rawptr(probe)}
}

startup_oom_probe_run :: proc(probe: ^Startup_OOM_Allocator, options: Options) -> Error {
	old_allocator := context.allocator
	old_logger := context.logger
	context.allocator = startup_oom_allocator(probe)
	context.logger = log.nil_logger()
	err := run_with_entry(proc(_: rawptr) -> Error { return .None }, nil, options)
	context.logger = old_logger
	context.allocator = old_allocator
	return err
}

startup_oom_run_options :: Options {
	workers = 1,
	max_tasks = 8,
	blocking_workers = 1,
	cpu_workers = 1,
	pool_capacity = 13,
}

startup_oom_followup_app :: proc() -> Error { return .None }

@(test)
startup_oom_run_with_entry_allocations :: proc(t: ^testing.T) {
	options := startup_oom_run_options
	sizes := [3]int{
		size_of(Task_Record) * options.max_tasks,
		size_of(Timer_Entry) * options.max_tasks,
		size_of(Worker) * options.workers,
	}
	for fail_size in sizes {
		probe := Startup_OOM_Allocator{backing = context.allocator, fail_size = fail_size}
		err := startup_oom_probe_run(&probe, options)
		failed := probe.failed
		if err != .Out_Of_Memory || !failed {
			testing.expect_value(t, err, Error.Out_Of_Memory)
			testing.expect_value(t, failed, true)
			return
		}
	}
	err := run(startup_oom_followup_app, options)
	testing.expect_value(t, err, Error.None)
}

@(test)
startup_oom_pool_init_allocations :: proc(t: ^testing.T) {
	pool: Pool
	probe := Startup_OOM_Allocator{backing = context.allocator, fail_size = size_of(Pool_Job) * 7}
	old_allocator := context.allocator
	old_logger := context.logger
	context.allocator = startup_oom_allocator(&probe)
	context.logger = log.nil_logger()
	jobs_err := pool_init(&pool, 1, 7)
	context.logger = old_logger
	context.allocator = old_allocator
	jobs_failed := probe.failed
	if jobs_err == .None {
		pool_shutdown(&pool)
	}
	testing.expect_value(t, jobs_err, Error.Out_Of_Memory)
	testing.expect_value(t, jobs_failed, true)

	probe = Startup_OOM_Allocator{backing = context.allocator, fail_size = size_of(^thread.Thread) * 1}
	old_allocator = context.allocator
	old_logger = context.logger
	context.allocator = startup_oom_allocator(&probe)
	context.logger = log.nil_logger()
	handle_err := pool_init(&pool, 1, 7)
	context.logger = old_logger
	context.allocator = old_allocator
	if handle_err == .None {
		pool_shutdown(&pool)
	}
	handle_failed := probe.failed
	threads_clean := len(pool.threads) == 0 && pool.jobs == nil
	testing.expect_value(t, handle_err, Error.Out_Of_Memory)
	testing.expect_value(t, handle_failed, true)
	testing.expect_value(t, threads_clean, true)

	if err := pool_init(&pool, 1, 7); err != .None {
		testing.expect_value(t, err, Error.None)
		return
	}
	pool_shutdown(&pool)
	testing.expect_value(t, len(pool.threads), 0)
	testing.expect_value(t, pool.jobs == nil, true)
	testing.expect_value(t, run(startup_oom_followup_app, startup_oom_run_options), Error.None)
}

startup_oom_channels_idle :: proc(channels: []Chan(int)) -> bool {
	for i in 0..<len(channels) {
		c := &channels[i]
		if !sync.mutex_try_lock(&c.mutex) { return false }
		idle := c.senders.first == nil && c.receivers.first == nil
		sync.mutex_unlock(&c.mutex)
		if !idle { return false }
	}
	return true
}

startup_oom_select_app :: proc() -> Error {
	channels: [9]Chan(int)
	for i in 0..<len(channels) {
		capacity := 1 if i == 0 else 0
		c, err := chan_init(int, capacity)
		if err != .None { return err }
		channels[i] = c
	}
	defer for &c in channels { _ = close_channel(&c); _ = chan_destroy(&c) }
	cases: [9]Select_Case(int)
	for i in 0..<len(cases) { cases[i] = Select_Case(int){chan = &channels[i], op = .Recv} }
	probe := Startup_OOM_Allocator{backing = context.allocator, fail_size = size_of(Chan_Waiter(int)) * 9}
	old := context.allocator
	old_logger := context.logger
	context.allocator = startup_oom_allocator(&probe)
	context.logger = log.nil_logger()
	index, _, err := chan_select(cases[:], false, deadline_after(250 * time.Millisecond))
	context.logger = old_logger
	context.allocator = old
	if !probe.failed { return .Invalid }
	if index != -1 || err != .Out_Of_Memory { return .Invalid }
	if !startup_oom_channels_idle(channels[:]) { return .Invalid }
	if chan_try_send(&channels[0], 91) != .None { return .Invalid }
	value, recv_err := chan_try_recv(&channels[0])
	if recv_err != .None || value != 91 { return .Invalid }
	return .None
}

startup_oom_inline_select_app :: proc() -> Error {
	channels: [8]Chan(int)
	for i in 0..<len(channels) {
		capacity := 0 if i != 5 else 1
		c, err := chan_init(int, capacity)
		if err != .None { return err }
		channels[i] = c
	}
	defer for &c in channels { _ = close_channel(&c); _ = chan_destroy(&c) }
	if err := chan_try_send(&channels[5], 73); err != .None { return err }
	cases: [8]Select_Case(int)
	for i in 0..<len(cases) { cases[i] = Select_Case(int){chan = &channels[i], op = .Recv} }
	probe := Startup_OOM_Allocator{backing = context.allocator, fail_size = size_of(Chan_Waiter(int)) * 8}
	old := context.allocator
	context.allocator = startup_oom_allocator(&probe)
	index, value, err := chan_select_block(cases[:], deadline_after(250 * time.Millisecond), .Select)
	context.allocator = old
	if probe.failed { return .Invalid }
	if err != .None || index != 5 || value != 73 { return .Invalid }
	return .None
}

@(test)
startup_oom_chan_select_records :: proc(t: ^testing.T) {
	testing.expect_value(t, run(startup_oom_inline_select_app, startup_oom_run_options), Error.None)
	testing.expect_value(t, run(startup_oom_select_app, startup_oom_run_options), Error.None)
	testing.expect_value(t, run(startup_oom_followup_app, startup_oom_run_options), Error.None)
}
