// Package host drives one Weave runtime from a UI-style main thread.
//
// Threads:
//   - UI thread: the thread that calls run. It owns the Dispatcher (attach and
//     pump happen only here), submits requests with chan_try_send, and runs every
//     completion callback. It never calls into a Future and never enters a Weave
//     task.
//   - Runner thread: a native thread that calls w.run. Its root task receives
//     requests from the bounded Chan(Job) and spawns one detached job per request.
//   - Job tasks: async work followed by then_on, which places the value on the
//     Dispatcher. Each job is cooperative; the UI thread never waits for one.
//
// Shutdown: after the last request is accepted the UI thread closes the channel,
// so the root drains buffered requests and returns. Past the host deadline the UI
// thread sets the abort flag, stops accepting, keeps pumping until every
// accepted job settles, then joins the runner. Joining waits for job bodies, so
// user work must check the abort flag; a body that ignores it delays shutdown by
// its own duration.
//
// Sessions are independent. Each owns its runtime, Dispatcher, Chan and runner
// thread, and the root task receives its session through w.run_with_data. Hosts
// may therefore run concurrently in one process, each on its own UI thread.
package host

import "base:runtime"
import "core:sync"
import "core:thread"
import "core:time"

import w "../../.."

Config :: struct {
	workers:           int,           // Weave workers inside w.run, 1..64
	max_tasks:         int,           // w.run task slots; 0 selects the runtime default
	jobs:              int,           // requests the UI thread submits, >= 1
	channel_capacity:  int,           // bounded Chan(Job) capacity, >= 1
	dispatch_capacity: int,           // bounded Dispatcher capacity, >= 1
	receive_delay:     time.Duration, // pause before each receive (creates backpressure)
	work_duration:     time.Duration, // simulated I/O inside each job
	timeout:           time.Duration, // host deadline; past it, jobs are aborted
	grace:             time.Duration, // extra time for aborted jobs to settle
	// Optional. Runs on the UI thread for every delivered completion; observe_data
	// is passed through unchanged, so the observer needs no package-level state.
	observe:           proc(data: rawptr, id, value: int, err: w.Error),
	observe_data:      rawptr,
}

Outcome_State :: enum { Pending, Delivered, Failed, Unsubmitted }

Outcome :: struct {
	state:      Outcome_State,
	deliveries: int,  // callback runs for this job; exactly 1 when Delivered
	value:      int,
	worker:     int,  // OS thread that ran the job body
	err:        w.Error,
}

Report :: struct {
	jobs:                 int,
	submitted:            int,
	busy_retries:         int,
	delivered:            int, // completions run on the UI thread
	delivered_with_error: int,
	failed:               int, // accepted jobs whose completion never reached the UI thread
	unsubmitted:          int,
	unaccounted:          int, // only after a forced shutdown
	duplicate_deliveries: int,
	callbacks_off_main:   int,
	work_on_main:         int,
	bad_values:           int,
	work_threads:         int,
	max_in_flight:        int,
	ui_thread:            int,
	timed_out:            bool,
	run_error:            w.Error,
	outcomes:             []Outcome, // owned by the report; free with destroy_report
}

destroy_report :: proc(r: ^Report) {
	if r.outcomes != nil { delete(r.outcomes, runtime.heap_allocator()) }
	r.outcomes = nil
}

@(private = "file")
Job :: struct {
	id:      int,
	session: ^Session,
}

@(private = "file")
Result :: struct {
	id:      int,
	value:   int,
	worker:  int,
	session: ^Session,
}

@(private = "file")
Session :: struct {
	cfg:           Config,
	ui_thread:     int,
	dispatcher:    w.Dispatcher,
	requests:      w.Chan(Job),
	chan_ready:    bool,
	wake:          sync.Sema,
	abort:         bool,      // atomic
	in_flight:     int,       // atomic
	max_in_flight: int,       // atomic
	delivered_total: int,     // atomic; UI-thread callbacks
	failed_total:    int,     // atomic; job-side failures
	off_main:      int,       // UI-thread only
	outcomes:      []Outcome,
	run_error:     w.Error,
}

validate :: proc(cfg: Config) -> w.Error {
	if cfg.workers < 1 || cfg.workers > 64 { return .Invalid }
	if cfg.jobs < 1 || cfg.channel_capacity < 1 || cfg.dispatch_capacity < 1 { return .Invalid }
	if cfg.timeout <= 0 || cfg.grace < 0 || cfg.receive_delay < 0 || cfg.work_duration < 0 { return .Invalid }
	if cfg.max_tasks < 0 { return .Invalid }
	return .None
}

// Runs a session to completion on the calling thread, which becomes the UI
// thread. Independent calls from different threads run concurrently.
run :: proc(cfg: Config) -> (report: Report, err: w.Error) {
	if err = validate(cfg); err != .None { return }

	heap := runtime.heap_allocator()
	s, alloc_err := new(Session, heap)
	if alloc_err != nil { return {}, .Out_Of_Memory }
	s.cfg = cfg
	s.ui_thread = sync.current_thread_id()
	s.outcomes, alloc_err = make([]Outcome, cfg.jobs, heap)
	if alloc_err != nil { release(s); return {}, .Out_Of_Memory }

	if derr := w.dispatcher_init(&s.dispatcher, cfg.dispatch_capacity, dispatcher_wake, s); derr != .None {
		release(s)
		return {}, derr
	}
	if aerr := w.dispatcher_attach(&s.dispatcher); aerr != .None {
		release(s)
		return {}, aerr
	}
	chan_err: w.Error
	s.requests, chan_err = w.chan_init(Job, cfg.channel_capacity)
	if chan_err != .None { release(s); return {}, chan_err }
	s.chan_ready = true

	th := thread.create_and_start_with_data(s, runner, context)
	if th == nil {
		release(s)
		return {}, .Out_Of_Memory
	}

	report = drive(s, th)
	report.outcomes = s.outcomes
	s.outcomes = nil
	release(s)
	err = session_error(report)
	return
}

// Pure function of the report; see verify for what a clean session looks like.
session_error :: proc(r: Report) -> w.Error {
	if r.run_error != .None { return r.run_error }
	if r.timed_out || r.unaccounted > 0 { return .Deadline }
	return .None
}

// Host loop on the UI thread. Returns after every accepted job has settled, or
// after a forced stop once the grace period is over, and always after the
// runner is joined.
@(private = "file")
drive :: proc(s: ^Session, th: ^thread.Thread) -> Report {
	cfg := s.cfg
	started := time.tick_now()
	next, busy_retries := 0, 0
	closed, aborting, timed_out := false, false, false
	unsubmitted := 0

	for {
		ran, perr := w.dispatcher_pump(&s.dispatcher, 64, i64(time.Millisecond))
		if perr != .None {
			// The UI thread owns the dispatcher, so this should not happen; stop cleanly.
			sync.atomic_store(&s.abort, true)
			break
		}
		progressed := ran > 0

		if !closed && next < cfg.jobs {
			send_err := w.chan_try_send(&s.requests, Job{id = next, session = s})
			if send_err == .None {
				next += 1
				progressed = true
			} else if send_err == .Busy {
				busy_retries += 1
			} else {
				// Closed or invalid: nothing more can be accepted.
				closed = true
				unsubmitted = cfg.jobs - next
			}
		}
		if !closed && next == cfg.jobs {
			_ = w.close_channel(&s.requests)
			closed = true
		}

		elapsed := time.tick_since(started)
		if !aborting && elapsed >= cfg.timeout {
			aborting, timed_out = true, true
			sync.atomic_store(&s.abort, true)
			if !closed {
				unsubmitted = cfg.jobs - next
				closed = true
				_ = w.close_channel(&s.requests)
			}
		}
		if aborting && elapsed >= cfg.timeout+cfg.grace { break }

		settled := sync.atomic_load(&s.delivered_total) + sync.atomic_load(&s.failed_total)
		if closed && settled+unsubmitted >= cfg.jobs { break }
		if !progressed {
			// Wakes early when the dispatcher goes non-empty; 1 ms bounds the wait otherwise.
			_ = sync.sema_wait_with_timeout(&s.wake, time.Millisecond)
		}
	}

	if !closed {
		unsubmitted = cfg.jobs - next
		_ = w.close_channel(&s.requests)
	}
	// After a forced stop jobs may still be running. Joining waits for them; the
	// abort flag makes cooperative jobs return promptly. Nothing pumps after this.
	thread.join(th)
	thread.destroy(th)

	report: Report
	report.jobs = cfg.jobs
	report.submitted = next
	report.busy_retries = busy_retries
	report.ui_thread = s.ui_thread
	report.timed_out = timed_out
	report.run_error = s.run_error
	report.callbacks_off_main = s.off_main
	report.max_in_flight = sync.atomic_load(&s.max_in_flight)

	seen := make(map[int]struct{}, runtime.heap_allocator())
	defer delete(seen)
	for i in 0..<cfg.jobs {
		o := s.outcomes[i]
		if i >= next && o.state == .Pending { o.state = .Unsubmitted }
		switch o.state {
		case .Pending:
			report.unaccounted += 1
		case .Delivered:
			report.delivered += 1
			if o.err != .None { report.delivered_with_error += 1 }
			if o.err == .None && o.value != i*i { report.bad_values += 1 }
			if o.worker == s.ui_thread { report.work_on_main += 1 }
			if o.worker != 0 { seen[o.worker] = {} }
		case .Failed:
			report.failed += 1
		case .Unsubmitted:
			report.unsubmitted += 1
		}
		if o.deliveries > 1 { report.duplicate_deliveries += 1 }
	}
	report.work_threads = len(seen)
	return report
}

// Shared handler for the runner thread.
@(private = "file")
runner :: proc(data: rawptr) {
	s := (^Session)(data)
	s.run_error = w.run_with_data(serve_root, s, w.Options{workers = s.cfg.workers, max_tasks = s.cfg.max_tasks})
}

// Root task. Receives requests until the channel is closed and drained, then
// returns. w.run waits for every detached job before it returns.
@(private = "file")
serve_root :: proc(s: ^Session) -> w.Error {
	for {
		if s.cfg.receive_delay > 0 { _ = w.sleep(s.cfg.receive_delay) }
		job, err := w.chan_recv(&s.requests)
		if err == .Closed { return .None }
		if err != .None { return err }
		if spawn_err := w.spawn(run_job, job); spawn_err != .None {
			o := &s.outcomes[job.id]
			o.state, o.err = .Failed, spawn_err
			sync.atomic_add(&s.failed_total, 1)
		}
	}
}

// One detached job: async work, then then_on. then_on reserves dispatcher space
// before it consumes the future, so a Capacity or Closed refusal leaves the
// future intact. The job retries Capacity until abort is set.
@(private = "file")
run_job :: proc(job: Job) {
	s := job.session
	future := w.async(work, job)
	if future.failed {
		// The child never started, so its value is zero and carries no session.
		// Record the failure here and never hand a zero value to the callback.
		o := &s.outcomes[job.id]
		o.state, o.err = .Failed, future.ready_error
		sync.atomic_add(&s.failed_total, 1)
		return
	}
	for {
		err := w.then_on(future, &s.dispatcher, on_complete)
		if err == .None { return }
		if err == .Capacity && !sync.atomic_load(&s.abort) {
			_ = w.sleep(time.Millisecond)
			continue
		}
		// Refused before consumption (join here) or consumed without delivery
		// (cancel_and_join is then a no-op). Either way the child is drained.
		_ = w.cancel_and_join(future)
		o := &s.outcomes[job.id]
		o.state, o.err = .Failed, err
		sync.atomic_add(&s.failed_total, 1)
		return
	}
}

@(private = "file")
work :: proc(job: Job) -> (Result, w.Error) {
	s := job.session
	now := sync.atomic_add(&s.in_flight, 1) + 1
	defer sync.atomic_sub(&s.in_flight, 1)
	record_max(s, now)

	// Jobs 0 and 1 wait (bounded) until some two jobs have overlapped. The check
	// reads max_in_flight, which never decreases, so a job that exits early cannot
	// strand its partner. Live in_flight would race with that exit.
	if job.id < 2 && s.cfg.jobs >= 2 {
		started := time.tick_now()
		for sync.atomic_load(&s.max_in_flight) < 2 && !sync.atomic_load(&s.abort) &&
		    time.tick_since(started) < 2*time.Second {
			_ = w.sleep(time.Millisecond)
		}
	}

	remaining := s.cfg.work_duration
	for remaining > 0 && !sync.atomic_load(&s.abort) {
		step := min(remaining, time.Millisecond)
		_ = w.sleep(step)
		remaining -= step
	}
	if sync.atomic_load(&s.abort) {
		return Result{id = job.id, session = s}, .Cancelled
	}
	return Result{id = job.id, value = job.id * job.id, worker = sync.current_thread_id(), session = s}, .None
}

@(private = "file")
record_max :: proc(s: ^Session, n: int) {
	for {
		cur := sync.atomic_load(&s.max_in_flight)
		if n <= cur { return }
		if _, ok := sync.atomic_compare_exchange_strong(&s.max_in_flight, cur, n); ok { return }
	}
}

// Runs on the UI thread, inside dispatcher_pump, never inside a Weave task.
@(private = "file")
on_complete :: proc(r: Result, err: w.Error) {
	// A launched job always returns its session. A nil session means a zero value
	// reached us; leave the job Pending so verify reports it as unaccounted.
	s := r.session
	if s == nil { return }
	if sync.current_thread_id() != s.ui_thread { s.off_main += 1 }
	o := &s.outcomes[r.id]
	o.deliveries += 1
	if o.state == .Pending { o.state = .Delivered }
	o.value, o.worker, o.err = r.value, r.worker, err
	sync.atomic_add(&s.delivered_total, 1)
	if s.cfg.observe != nil { s.cfg.observe(s.cfg.observe_data, r.id, r.value, err) }
}

@(private = "file")
dispatcher_wake :: proc(data: rawptr) {
	s := (^Session)(data)
	sync.sema_post(&s.wake)
}

// Closes and frees everything the session allocated. Only called after the
// runner is joined, so no job can still reserve or publish.
@(private = "file")
release :: proc(s: ^Session) {
	heap := runtime.heap_allocator()
	if s.chan_ready {
		_ = w.close_channel(&s.requests)
		_ = w.chan_destroy(&s.requests)
	}
	_ = w.dispatcher_close(&s.dispatcher, true)
	_ = w.dispatcher_destroy(&s.dispatcher)
	if s.outcomes != nil { delete(s.outcomes, heap) }
	free(s, heap)
}

// Checks the invariants a clean session must satisfy. Returns "" when they hold,
// otherwise a description of the first violation.
verify :: proc(r: Report) -> string {
	switch {
	case r.run_error != .None:          return "w.run returned an error"
	case r.unaccounted > 0:             return "jobs were neither delivered nor failed"
	case r.duplicate_deliveries > 0:    return "a completion was delivered more than once"
	case r.callbacks_off_main > 0:      return "a completion callback ran off the UI thread"
	case r.work_on_main > 0:            return "job work ran on the UI thread"
	case r.bad_values > 0:              return "a delivered value was wrong"
	case r.submitted+r.unsubmitted != r.jobs:
		return "submitted and unsubmitted do not add up to jobs"
	case r.delivered+r.failed+r.unsubmitted != r.jobs:
		return "delivered, failed and unsubmitted do not add up to jobs"
	}
	return ""
}
