package weave

// Deterministic, scheduler-backed tests for explicit scopes: scope, scope_report,
// async_scope, their typed (fn, arg, opts) forms and the .Fail_Fast shorthand.
//
// Determinism comes from gates, not from timing:
//   - the body waits until all submitted children have entered, then releases
//     them together, so a child cannot fail before the test set is complete;
//   - "wait for child j" checks that task's terminal state under the scheduler
//     lock, so publication order is fixed by the test rather than a defer flag;
//   - a child that must stay alive uses cancellable sleep and is confirmed parked
//     before the action that should cancel it. Safety waits have deadlines.
//
// Semantics checked here:
//   - a child is any task submitted by the body (spawn or async); started tasks
//     count success, failure, or cancellation, while pre-start cancellation is skipped;
//   - completed counts started children; skipped counts accepted children that
//     were held and cancelled before they ran;
//   - errors[i] holds the outcome of the i-th submitted child, whatever the
//     completion order;
//   - errors_written == submitted when a buffer is passed, 0 otherwise;
//   - winner is the zero-based submission index of the winning child, -1 otherwise;
//   - Fail_Fast and First_Complete return the first published triggering outcome;
//   - rejected == 0 (no launch is refused);
//   - Supervisor isolates child failures: no sibling is cancelled and the scope
//     returns .None when the body returns .None;
//   - Quorum returns .None once `quorum` children succeed, and returns the first
//     error as soon as success is impossible, cancelling what is still running;
//   - an error observed through await remains an await result and also counts as
//     the explicit scope child's failure.
//
// Every test takes the file-level mutex: the probe below is package state, and
// run() is serialised for this file the same way future_test.odin does it.

import "base:runtime"
import "core:sync"
import "core:testing"
import "core:time"

SCOPE_POLICY_MAX :: 8
SCOPE_POLICY_TIMEOUT :: 10 * time.Second
SCOPE_POLICY_SLEEP :: 5 * time.Second
// Marks Scope_Policy_Want.winner as unchecked.
SCOPE_POLICY_ANY_WINNER :: -100

scope_policy_test_mutex: sync.Mutex

Scope_Policy_Child :: struct {
	hang:        bool,
	wait_parked: bool,
	wait_gate:   bool,
	wait_for:    int,
	err:         Error,
}

Scope_Policy_Mode :: enum { Return, Await_Child, Sleep }

Scope_Policy_Probe :: struct {
	// Configuration, written by the app before the scope starts.
	children:    [SCOPE_POLICY_MAX]Scope_Policy_Child,
	count:       int,
	mode:        Scope_Policy_Mode,
	use_async:   bool,
	nested:      bool,
	observe:     int,
	deadline_ns: i64,
	body_task: Task_Token,
	// Shared between tasks; touched only through sync.atomic_*.
	released:    int,
	never:       int,
	parked:      int,
	enters:      int,
	exits:       int,
	inner_started: int,
	tokens:      [SCOPE_POLICY_MAX]Task_Token,
	// Written by one task, read by the app after the scope has drained.
	body_result:  Error,
	observed:     Error,
	inner_report: Scope_Report,
	inner_err:    Error,
	inner_errs:   [2]Error,
}

Scope_Policy_Failure :: struct {
	loc:   runtime.Source_Code_Location,
	what:  string,
	index: int,
	rep:   Scope_Report,
	err:   Error,
}

Scope_Policy_Want :: struct {
	submitted, succeeded, failed, cancelled, skipped, errors_written, winner: int,
	returned, first_error:                                                   Error,
	// Set when first_error is not part of the contract for that case.
	any_first: bool,
}

scope_policy_probe: Scope_Policy_Probe
scope_policy_failure: Scope_Policy_Failure

// ---- recording and checks -------------------------------------------------

scope_policy_record :: proc(loc: runtime.Source_Code_Location, what: string, rep: Scope_Report = {}, err: Error = .None, index := -1) -> Error {
	scope_policy_failure = {loc = loc, what = what, index = index, rep = rep, err = err}
	return .Invalid
}

scope_policy_check :: proc(ok: bool, loc := #caller_location) -> Error {
	if ok { return .None }
	return scope_policy_record(loc, "check")
}

scope_policy_expect :: proc(rep: Scope_Report, err: Error, want: Scope_Policy_Want, loc := #caller_location) -> Error {
	ok := rep.submitted == want.submitted &&
		rep.rejected == 0 &&
		rep.completed == want.succeeded + want.failed + want.cancelled &&
		rep.succeeded == want.succeeded &&
		rep.failed == want.failed &&
		rep.cancelled == want.cancelled &&
		rep.skipped == want.skipped &&
		rep.errors_written == want.errors_written &&
		(want.winner == SCOPE_POLICY_ANY_WINNER || rep.winner == want.winner) &&
		err == want.returned &&
		(want.any_first || rep.first_error == want.first_error)
	if ok { return .None }
	return scope_policy_record(loc, "scope report", rep, err)
}

scope_policy_expect_errors :: proc(got: []Error, want: []Error, loc := #caller_location) -> Error {
	if len(got) < len(want) { return scope_policy_record(loc, "errors too short") }
	for w, i in want {
		if got[i] != w { return scope_policy_record(loc, "errors[i]", err = got[i], index = i) }
	}
	return .None
}

// Every child that entered its body has also run its defers before the scope returned.
scope_policy_expect_drained :: proc(loc := #caller_location) -> Error {
	enters := sync.atomic_load(&scope_policy_probe.enters)
	exits := sync.atomic_load(&scope_policy_probe.exits)
	if enters == exits { return .None }
	return scope_policy_record(loc, "children not drained", index = enters)
}

scope_policy_check_report :: proc(rep: Scope_Report, err: Error, want: Scope_Policy_Want, loc := #caller_location) -> Error {
	scope_policy_expect(rep, err, want, loc) or_return
	return scope_policy_expect_drained(loc)
}

// ---- waiting --------------------------------------------------------------

// Waits until *flag is set. Returns the cancellation (or .Deadline) that ends the
// wait instead, so a cancelled child reports .Cancelled and a broken engine reports
// .Deadline rather than hanging.
scope_policy_wait_flag :: proc(flag: ^int) -> Error {
	for sync.atomic_load(flag) == 0 {
		if err := check_cancel(); err != .None { return err }
		if deadline_now_ns() >= scope_policy_probe.deadline_ns { return .Deadline }
		yield()
	}
	return .None
}

// Waits for the explicit scope body task to park. A flag set just
// before await/sleep is not enough: on another worker the sibling could run
// before the body has registered its wait.
scope_policy_wait_task_parked :: proc(token: Task_Token) -> Error {
	p := &scope_policy_probe
	for {
		if check_cancel() != .None { return .Cancelled }
		if deadline_now_ns() >= p.deadline_ns { return .Deadline }
		rt := tls_runtime
		if rt == nil { return .Invalid }
		sync.lock(&rt.mutex)
		parked := task_valid_locked(rt, token) && rt.tasks[token.slot].state == .Parked
		sync.unlock(&rt.mutex)
		if parked { return .None }
		yield()
	}
}

scope_policy_wait_owner_parked :: proc() -> Error {
	return scope_policy_wait_task_parked(scope_policy_probe.body_task)
}

scope_policy_wait_child_published :: proc(index: int) -> Error {
	p := &scope_policy_probe
	for {
		if check_cancel() != .None { return .Cancelled }
		if deadline_now_ns() >= p.deadline_ns { return .Deadline }
		rt := tls_runtime
		if rt == nil { return .Invalid }
		token := p.tokens[index]
		sync.lock(&rt.mutex)
		published := token.slot != 0 && (!task_valid_locked(rt, token) || rt.tasks[token.slot].state == .Complete)
		sync.unlock(&rt.mutex)
		if published { return .None }
		yield()
	}
}

// ---- children -------------------------------------------------------------

scope_policy_child :: proc(i: int) -> (int, Error) {
	p := &scope_policy_probe
	p.tokens[i] = current_task()
	if p.nested && i >= 2 { sync.atomic_add(&p.inner_started, 1) }
	sync.atomic_add(&p.enters, 1)
	defer sync.atomic_add(&p.exits, 1)
	if err := scope_policy_wait_flag(&p.released); err != .None { return i, err }
	c := p.children[i]
	if c.hang { return i, sleep(SCOPE_POLICY_SLEEP) }
	if c.wait_gate {
		if err := scope_policy_wait_flag(&p.parked); err != .None { return i, err }
	}
	if c.wait_parked {
		if err := scope_policy_wait_owner_parked(); err != .None { return i, err }
	}
	if c.wait_for >= 0 {
		if err := scope_policy_wait_child_published(c.wait_for); err != .None { return i, err }
	}
	return i, c.err
}

scope_policy_child_value :: proc(i: int) -> (int, Error) { return scope_policy_child(i) }

scope_policy_child_status :: proc(i: int) -> Error {
	_, err := scope_policy_child(i)
	return err
}

// Child with its own explicit scope. The inner scope's report and errors are
// kept for the app, so nested supervision can be checked after the outer drains.
scope_policy_nested_child :: proc(i: int) -> Error {
	p := &scope_policy_probe
	p.tokens[i] = current_task()
	sync.atomic_add(&p.enters, 1)
	defer sync.atomic_add(&p.exits, 1)
	if err := scope_policy_wait_flag(&p.released); err != .None { return err }
	errs: [2]Error
	rep, err := scope_report(scope_policy_inner_body, Scope_Options{policy = .Fail_Fast, errors = errs[:]})
	p.inner_report = rep
	p.inner_err = err
	p.inner_errs = errs
	return err
}

scope_policy_inner_body :: proc() -> Error {
	if err := spawn(scope_policy_child_status, 2); err != .None { return err }
	if err := spawn(scope_policy_child_status, 3); err != .None { return err }
	p := &scope_policy_probe
	for sync.atomic_load(&p.inner_started) < 2 {
		if deadline_now_ns() >= p.deadline_ns { return .Deadline }
		yield()
	}
	if err := scope_policy_wait_task_parked(p.tokens[2]); err != .None { return err }
	sync.atomic_store(&p.parked, 1)
	return .None
}

scope_policy_plain_status :: proc() -> Error { return .Unsupported }
scope_policy_plain_value :: proc() -> (int, Error) { return 7, .Closed }

// ---- bodies ---------------------------------------------------------------

// Submits probe.count children (child 0 first), releases them, then runs the
// configured tail. Submission precedes release, so the set is fixed before any
// child can fail.
scope_policy_body :: proc() -> Error {
	p := &scope_policy_probe
	p.body_task = current_task()
	futs: [SCOPE_POLICY_MAX]Future(int)
	for i in 0..<p.count {
		if p.nested && i == 0 {
			if err := spawn(scope_policy_nested_child, i); err != .None { return err }
		} else if p.use_async {
			futs[i] = async(scope_policy_child_value, i)
		} else if err := spawn(scope_policy_child_status, i); err != .None {
			return err
		}
	}
	// All direct children have entered and are parked on `released` before any
	// configured result can occur. This keeps started/skipped counts stable.
	for sync.atomic_load(&p.enters) < p.count {
		if deadline_now_ns() >= p.deadline_ns { return .Deadline }
		yield()
	}
	sync.atomic_store(&p.released, 1)
	for i in 0..<p.count {
		if p.children[i].wait_gate {
			for j in 0..<p.count {
				if p.children[j].hang {
					if err := scope_policy_wait_task_parked(p.tokens[j]); err != .None { return err }
					break
				}
			}
			sync.atomic_store(&p.parked, 1)
			break
		}
	}
	switch p.mode {
	case .Return:
		return .None
	case .Await_Child:
		sync.atomic_store(&p.parked, 1)
		_, err := await(futs[p.observe])
		p.observed = err
		return err
	case .Sleep:
		sync.atomic_store(&p.parked, 1)
		err := sleep(SCOPE_POLICY_SLEEP)
		p.body_result = err
		return err
	}
	return .None
}

scope_policy_typed_body :: proc(n: int) -> Error {
	scope_policy_probe.count = n
	return scope_policy_body()
}

scope_policy_spawn_plain_body :: proc() -> Error {
	return spawn(scope_policy_plain_status)
}

scope_policy_async_plain_body :: proc() -> Error {
	_ = async(scope_policy_plain_value)
	return .None
}

scope_policy_observe_plain_body :: proc() -> Error {
	f := async(scope_policy_plain_value)
	_, err := await(f)
	scope_policy_probe.observed = err
	return .None
}

// ---- configuration --------------------------------------------------------

scope_policy_clear :: proc() {
	p := &scope_policy_probe
	sync.atomic_store(&p.released, 0)
	sync.atomic_store(&p.never, 0)
	sync.atomic_store(&p.parked, 0)
	sync.atomic_store(&p.enters, 0)
	sync.atomic_store(&p.exits, 0)
	p.tokens = {}
	p.inner_started = 0
	p.body_result = .None
	p.observed = .None
	p.inner_err = .None
	p.deadline_ns = deadline_after(SCOPE_POLICY_TIMEOUT)
}

scope_policy_setup :: proc(count: int, mode := Scope_Policy_Mode.Return, use_async := false) {
	p := &scope_policy_probe
	p.children = {}
	for i in 0..<SCOPE_POLICY_MAX { p.children[i].wait_for = -1 }
	p.count = count
	p.mode = mode
	p.use_async = use_async
	p.nested = false
	p.observe = 0
	scope_policy_clear()
}

scope_policy_ok :: proc(i: int, wait_for := -1) {
	scope_policy_probe.children[i] = {wait_for = wait_for}
}

scope_policy_fail :: proc(i: int, err: Error, wait_for := -1, wait_parked := false) {
	scope_policy_probe.children[i] = {err = err, wait_for = wait_for, wait_parked = wait_parked}
}

scope_policy_hang :: proc(i: int) {
	scope_policy_probe.children[i] = {hang = true, wait_for = -1}
}

// ---- running --------------------------------------------------------------

// Runs the app once per worker count. One worker makes every interleaving
// cooperative; three exercises cross-worker wake-ups and cancellation.
scope_policy_run :: proc(t: ^testing.T, app: proc() -> Error, loc := #caller_location) {
	for workers in ([2]int{1, 3}) {
		scope_policy_failure = {}
		err := run(app, Options{workers = workers, max_tasks = 64})
		testing.expect_value(t, err, Error.None, loc)
		if err != .None {
			f := scope_policy_failure
			testing.expectf(t, false, "workers=%d: %s failed at %v (index %d): report=%v err=%v", workers, f.what, f.loc, f.index, f.rep, f.err, loc = loc)
		}
	}
}

// ---- Fail_Fast ------------------------------------------------------------

// The failing child is the first to finish. Its siblings hang until the scope
// cancels them, so the first error is .IO and the siblings report .Cancelled.
scope_policy_app_fail_fast :: proc() -> Error {
	scope_policy_setup(3)
	scope_policy_hang(0)
	scope_policy_fail(1, .IO)
	scope_policy_hang(2)
	errs: [3]Error
	rep, err := scope_report(scope_policy_body, Scope_Options{policy = .Fail_Fast, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 3, failed = 1, cancelled = 2, errors_written = 3, winner = -1, returned = .IO, first_error = .IO}) or_return
	return scope_policy_expect_errors(errs[:], []Error{.Cancelled, .IO, .Cancelled})
}

@(test)
test_scope_policy_fail_fast_cancels_siblings :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_fail_fast)
}

// The body is parked in await on a hanging child, so the await cannot be cut short
// by the scope. The sibling failure must cancel the hanging child, which wakes the
// await with .Cancelled. The body's .Cancelled must not replace the first error.
scope_policy_app_fail_fast_await :: proc() -> Error {
	scope_policy_setup(2, .Await_Child, true)
	scope_policy_hang(0)
	scope_policy_fail(1, .IO, wait_parked = true)
	errs: [2]Error
	rep, err := scope_report(scope_policy_body, Scope_Options{policy = .Fail_Fast, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 2, failed = 1, cancelled = 1, errors_written = 2, winner = -1, returned = .IO, first_error = .IO}) or_return
	scope_policy_check(scope_policy_probe.observed == .Cancelled) or_return
	return scope_policy_expect_errors(errs[:], []Error{.Cancelled, .IO})
}

@(test)
test_scope_policy_fail_fast_body_parked_on_await :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_fail_fast_await)
}

// The body is asleep in a cancellable sleep when the sibling fails. The sleep is
// bounded, so a body that is not woken returns .None and the check fails.
scope_policy_app_fail_fast_sleep :: proc() -> Error {
	scope_policy_setup(2, .Sleep)
	scope_policy_hang(0)
	scope_policy_fail(1, .IO, wait_parked = true)
	errs: [2]Error
	rep, err := scope_report(scope_policy_body, Scope_Options{policy = .Fail_Fast, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 2, failed = 1, cancelled = 1, errors_written = 2, winner = -1, returned = .IO, first_error = .IO}) or_return
	scope_policy_check(scope_policy_probe.body_result == .Cancelled) or_return
	return scope_policy_expect_errors(errs[:], []Error{.Cancelled, .IO})
}

@(test)
test_scope_policy_fail_fast_body_asleep :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_fail_fast_sleep)
}

// Zero options, the explicit .Fail_Fast shorthand, and async_scope must all give
// the same fail-fast result. Each call starts from a cleared probe.
scope_policy_app_shorthand :: proc() -> Error {
	scope_policy_setup(2)
	scope_policy_hang(0)
	scope_policy_fail(1, .IO)
	want := Scope_Policy_Want{submitted = 2, failed = 1, cancelled = 1, winner = -1, returned = .IO, first_error = .IO}

	scope_policy_clear()
	scope_policy_check(scope(scope_policy_body) == .IO) or_return
	scope_policy_check(scope_policy_expect_drained() == .None) or_return

	scope_policy_clear()
	rep, err := scope_report(scope_policy_body)
	scope_policy_check_report(rep, err, want) or_return

	scope_policy_clear()
	rep, err = scope_report(scope_policy_body, .Fail_Fast)
	scope_policy_check_report(rep, err, want) or_return

	scope_policy_clear()
	f := async_scope(scope_policy_body, .Fail_Fast)
	rep, err = await(f)
	return scope_policy_check_report(rep, err, want)
}

@(test)
test_scope_policy_fail_fast_shorthand_forms :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_shorthand)
}

// ---- Wait_All -------------------------------------------------------------

// Child 0 fails first; child 1 fails after it; child 2 must still succeed,
// because Wait_All does not cancel. The first error is child 0's.
scope_policy_app_wait_all :: proc() -> Error {
	scope_policy_setup(3)
	scope_policy_fail(0, .IO)
	scope_policy_fail(1, .Invalid, wait_for = 0)
	scope_policy_ok(2, wait_for = 1)
	errs: [3]Error
	rep, err := scope_report(scope_policy_body, Scope_Options{policy = .Wait_All, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 3, succeeded = 1, failed = 2, errors_written = 3, winner = -1, returned = .IO, first_error = .IO}) or_return
	return scope_policy_expect_errors(errs[:], []Error{.IO, .Invalid, .None})
}

@(test)
test_scope_policy_wait_all_does_not_cancel :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_wait_all)
}

scope_policy_order_body :: proc() -> Error {
	p := &scope_policy_probe
	p.body_task = current_task()
	f0 := async(scope_policy_child_value, 0)
	f1 := async(scope_policy_child_value, 1)
	sync.atomic_store(&p.released, 1)
	// Awaiting child 1 establishes that its error was published. Only then let
	// child 0 complete, so `first_error` has a deterministic publication order
	// despite child 0 having the lower launch index.
	_, _ = await(f1)
	sync.atomic_store(&p.parked, 1)
	_, _ = await(f0)
	return .None
}

// Child 1 publishes first even though child 0 was submitted first. The
// caller's error buffer remains indexed by submission; first_error follows
// publication order.
scope_policy_app_wait_all_order :: proc() -> Error {
	scope_policy_setup(2, .Return, true)
	scope_policy_probe.children[0] = {err = .IO, wait_gate = true, wait_for = -1}
	scope_policy_fail(1, .EOF)
	errs: [2]Error
	rep, err := scope_report(scope_policy_order_body, Scope_Options{policy = .Wait_All, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 2, failed = 2, errors_written = 2, winner = -1, returned = .EOF, first_error = .EOF}) or_return
	return scope_policy_expect_errors(errs[:], []Error{.IO, .EOF})
}

@(test)
test_scope_policy_wait_all_errors_by_submission :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_wait_all_order)
}

// ---- First_Complete -------------------------------------------------------

scope_policy_app_first_complete_failure :: proc() -> Error {
	scope_policy_setup(3)
	scope_policy_fail(0, .IO)
	scope_policy_hang(1)
	scope_policy_hang(2)
	errs: [3]Error
	rep, err := scope_report(scope_policy_body, Scope_Options{policy = .First_Complete, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 3, failed = 1, cancelled = 2, errors_written = 3, winner = 0, returned = .IO, first_error = .IO}) or_return
	return scope_policy_expect_errors(errs[:], []Error{.IO, .Cancelled, .Cancelled})
}

@(test)
test_scope_policy_first_complete_failure_wins :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_first_complete_failure)
}

scope_policy_app_first_complete_success :: proc() -> Error {
	scope_policy_setup(3)
	scope_policy_hang(0)
	scope_policy_ok(1)
	scope_policy_hang(2)
	errs: [3]Error
	rep, err := scope_report(scope_policy_body, Scope_Options{policy = .First_Complete, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 3, succeeded = 1, cancelled = 2, errors_written = 3, winner = 1, returned = .None, first_error = .None}) or_return
	return scope_policy_expect_errors(errs[:], []Error{.Cancelled, .None, .Cancelled})
}

@(test)
test_scope_policy_first_complete_success_winner :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_first_complete_success)
}

// ---- First_Success --------------------------------------------------------

// The first completion is a failure. It is interim: the scope keeps going and
// returns success when child 1 succeeds. The hanging child 2 is then cancelled.
scope_policy_app_first_success_interim :: proc() -> Error {
	scope_policy_setup(3)
	scope_policy_fail(0, .IO)
	scope_policy_ok(1, wait_for = 0)
	scope_policy_hang(2)
	errs: [3]Error
	rep, err := scope_report(scope_policy_body, Scope_Options{policy = .First_Success, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 3, succeeded = 1, failed = 1, cancelled = 1, errors_written = 3, winner = 1, returned = .None, any_first = true}) or_return
	return scope_policy_expect_errors(errs[:], []Error{.IO, .None, .Cancelled})
}

@(test)
test_scope_policy_first_success_interim_failure :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_first_success_interim)
}

// Nothing succeeds, so the scope fails with the first error and no winner.
scope_policy_app_first_success_none :: proc() -> Error {
	scope_policy_setup(3)
	scope_policy_fail(0, .IO)
	scope_policy_fail(1, .Invalid, wait_for = 0)
	scope_policy_fail(2, .EOF, wait_for = 1)
	errs: [3]Error
	rep, err := scope_report(scope_policy_body, Scope_Options{policy = .First_Success, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 3, failed = 3, errors_written = 3, winner = -1, returned = .IO, first_error = .IO}) or_return
	return scope_policy_expect_errors(errs[:], []Error{.IO, .Invalid, .EOF})
}

@(test)
test_scope_policy_first_success_all_fail :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_first_success_none)
}

// ---- Supervisor -----------------------------------------------------------

// Failures at children 0 and 2 stay contained. Children 1 and 3 run to success:
// neither is cancelled, and the supervising scope returns .None.
scope_policy_app_supervisor :: proc() -> Error {
	scope_policy_setup(4)
	scope_policy_fail(0, .IO)
	scope_policy_ok(1, wait_for = 0)
	scope_policy_fail(2, .Invalid, wait_for = 1)
	scope_policy_ok(3, wait_for = 2)
	errs: [4]Error
	rep, err := scope_report(scope_policy_body, Scope_Options{policy = .Supervisor, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 4, succeeded = 2, failed = 2, errors_written = 4, winner = -1, returned = .None, any_first = true}) or_return
	return scope_policy_expect_errors(errs[:], []Error{.IO, .None, .Invalid, .None})
}

@(test)
test_scope_policy_supervisor_isolation :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_supervisor)
}

// Outer supervisor. Child 0 is a nested explicit scope with Fail_Fast: its
// hanging grandchild is cancelled by the failing one and its error reaches the
// outer scope as a contained failure. Child 1 must still succeed.
scope_policy_app_nested :: proc() -> Error {
	scope_policy_setup(2)
	scope_policy_probe.nested = true
	scope_policy_ok(1, wait_for = 0)
	scope_policy_hang(2)
	scope_policy_fail(3, .IO)
	scope_policy_probe.children[3].wait_gate = true
	errs: [2]Error
	rep, err := scope_report(scope_policy_body, Scope_Options{policy = .Supervisor, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 2, succeeded = 1, failed = 1, errors_written = 2, winner = -1, returned = .None, any_first = true}) or_return
	scope_policy_expect_errors(errs[:], []Error{.IO, .None}) or_return

	p := &scope_policy_probe
	scope_policy_expect(p.inner_report, p.inner_err, Scope_Policy_Want{submitted = 2, failed = 1, cancelled = 1, errors_written = 2, winner = -1, returned = .IO, first_error = .IO}) or_return
	return scope_policy_expect_errors(p.inner_errs[:], []Error{.Cancelled, .IO})
}

@(test)
test_scope_policy_nested_supervision :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_nested)
}

// ---- Quorum ---------------------------------------------------------------

// Two of three succeed. Every child runs to its own outcome, so the quorum
// result does not depend on cancellation.
scope_policy_app_quorum_success :: proc() -> Error {
	scope_policy_setup(3)
	scope_policy_ok(0)
	scope_policy_fail(1, .IO, wait_for = 0)
	scope_policy_ok(2, wait_for = 1)
	errs: [3]Error
	rep, err := scope_report(scope_policy_body, Scope_Options{policy = .Quorum, quorum = 2, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 3, succeeded = 2, failed = 1, errors_written = 3, winner = SCOPE_POLICY_ANY_WINNER, returned = .None, any_first = true}) or_return
	return scope_policy_expect_errors(errs[:], []Error{.None, .IO, .None})
}

@(test)
test_scope_policy_quorum_success :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_quorum_success)
}

// Two failures leave one child for a quorum of two. The result is impossible, so
// the scope returns the first error and cancels the child still hanging.
scope_policy_app_quorum_impossible :: proc() -> Error {
	scope_policy_setup(3)
	scope_policy_probe.children[0] = {err = .IO, wait_gate = true, wait_for = -1}
	scope_policy_fail(1, .Invalid, wait_for = 0)
	scope_policy_hang(2)
	errs: [3]Error
	rep, err := scope_report(scope_policy_body, Scope_Options{policy = .Quorum, quorum = 2, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 3, failed = 2, cancelled = 1, errors_written = 3, winner = SCOPE_POLICY_ANY_WINNER, returned = .IO, first_error = .IO}) or_return
	return scope_policy_expect_errors(errs[:], []Error{.IO, .Invalid, .Cancelled})
}

@(test)
test_scope_policy_quorum_impossible :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_quorum_impossible)
}

// A body failure cancels every started direct child. The body's error becomes
// the scope result; first_error continues to describe child and launch errors.
scope_policy_body_failure_body :: proc() -> Error {
	p := &scope_policy_probe
	p.body_task = current_task()
	_ = async(scope_policy_child_value, 0)
	_ = async(scope_policy_child_value, 1)
	for sync.atomic_load(&p.enters) < 2 {
		if deadline_now_ns() >= p.deadline_ns { return .Deadline }
		yield()
	}
	sync.atomic_store(&p.released, 1)
	for i in 0..<2 {
		if err := scope_policy_wait_task_parked(p.tokens[i]); err != .None { return err }
	}
	return .Invalid
}

scope_policy_app_body_failure :: proc() -> Error {
	scope_policy_setup(2)
	scope_policy_hang(0)
	scope_policy_hang(1)
	errs: [2]Error
	rep, err := scope_report(scope_policy_body_failure_body,
		Scope_Options{policy = .Wait_All, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 2, cancelled = 2, errors_written = 2, winner = -1, returned = .Invalid, first_error = .None}) or_return
	return scope_policy_expect_errors(errs[:], []Error{.Cancelled, .Cancelled})
}

@(test)
test_scope_policy_body_failure_cancels_children :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_body_failure)
}

// Child 0 owns the only concurrency permit and is parked. Child 1 is held and
// is cancelled/joined directly by the body; it is skipped without ever running.
scope_policy_held_cancel_body :: proc() -> Error {
	p := &scope_policy_probe
	p.body_task = current_task()
	f0 := async(scope_policy_child_value, 0)
	f1 := async(scope_policy_child_value, 1)
	for sync.atomic_load(&p.enters) < 1 {
		if deadline_now_ns() >= p.deadline_ns { return .Deadline }
		yield()
	}
	sync.atomic_store(&p.released, 1)
	if err := scope_policy_wait_task_parked(p.tokens[0]); err != .None { return err }
	if err := cancel_and_join(f1); err != .Cancelled { return .Invalid }
	if err := cancel_and_join(f0); err != .Cancelled { return .Invalid }
	return .None
}

scope_policy_app_held_cancel :: proc() -> Error {
	scope_policy_setup(2)
	scope_policy_hang(0)
	scope_policy_hang(1)
	errs: [2]Error
	rep, err := scope_report(scope_policy_held_cancel_body,
		Scope_Options{policy = .Supervisor, max_concurrency = 1, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 2, cancelled = 1, skipped = 1, errors_written = 2, winner = -1, returned = .None, any_first = true}) or_return
	return scope_policy_expect_errors(errs[:], []Error{.Cancelled, .Cancelled})
}

@(test)
test_scope_policy_cancel_join_held_child_while_sibling_parked :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_held_cancel)
}

// ---- typed and spawn/async error forms ------------------------------------

// A spawned proc() -> Error counts as a child failure.
scope_policy_app_spawn_error :: proc() -> Error {
	scope_policy_setup(0)
	errs: [1]Error
	rep, err := scope_report(scope_policy_spawn_plain_body, Scope_Options{policy = .Wait_All, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 1, failed = 1, errors_written = 1, winner = -1, returned = .Unsupported, first_error = .Unsupported}) or_return
	return scope_policy_expect_errors(errs[:], []Error{.Unsupported})
}

// An unobserved async (T, Error) child that fails counts as a child failure.
scope_policy_app_async_error :: proc() -> Error {
	scope_policy_setup(0)
	errs: [1]Error
	rep, err := scope_report(scope_policy_async_plain_body, Scope_Options{policy = .Wait_All, errors = errs[:]})
	scope_policy_check_report(rep, err, Scope_Policy_Want{submitted = 1, failed = 1, errors_written = 1, winner = -1, returned = .Closed, first_error = .Closed}) or_return
	return scope_policy_expect_errors(errs[:], []Error{.Closed})
}

// An async (T, Error) child still returns its error through await, and its
// failure also contributes to the explicit scope policy.
scope_policy_app_observed_error :: proc() -> Error {
	scope_policy_setup(0)
	err := scope(scope_policy_observe_plain_body, Scope_Options{policy = .Wait_All})
	scope_policy_check(err == .Closed) or_return
	scope_policy_check(scope_policy_probe.observed == .Closed) or_return
	return scope_policy_expect_drained()
}

@(test)
test_scope_policy_typed_and_spawn_errors :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_spawn_error)
	scope_policy_run(t, scope_policy_app_async_error)
	scope_policy_run(t, scope_policy_app_observed_error)
}

// Typed (fn, arg, opts) forms of scope, scope_report and async_scope pass the
// argument through and report the same counts as the untyped forms.
scope_policy_app_typed :: proc() -> Error {
	scope_policy_setup(0)
	for i in 0..<3 { scope_policy_ok(i) }
	errs: [3]Error
	opts := Scope_Options{policy = .Wait_All, errors = errs[:]}
	want := Scope_Policy_Want{submitted = 3, succeeded = 3, errors_written = 3, winner = -1, returned = .None, first_error = .None}

	scope_policy_check(scope(scope_policy_typed_body, 3, opts) == .None) or_return
	scope_policy_check(scope_policy_expect_drained() == .None) or_return
	scope_policy_check(scope_policy_probe.count == 3) or_return
	scope_policy_expect_errors(errs[:], []Error{.None, .None, .None}) or_return

	scope_policy_clear()
	errs = {}
	rep, err := scope_report(scope_policy_typed_body, 3, opts)
	scope_policy_check_report(rep, err, want) or_return
	scope_policy_expect_errors(errs[:], []Error{.None, .None, .None}) or_return

	scope_policy_clear()
	errs = {}
	f := async_scope(scope_policy_typed_body, 3, opts)
	rep, err = await(f)
	scope_policy_check_report(rep, err, want) or_return
	return scope_policy_expect_errors(errs[:], []Error{.None, .None, .None})
}

@(test)
test_scope_policy_typed_argument_forms :: proc(t: ^testing.T) {
	sync.guard(&scope_policy_test_mutex)
	scope_policy_run(t, scope_policy_app_typed)
}
