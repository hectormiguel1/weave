#+test
package weave

// Deterministic, scheduler-backed tests for explicit scopes: scope, scope_report,
// async_scope, their typed (fn, arg, opts) forms and the .Fail_Fast shorthand.
//
// Determinism comes from gates, not timing:
//   - the body waits until all submitted children enter, then releases them
//     together so no child can fail before the test set is complete;
//   - wait_for checks a child's terminal state under the scheduler lock, fixing
//     publication order without a defer flag;
//   - children that must stay alive use cancellable sleep and are confirmed
//     parked before cancellation. Safety waits have deadlines.
//
// Every test takes scope_policy_test_mutex because probe state is package-level.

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
	wait_for:    Maybe(int),
	err:         Error,
}

Scope_Policy_Mode :: enum { Return, Await_Child, Sleep }

Scope_Policy_Probe :: struct {
	// Configuration written before the scope starts.
	children:      [SCOPE_POLICY_MAX]Scope_Policy_Child,
	count:         int,
	mode:          Scope_Policy_Mode,
	use_async:     bool,
	nested:        bool,
	deadline_ns:   i64,
	body_task:     Task_Token,
	// Shared across tasks; accessed only through sync.atomic_*.
	released:      int,
	parked:        int,
	enters:        int,
	exits:         int,
	inner_started: int,
	tokens:        [SCOPE_POLICY_MAX]Task_Token,
	// Written by one task, read after the scope drains.
	body_result:   Error,
	observed:      Error,
	inner_report:  Scope_Report,
	inner_err:     Error,
	inner_errs:    [2]Error,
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
	returned, first_error:                                                    Error,
	// Set when first_error is not part of the contract for that case.
	any_first: bool,
}

Scope_Policy_Case :: struct {
	name:            string,
	policy:          Scope_Policy,
	quorum:          int,
	max_concurrency: int,
	body:            proc() -> Error, // nil uses scope_policy_body
	count:           int,             // 0 uses len(children)
	mode:            Scope_Policy_Mode,
	use_async:       bool,
	nested:          bool,
	children:        []Scope_Policy_Child,
	want:            Scope_Policy_Want,
	want_errors:     []Error,
	// Checked when != .None.
	expect_observed: Error,
	expect_body_err: Error,
	check_inner:     bool,
	inner_want:      Scope_Policy_Want,
	inner_errors:    []Error,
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

// Every child that entered its body ran its defers before the scope returned.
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

scope_policy_wait_count :: proc(counter: ^int, want: int) -> Error {
	for sync.atomic_load(counter) < want {
		if deadline_now_ns() >= scope_policy_probe.deadline_ns { return .Deadline }
		yield()
	}
	return .None
}

// Returns cancellation or .Deadline so cancelled children report .Cancelled
// and a broken engine fails instead of hanging.
scope_policy_wait_flag :: proc(flag: ^int) -> Error {
	for sync.atomic_load(flag) == 0 {
		if err := check_cancel(); err != .None { return err }
		if deadline_now_ns() >= scope_policy_probe.deadline_ns { return .Deadline }
		yield()
	}
	return .None
}

// Confirms task is parked in scheduler state; setting a flag before await/sleep
// can let another worker run before the wait is registered.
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
		if err := scope_policy_wait_task_parked(p.body_task); err != .None { return i, err }
	}
	if target, ok := c.wait_for.?; ok {
		if err := scope_policy_wait_child_published(target); err != .None { return i, err }
	}
	return i, c.err
}

scope_policy_child_value :: proc(i: int) -> (int, Error) { return scope_policy_child(i) }

scope_policy_child_status :: proc(i: int) -> Error {
	_, err := scope_policy_child(i)
	return err
}

// Child owning an inner Fail_Fast scope; saves inner results for outer checks.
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
	scope_policy_wait_count(&p.inner_started, 2) or_return
	scope_policy_wait_task_parked(p.tokens[2]) or_return
	sync.atomic_store(&p.parked, 1)
	return .None
}

scope_policy_plain_status :: proc() -> Error { return .Unsupported }
scope_policy_plain_value :: proc() -> (int, Error) { return 7, .Closed }

// ---- bodies ---------------------------------------------------------------

scope_policy_body :: proc() -> Error {
	p := &scope_policy_probe
	p.body_task = current_task()
	futs: [SCOPE_POLICY_MAX]Future(int)
	for i in 0..<p.count {
		if p.nested && i == 0 {
			spawn(scope_policy_nested_child, i) or_return
		} else if p.use_async {
			futs[i] = async(scope_policy_child_value, i)
		} else {
			spawn(scope_policy_child_status, i) or_return
		}
	}
	scope_policy_wait_count(&p.enters, p.count) or_return
	sync.atomic_store(&p.released, 1)
	for i in 0..<p.count {
		if p.children[i].wait_gate {
			for j in 0..<p.count {
				if p.children[j].hang {
					scope_policy_wait_task_parked(p.tokens[j]) or_return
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
		_, err := await(futs[0])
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

// Awaits child 1 before letting child 0 finish so first_error reflects
// publication order despite child 0 having the lower launch index.
scope_policy_order_body :: proc() -> Error {
	p := &scope_policy_probe
	p.body_task = current_task()
	f0 := async(scope_policy_child_value, 0)
	f1 := async(scope_policy_child_value, 1)
	sync.atomic_store(&p.released, 1)
	_, _ = await(f1)
	sync.atomic_store(&p.parked, 1)
	_, _ = await(f0)
	return .None
}

scope_policy_body_failure_body :: proc() -> Error {
	p := &scope_policy_probe
	p.body_task = current_task()
	_ = async(scope_policy_child_value, 0)
	_ = async(scope_policy_child_value, 1)
	scope_policy_wait_count(&p.enters, 2) or_return
	sync.atomic_store(&p.released, 1)
	for i in 0..<2 {
		scope_policy_wait_task_parked(p.tokens[i]) or_return
	}
	return .Invalid
}

// Child 0 holds the sole permit; child 1 is held and cancelled/joined before starting.
scope_policy_held_cancel_body :: proc() -> Error {
	p := &scope_policy_probe
	p.body_task = current_task()
	f0 := async(scope_policy_child_value, 0)
	f1 := async(scope_policy_child_value, 1)
	scope_policy_wait_count(&p.enters, 1) or_return
	sync.atomic_store(&p.released, 1)
	scope_policy_wait_task_parked(p.tokens[0]) or_return
	if cancel_and_join(f1) != .Cancelled { return .Invalid }
	if cancel_and_join(f0) != .Cancelled { return .Invalid }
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

// ---- configuration and runners --------------------------------------------

scope_policy_clear :: proc() {
	p := &scope_policy_probe
	sync.atomic_store(&p.released, 0)
	sync.atomic_store(&p.parked, 0)
	sync.atomic_store(&p.enters, 0)
	sync.atomic_store(&p.exits, 0)
	sync.atomic_store(&p.inner_started, 0)
	p.tokens = {}
	p.body_task = {}
	p.body_result = .None
	p.observed = .None
	p.inner_report = {}
	p.inner_err = .None
	p.inner_errs = {}
	p.deadline_ns = deadline_after(SCOPE_POLICY_TIMEOUT)
}

scope_policy_setup :: proc(children: []Scope_Policy_Child, count := -1, mode := Scope_Policy_Mode.Return, use_async := false, nested := false) {
	p := &scope_policy_probe
	p.children = {}
	for child, i in children { p.children[i] = child }
	p.count = count if count >= 0 else len(children)
	p.mode = mode
	p.use_async = use_async
	p.nested = nested
	scope_policy_clear()
}

// One worker makes interleavings cooperative; three exercise cross-worker wake-ups.
scope_policy_run :: proc(t: ^testing.T, app: proc(^Scope_Policy_Case) -> Error, name: string, c: ^Scope_Policy_Case = nil, loc := #caller_location) {
	sync.guard(&scope_policy_test_mutex)
	for workers in ([2]int{1, 3}) {
		scope_policy_failure = {}
		err := run_with_data(app, c, Options{workers = workers, max_tasks = 64})
		testing.expect_value(t, err, Error.None, loc)
		if err != .None {
			f := scope_policy_failure
			testing.expectf(t, false, "%s workers=%d: %s failed at %v (index %d): report=%v err=%v", name, workers, f.what, f.loc, f.index, f.rep, f.err, loc = loc)
		}
	}
}

scope_policy_case_app :: proc(c: ^Scope_Policy_Case) -> Error {
	count := c.count if c.count > 0 else len(c.children)
	scope_policy_setup(c.children, count, c.mode, c.use_async, c.nested)
	errs: [SCOPE_POLICY_MAX]Error
	body := c.body if c.body != nil else scope_policy_body
	opts := Scope_Options{
		policy          = c.policy,
		quorum          = c.quorum,
		max_concurrency = c.max_concurrency,
		errors          = errs[:len(c.want_errors)],
	}
	rep, err := scope_report(body, opts)
	scope_policy_check_report(rep, err, c.want) or_return
	if c.expect_observed != .None {
		scope_policy_check(scope_policy_probe.observed == c.expect_observed) or_return
	}
	if c.expect_body_err != .None {
		scope_policy_check(scope_policy_probe.body_result == c.expect_body_err) or_return
	}
	scope_policy_expect_errors(errs[:len(c.want_errors)], c.want_errors) or_return
	if c.check_inner {
		p := &scope_policy_probe
		scope_policy_expect(p.inner_report, p.inner_err, c.inner_want) or_return
		scope_policy_expect_errors(p.inner_errs[:], c.inner_errors) or_return
	}
	return .None
}

// ---- tests ----------------------------------------------------------------

@(test)
test_scope_policy_cases :: proc(t: ^testing.T) {
	cases := []Scope_Policy_Case{
		{
			name        = "fail_fast_cancels_siblings",
			policy      = .Fail_Fast,
			children    = {{hang = true}, {err = .IO}, {hang = true}},
			want        = {submitted = 3, failed = 1, cancelled = 2, errors_written = 3, winner = -1, returned = .IO, first_error = .IO},
			want_errors = {.Cancelled, .IO, .Cancelled},
		},
		{
			// Body parked in await wakes with .Cancelled; body cancel must not replace first_error.
			name            = "fail_fast_body_parked_on_await",
			policy          = .Fail_Fast,
			mode            = .Await_Child,
			use_async       = true,
			children        = {{hang = true}, {err = .IO, wait_parked = true}},
			want            = {submitted = 2, failed = 1, cancelled = 1, errors_written = 2, winner = -1, returned = .IO, first_error = .IO},
			want_errors     = {.Cancelled, .IO},
			expect_observed = .Cancelled,
		},
		{
			name            = "fail_fast_body_asleep",
			policy          = .Fail_Fast,
			mode            = .Sleep,
			children        = {{hang = true}, {err = .IO, wait_parked = true}},
			want            = {submitted = 2, failed = 1, cancelled = 1, errors_written = 2, winner = -1, returned = .IO, first_error = .IO},
			want_errors     = {.Cancelled, .IO},
			expect_body_err = .Cancelled,
		},
		{
			name        = "wait_all_does_not_cancel",
			policy      = .Wait_All,
			children    = {{err = .IO}, {err = .Invalid, wait_for = 0}, {wait_for = 1}},
			want        = {submitted = 3, succeeded = 1, failed = 2, errors_written = 3, winner = -1, returned = .IO, first_error = .IO},
			want_errors = {.IO, .Invalid, .None},
		},
		{
			name        = "wait_all_errors_by_submission",
			policy      = .Wait_All,
			body        = scope_policy_order_body,
			use_async   = true,
			children    = {{err = .IO, wait_gate = true}, {err = .EOF}},
			want        = {submitted = 2, failed = 2, errors_written = 2, winner = -1, returned = .EOF, first_error = .EOF},
			want_errors = {.IO, .EOF},
		},
		{
			name        = "first_complete_failure_wins",
			policy      = .First_Complete,
			children    = {{err = .IO}, {hang = true}, {hang = true}},
			want        = {submitted = 3, failed = 1, cancelled = 2, errors_written = 3, winner = 0, returned = .IO, first_error = .IO},
			want_errors = {.IO, .Cancelled, .Cancelled},
		},
		{
			name        = "first_complete_success_winner",
			policy      = .First_Complete,
			children    = {{hang = true}, {}, {hang = true}},
			want        = {submitted = 3, succeeded = 1, cancelled = 2, errors_written = 3, winner = 1, returned = .None, first_error = .None},
			want_errors = {.Cancelled, .None, .Cancelled},
		},
		{
			name        = "first_success_interim_failure",
			policy      = .First_Success,
			children    = {{err = .IO}, {wait_for = 0}, {hang = true}},
			want        = {submitted = 3, succeeded = 1, failed = 1, cancelled = 1, errors_written = 3, winner = 1, returned = .None, any_first = true},
			want_errors = {.IO, .None, .Cancelled},
		},
		{
			name        = "first_success_all_fail",
			policy      = .First_Success,
			children    = {{err = .IO}, {err = .Invalid, wait_for = 0}, {err = .EOF, wait_for = 1}},
			want        = {submitted = 3, failed = 3, errors_written = 3, winner = -1, returned = .IO, first_error = .IO},
			want_errors = {.IO, .Invalid, .EOF},
		},
		{
			name        = "supervisor_isolation",
			policy      = .Supervisor,
			children    = {{err = .IO}, {wait_for = 0}, {err = .Invalid, wait_for = 1}, {wait_for = 2}},
			want        = {submitted = 4, succeeded = 2, failed = 2, errors_written = 4, winner = -1, returned = .None, any_first = true},
			want_errors = {.IO, .None, .Invalid, .None},
		},
		{
			// Outer supervisor contains child 0's inner Fail_Fast failure while child 1 succeeds.
			name         = "nested_supervision",
			policy       = .Supervisor,
			count        = 2,
			nested       = true,
			children     = {{}, {wait_for = 0}, {hang = true}, {err = .IO, wait_gate = true}},
			want         = {submitted = 2, succeeded = 1, failed = 1, errors_written = 2, winner = -1, returned = .None, any_first = true},
			want_errors  = {.IO, .None},
			check_inner  = true,
			inner_want   = {submitted = 2, failed = 1, cancelled = 1, errors_written = 2, winner = -1, returned = .IO, first_error = .IO},
			inner_errors = {.Cancelled, .IO},
		},
		{
			name        = "quorum_success",
			policy      = .Quorum,
			quorum      = 2,
			children    = {{}, {err = .IO, wait_for = 0}, {wait_for = 1}},
			want        = {submitted = 3, succeeded = 2, failed = 1, errors_written = 3, winner = SCOPE_POLICY_ANY_WINNER, returned = .None, any_first = true},
			want_errors = {.None, .IO, .None},
		},
		{
			name        = "quorum_impossible",
			policy      = .Quorum,
			quorum      = 2,
			children    = {{err = .IO, wait_gate = true}, {err = .Invalid, wait_for = 0}, {hang = true}},
			want        = {submitted = 3, failed = 2, cancelled = 1, errors_written = 3, winner = SCOPE_POLICY_ANY_WINNER, returned = .IO, first_error = .IO},
			want_errors = {.IO, .Invalid, .Cancelled},
		},
		{
			name        = "body_failure_cancels_children",
			policy      = .Wait_All,
			body        = scope_policy_body_failure_body,
			children    = {{hang = true}, {hang = true}},
			want        = {submitted = 2, cancelled = 2, errors_written = 2, winner = -1, returned = .Invalid, first_error = .None},
			want_errors = {.Cancelled, .Cancelled},
		},
		{
			name            = "cancel_join_held_child_while_sibling_parked",
			policy          = .Supervisor,
			max_concurrency = 1,
			body            = scope_policy_held_cancel_body,
			children        = {{hang = true}, {hang = true}},
			want            = {submitted = 2, cancelled = 1, skipped = 1, errors_written = 2, winner = -1, returned = .None, any_first = true},
			want_errors     = {.Cancelled, .Cancelled},
		},
		{
			name        = "spawn_error",
			policy      = .Wait_All,
			body        = scope_policy_spawn_plain_body,
			want        = {submitted = 1, failed = 1, errors_written = 1, winner = -1, returned = .Unsupported, first_error = .Unsupported},
			want_errors = {.Unsupported},
		},
		{
			name        = "async_error",
			policy      = .Wait_All,
			body        = scope_policy_async_plain_body,
			want        = {submitted = 1, failed = 1, errors_written = 1, winner = -1, returned = .Closed, first_error = .Closed},
			want_errors = {.Closed},
		},
	}

	for &c in cases do scope_policy_run(t, scope_policy_case_app, c.name, &c)
}

// Zero options, .Fail_Fast shorthand, and async_scope match.
scope_policy_app_shorthand :: proc(_: ^Scope_Policy_Case) -> Error {
	scope_policy_setup({{hang = true}, {err = .IO}})
	want := Scope_Policy_Want{submitted = 2, failed = 1, cancelled = 1, winner = -1, returned = .IO, first_error = .IO}

	scope_policy_clear()
	scope_policy_check(scope(scope_policy_body) == .IO) or_return
	scope_policy_expect_drained() or_return

	scope_policy_clear()
	rep, err := scope_report(scope_policy_body)
	scope_policy_check_report(rep, err, want) or_return

	scope_policy_clear()
	rep, err = scope_report(scope_policy_body, .Fail_Fast)
	scope_policy_check_report(rep, err, want) or_return

	scope_policy_clear()
	rep, err = await(async_scope(scope_policy_body, .Fail_Fast))
	return scope_policy_check_report(rep, err, want)
}

@(test)
test_scope_policy_fail_fast_shorthand_forms :: proc(t: ^testing.T) {
	scope_policy_run(t, scope_policy_app_shorthand, "fail_fast_shorthand_forms")
}

// Observed async (T, Error) error stays an await result and counts for the scope.
scope_policy_app_observed_error :: proc(_: ^Scope_Policy_Case) -> Error {
	scope_policy_setup({})
	scope_policy_check(scope(scope_policy_observe_plain_body, Scope_Options{policy = .Wait_All}) == .Closed) or_return
	scope_policy_check(scope_policy_probe.observed == .Closed) or_return
	return scope_policy_expect_drained()
}

@(test)
test_scope_policy_observed_async_error :: proc(t: ^testing.T) {
	scope_policy_run(t, scope_policy_app_observed_error, "observed_async_error")
}

// Typed (fn, arg, opts) forms pass arg through and match untyped reports.
scope_policy_app_typed :: proc(_: ^Scope_Policy_Case) -> Error {
	scope_policy_setup({{}, {}, {}}, count = 0)
	errs: [3]Error
	opts := Scope_Options{policy = .Wait_All, errors = errs[:]}
	want := Scope_Policy_Want{submitted = 3, succeeded = 3, errors_written = 3, winner = -1, returned = .None, first_error = .None}
	want_errs := []Error{.None, .None, .None}

	scope_policy_check(scope(scope_policy_typed_body, 3, opts) == .None) or_return
	scope_policy_expect_drained() or_return
	scope_policy_check(scope_policy_probe.count == 3) or_return
	scope_policy_expect_errors(errs[:], want_errs) or_return

	scope_policy_clear()
	errs = {}
	rep, err := scope_report(scope_policy_typed_body, 3, opts)
	scope_policy_check_report(rep, err, want) or_return
	scope_policy_expect_errors(errs[:], want_errs) or_return

	scope_policy_clear()
	errs = {}
	rep, err = await(async_scope(scope_policy_typed_body, 3, opts))
	scope_policy_check_report(rep, err, want) or_return
	return scope_policy_expect_errors(errs[:], want_errs)
}

@(test)
test_scope_policy_typed_argument_forms :: proc(t: ^testing.T) {
	scope_policy_run(t, scope_policy_app_typed, "typed_argument_forms")
}
