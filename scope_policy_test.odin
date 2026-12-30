package weave

// Deterministic, scheduler-backed tests for explicit scopes.

import "base:runtime"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
SCOPE_POLICY_MAX :: 8
@(private = "file")
SCOPE_POLICY_TIMEOUT :: 10 * time.Second
@(private = "file")
SCOPE_POLICY_SLEEP :: 5 * time.Second
@(private = "file")
SCOPE_POLICY_ANY_WINNER :: -100

scope_policy_test_mutex: sync.Mutex

@(private = "file")
Scope_Policy_Child :: struct {
	hang, wait_parked, wait_gate: bool,
	wait_for:                     Maybe(int),
	err:                          Error,
}

@(private = "file")
Scope_Policy_Mode :: enum { Return, Await_Child, Sleep }

@(private = "file")
Scope_Policy_Probe :: struct {
	children:      [SCOPE_POLICY_MAX]Scope_Policy_Child,
	count:         int,
	mode:          Scope_Policy_Mode,
	use_async:     bool,
	nested:        bool,
	deadline_ns:   i64,
	body_task:     Task_Token,
	released:      int,
	parked:        int,
	enters:        int,
	exits:         int,
	inner_started: int,
	tokens:        [SCOPE_POLICY_MAX]Task_Token,
	body_result:   Error,
	observed:      Error,
	inner_report:  Scope_Report,
	inner_err:     Error,
	inner_errs:    [2]Error,
}

@(private = "file")
Scope_Policy_Failure :: struct {
	loc:   runtime.Source_Code_Location,
	what:  string,
	index: int,
	rep:   Scope_Report,
	err:   Error,
}

@(private = "file")
Scope_Policy_Want :: struct {
	submitted, succeeded, failed, cancelled, skipped, errors_written, winner: int,
	returned, first_error:                                                    Error,
	any_first:                                                                bool,
}

@(private = "file")
Scope_Policy_Case :: struct {
	name:            string,
	policy:          Scope_Policy,
	quorum:          int,
	max_concurrency: int,
	body:            proc() -> Error,
	count:           int,
	mode:            Scope_Policy_Mode,
	use_async:       bool,
	nested:          bool,
	children:        []Scope_Policy_Child,
	want:            Scope_Policy_Want,
	want_errors:     []Error,
	expect_observed: Error,
	expect_body_err: Error,
	check_inner:     bool,
	inner_want:      Scope_Policy_Want,
	inner_errors:    []Error,
}

@(private = "file")
scope_policy_probe: Scope_Policy_Probe
@(private = "file")
scope_policy_failure: Scope_Policy_Failure

@(private = "file")
sp_record :: proc(loc: runtime.Source_Code_Location, what: string, rep: Scope_Report = {}, err: Error = .None, index := -1) -> Error {
	scope_policy_failure = {loc = loc, what = what, index = index, rep = rep, err = err}
	return .Invalid
}

@(private = "file")
sp_check :: proc(ok: bool, loc := #caller_location) -> Error {
	return .None if ok else sp_record(loc, "check")
}

@(private = "file")
sp_expect :: proc(rep: Scope_Report, err: Error, w: Scope_Policy_Want, loc := #caller_location) -> Error {
	ok := rep.submitted == w.submitted && rep.rejected == 0 &&
		rep.completed == w.succeeded + w.failed + w.cancelled &&
		rep.succeeded == w.succeeded && rep.failed == w.failed &&
		rep.cancelled == w.cancelled && rep.skipped == w.skipped &&
		rep.errors_written == w.errors_written &&
		(w.winner == SCOPE_POLICY_ANY_WINNER || rep.winner == w.winner) &&
		err == w.returned && (w.any_first || rep.first_error == w.first_error)
	return .None if ok else sp_record(loc, "scope report", rep, err)
}

@(private = "file")
sp_expect_errors :: proc(got, want: []Error, loc := #caller_location) -> Error {
	if len(got) < len(want) { return sp_record(loc, "errors too short") }
	for w, i in want {
		if got[i] != w { return sp_record(loc, "errors[i]", err = got[i], index = i) }
	}
	return .None
}

@(private = "file")
sp_expect_drained :: proc(loc := #caller_location) -> Error {
	enters := sync.atomic_load(&scope_policy_probe.enters)
	if enters == sync.atomic_load(&scope_policy_probe.exits) { return .None }
	return sp_record(loc, "children not drained", index = enters)
}

@(private = "file")
sp_check_report :: proc(rep: Scope_Report, err: Error, w: Scope_Policy_Want, loc := #caller_location) -> Error {
	sp_expect(rep, err, w, loc) or_return
	return sp_expect_drained(loc)
}

@(private = "file")
sp_wait_count :: proc(counter: ^int, want: int) -> Error {
	for sync.atomic_load(counter) < want {
		if deadline_now_ns() >= scope_policy_probe.deadline_ns { return .Deadline }
		yield()
	}
	return .None
}

@(private = "file")
sp_wait_flag :: proc(flag: ^int) -> Error {
	for sync.atomic_load(flag) == 0 {
		check_cancel() or_return
		if deadline_now_ns() >= scope_policy_probe.deadline_ns { return .Deadline }
		yield()
	}
	return .None
}

@(private = "file")
sp_wait_task :: proc(token: Task_Token, want_published: bool) -> Error {
	p := &scope_policy_probe
	for {
		check_cancel() or_return
		if deadline_now_ns() >= p.deadline_ns { return .Deadline }
		rt := tls_runtime
		if rt == nil { return .Invalid }
		sync.lock(&rt.mutex)
		done := token.slot != 0 && (!task_valid_locked(rt, token) || rt.tasks[token.slot].state == .Complete) if want_published else
			(task_valid_locked(rt, token) && rt.tasks[token.slot].state == .Parked)
		sync.unlock(&rt.mutex)
		if done { return .None }
		yield()
	}
}

@(private = "file")
sp_child :: proc(i: int) -> (idx: int, err: Error) {
	p := &scope_policy_probe
	p.tokens[i] = current_task()
	if p.nested && i >= 2 { sync.atomic_add(&p.inner_started, 1) }
	sync.atomic_add(&p.enters, 1)
	defer sync.atomic_add(&p.exits, 1)
	if err = sp_wait_flag(&p.released); err != .None { return i, err }
	c := p.children[i]
	if c.hang { return i, sleep(SCOPE_POLICY_SLEEP) }
	if c.wait_gate {
		if err = sp_wait_flag(&p.parked); err != .None { return i, err }
	}
	if c.wait_parked {
		if err = sp_wait_task(p.body_task, false); err != .None { return i, err }
	}
	if target, ok := c.wait_for.?; ok {
		if err = sp_wait_task(p.tokens[target], true); err != .None { return i, err }
	}
	return i, c.err
}

@(private = "file")
sp_child_status :: proc(i: int) -> Error {
	_, err := sp_child(i)
	return err
}

@(private = "file")
sp_nested_child :: proc(i: int) -> Error {
	p := &scope_policy_probe
	p.tokens[i] = current_task()
	sync.atomic_add(&p.enters, 1)
	defer sync.atomic_add(&p.exits, 1)
	sp_wait_flag(&p.released) or_return
	errs: [2]Error
	rep, err := scope_report(proc() -> Error {
		spawn(sp_child_status, 2) or_return
		spawn(sp_child_status, 3) or_return
		pr := &scope_policy_probe
		sp_wait_count(&pr.inner_started, 2) or_return
		sp_wait_task(pr.tokens[2], false) or_return
		sync.atomic_store(&pr.parked, 1)
		return .None
	}, Scope_Options{policy = .Fail_Fast, errors = errs[:]})
	p.inner_report, p.inner_err, p.inner_errs = rep, err, errs
	return err
}

@(private = "file")
sp_body :: proc() -> Error {
	p := &scope_policy_probe
	p.body_task = current_task()
	futs: [SCOPE_POLICY_MAX]Future(int)
	for i in 0..<p.count {
		if p.nested && i == 0 {
			spawn(sp_nested_child, i) or_return
		} else if p.use_async {
			futs[i] = async(sp_child, i)
		} else {
			spawn(sp_child_status, i) or_return
		}
	}
	sp_wait_count(&p.enters, p.count) or_return
	sync.atomic_store(&p.released, 1)
	for i in 0..<p.count {
		if p.children[i].wait_gate {
			for j in 0..<p.count {
				if p.children[j].hang {
					sp_wait_task(p.tokens[j], false) or_return
					break
				}
			}
			sync.atomic_store(&p.parked, 1)
			break
		}
	}
	switch p.mode {
	case .Return:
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

@(private = "file")
sp_clear :: proc() {
	p := &scope_policy_probe
	sync.atomic_store(&p.released, 0)
	sync.atomic_store(&p.parked, 0)
	sync.atomic_store(&p.enters, 0)
	sync.atomic_store(&p.exits, 0)
	sync.atomic_store(&p.inner_started, 0)
	p.tokens, p.body_task = {}, {}
	p.body_result, p.observed, p.inner_err = .None, .None, .None
	p.inner_report, p.inner_errs = {}, {}
	p.deadline_ns = deadline_after(SCOPE_POLICY_TIMEOUT)
}

@(private = "file")
sp_setup :: proc(children: []Scope_Policy_Child, count := -1, mode := Scope_Policy_Mode.Return, use_async := false, nested := false) {
	p := &scope_policy_probe
	p.children = {}
	for child, i in children { p.children[i] = child }
	p.count = count if count >= 0 else len(children)
	p.mode, p.use_async, p.nested = mode, use_async, nested
	sp_clear()
}

@(private = "file")
sp_run :: proc(t: ^testing.T, app: proc(^Scope_Policy_Case) -> Error, name: string, c: ^Scope_Policy_Case = nil, loc := #caller_location) {
	sync.guard(&scope_policy_test_mutex)
	for workers in ([2]int{1, 3}) {
		scope_policy_failure = {}
		err := run_with_data(app, c, Options{workers = workers, max_tasks = 64})
		testing.expect_value(t, err, Error.None, loc)
		if err != .None {
			f := scope_policy_failure
			testing.expectf(t, false, "%s workers=%d: %s at %v (idx %d): report=%v err=%v", name, workers, f.what, f.loc, f.index, f.rep, f.err, loc = loc)
		}
	}
}

@(private = "file")
sp_plain_status :: proc() -> Error { return .Unsupported }
@(private = "file")
sp_plain_value :: proc() -> (int, Error) { return 7, .Closed }

@(test)
test_scope_policy_cases :: proc(t: ^testing.T) {
	order_body := proc() -> Error {
		p := &scope_policy_probe
		p.body_task = current_task()
		f0 := async(sp_child, 0)
		f1 := async(sp_child, 1)
		sync.atomic_store(&p.released, 1)
		_, _ = await(f1)
		sync.atomic_store(&p.parked, 1)
		_, _ = await(f0)
		return .None
	}
	fail_body := proc() -> Error {
		p := &scope_policy_probe
		p.body_task = current_task()
		_ = async(sp_child, 0)
		_ = async(sp_child, 1)
		sp_wait_count(&p.enters, 2) or_return
		sync.atomic_store(&p.released, 1)
		for i in 0..<2 { sp_wait_task(p.tokens[i], false) or_return }
		return .Invalid
	}
	held_cancel_body := proc() -> Error {
		p := &scope_policy_probe
		p.body_task = current_task()
		f0 := async(sp_child, 0)
		f1 := async(sp_child, 1)
		sp_wait_count(&p.enters, 1) or_return
		sync.atomic_store(&p.released, 1)
		sp_wait_task(p.tokens[0], false) or_return
		if cancel_and_join(f1) != .Cancelled || cancel_and_join(f0) != .Cancelled { return .Invalid }
		return .None
	}
	cases := []Scope_Policy_Case{
		{name = "fail_fast_cancels_siblings", policy = .Fail_Fast,
			children = {{hang = true}, {err = .IO}, {hang = true}},
			want = {submitted = 3, failed = 1, cancelled = 2, errors_written = 3, winner = -1, returned = .IO, first_error = .IO},
			want_errors = {.Cancelled, .IO, .Cancelled}},
		{name = "fail_fast_body_parked_on_await", policy = .Fail_Fast, mode = .Await_Child, use_async = true,
			children = {{hang = true}, {err = .IO, wait_parked = true}},
			want = {submitted = 2, failed = 1, cancelled = 1, errors_written = 2, winner = -1, returned = .IO, first_error = .IO},
			want_errors = {.Cancelled, .IO}, expect_observed = .Cancelled},
		{name = "fail_fast_body_asleep", policy = .Fail_Fast, mode = .Sleep,
			children = {{hang = true}, {err = .IO, wait_parked = true}},
			want = {submitted = 2, failed = 1, cancelled = 1, errors_written = 2, winner = -1, returned = .IO, first_error = .IO},
			want_errors = {.Cancelled, .IO}, expect_body_err = .Cancelled},
		{name = "wait_all_does_not_cancel", policy = .Wait_All,
			children = {{err = .IO}, {err = .Invalid, wait_for = 0}, {wait_for = 1}},
			want = {submitted = 3, succeeded = 1, failed = 2, errors_written = 3, winner = -1, returned = .IO, first_error = .IO},
			want_errors = {.IO, .Invalid, .None}},
		{name = "wait_all_errors_by_submission", policy = .Wait_All, body = order_body, use_async = true,
			children = {{err = .IO, wait_gate = true}, {err = .EOF}},
			want = {submitted = 2, failed = 2, errors_written = 2, winner = -1, returned = .EOF, first_error = .EOF},
			want_errors = {.IO, .EOF}},
		{name = "first_complete_failure_wins", policy = .First_Complete,
			children = {{err = .IO}, {hang = true}, {hang = true}},
			want = {submitted = 3, failed = 1, cancelled = 2, errors_written = 3, winner = 0, returned = .IO, first_error = .IO},
			want_errors = {.IO, .Cancelled, .Cancelled}},
		{name = "first_complete_success_winner", policy = .First_Complete,
			children = {{hang = true}, {}, {hang = true}},
			want = {submitted = 3, succeeded = 1, cancelled = 2, errors_written = 3, winner = 1, returned = .None, first_error = .None},
			want_errors = {.Cancelled, .None, .Cancelled}},
		{name = "first_success_interim_failure", policy = .First_Success,
			children = {{err = .IO}, {wait_for = 0}, {hang = true}},
			want = {submitted = 3, succeeded = 1, failed = 1, cancelled = 1, errors_written = 3, winner = 1, returned = .None, any_first = true},
			want_errors = {.IO, .None, .Cancelled}},
		{name = "first_success_all_fail", policy = .First_Success,
			children = {{err = .IO}, {err = .Invalid, wait_for = 0}, {err = .EOF, wait_for = 1}},
			want = {submitted = 3, failed = 3, errors_written = 3, winner = -1, returned = .IO, first_error = .IO},
			want_errors = {.IO, .Invalid, .EOF}},
		{name = "supervisor_isolation", policy = .Supervisor,
			children = {{err = .IO}, {wait_for = 0}, {err = .Invalid, wait_for = 1}, {wait_for = 2}},
			want = {submitted = 4, succeeded = 2, failed = 2, errors_written = 4, winner = -1, returned = .None, any_first = true},
			want_errors = {.IO, .None, .Invalid, .None}},
		{name = "nested_supervision", policy = .Supervisor, count = 2, nested = true,
			children = {{}, {wait_for = 0}, {hang = true}, {err = .IO, wait_gate = true}},
			want = {submitted = 2, succeeded = 1, failed = 1, errors_written = 2, winner = -1, returned = .None, any_first = true},
			want_errors = {.IO, .None}, check_inner = true,
			inner_want = {submitted = 2, failed = 1, cancelled = 1, errors_written = 2, winner = -1, returned = .IO, first_error = .IO},
			inner_errors = {.Cancelled, .IO}},
		{name = "quorum_success", policy = .Quorum, quorum = 2,
			children = {{}, {err = .IO, wait_for = 0}, {wait_for = 1}},
			want = {submitted = 3, succeeded = 2, failed = 1, errors_written = 3, winner = SCOPE_POLICY_ANY_WINNER, returned = .None, any_first = true},
			want_errors = {.None, .IO, .None}},
		{name = "quorum_impossible", policy = .Quorum, quorum = 2,
			children = {{err = .IO, wait_gate = true}, {err = .Invalid, wait_for = 0}, {hang = true}},
			want = {submitted = 3, failed = 2, cancelled = 1, errors_written = 3, winner = SCOPE_POLICY_ANY_WINNER, returned = .IO, first_error = .IO},
			want_errors = {.IO, .Invalid, .Cancelled}},
		{name = "body_failure_cancels_children", policy = .Wait_All, body = fail_body,
			children = {{hang = true}, {hang = true}},
			want = {submitted = 2, cancelled = 2, errors_written = 2, winner = -1, returned = .Invalid, first_error = .None},
			want_errors = {.Cancelled, .Cancelled}},
		{name = "cancel_join_held_child_while_sibling_parked", policy = .Supervisor, max_concurrency = 1, body = held_cancel_body,
			children = {{hang = true}, {hang = true}},
			want = {submitted = 2, cancelled = 1, skipped = 1, errors_written = 2, winner = -1, returned = .None, any_first = true},
			want_errors = {.Cancelled, .Cancelled}},
		{name = "spawn_error", policy = .Wait_All, body = proc() -> Error { return spawn(sp_plain_status) },
			want = {submitted = 1, failed = 1, errors_written = 1, winner = -1, returned = .Unsupported, first_error = .Unsupported},
			want_errors = {.Unsupported}},
		{name = "async_error", policy = .Wait_All, body = proc() -> Error { _ = async(sp_plain_value); return .None },
			want = {submitted = 1, failed = 1, errors_written = 1, winner = -1, returned = .Closed, first_error = .Closed},
			want_errors = {.Closed}},
	}
	app := proc(c: ^Scope_Policy_Case) -> Error {
		sp_setup(c.children, c.count if c.count > 0 else len(c.children), c.mode, c.use_async, c.nested)
		errs: [SCOPE_POLICY_MAX]Error
		rep, err := scope_report(c.body if c.body != nil else sp_body, {
			policy = c.policy, quorum = c.quorum, max_concurrency = c.max_concurrency, errors = errs[:len(c.want_errors)],
		})
		sp_check_report(rep, err, c.want) or_return
		if c.expect_observed != .None { sp_check(scope_policy_probe.observed == c.expect_observed) or_return }
		if c.expect_body_err != .None { sp_check(scope_policy_probe.body_result == c.expect_body_err) or_return }
		sp_expect_errors(errs[:len(c.want_errors)], c.want_errors) or_return
		if c.check_inner {
			p := &scope_policy_probe
			sp_expect(p.inner_report, p.inner_err, c.inner_want) or_return
			sp_expect_errors(p.inner_errs[:], c.inner_errors) or_return
		}
		return .None
	}
	for &c in cases { sp_run(t, app, c.name, &c) }
}

@(test)
test_scope_policy_shorthand_observed_and_typed :: proc(t: ^testing.T) {
	sp_run(t, proc(_: ^Scope_Policy_Case) -> Error {
		sp_setup({{hang = true}, {err = .IO}})
		want := Scope_Policy_Want{submitted = 2, failed = 1, cancelled = 1, winner = -1, returned = .IO, first_error = .IO}
		sp_clear()
		sp_check(scope(sp_body) == .IO) or_return
		sp_expect_drained() or_return
		sp_clear()
		rep, err := scope_report(sp_body)
		sp_check_report(rep, err, want) or_return
		sp_clear()
		rep, err = scope_report(sp_body, .Fail_Fast)
		sp_check_report(rep, err, want) or_return
		sp_clear()
		rep, err = await(async_scope(sp_body, .Fail_Fast))
		return sp_check_report(rep, err, want)
	}, "fail_fast_shorthand_forms")
	sp_run(t, proc(_: ^Scope_Policy_Case) -> Error {
		sp_setup({})
		sp_check(scope(proc() -> Error {
			_, err := await(async(sp_plain_value))
			scope_policy_probe.observed = err
			return .None
		}, Scope_Options{policy = .Wait_All}) == .Closed) or_return
		sp_check(scope_policy_probe.observed == .Closed) or_return
		return sp_expect_drained()
	}, "observed_async_error")
	sp_run(t, proc(_: ^Scope_Policy_Case) -> Error {
		sp_setup({{}, {}, {}}, count = 0)
		errs: [3]Error
		opts := Scope_Options{policy = .Wait_All, errors = errs[:]}
		want := Scope_Policy_Want{submitted = 3, succeeded = 3, errors_written = 3, winner = -1}
		want_errs := []Error{.None, .None, .None}
		typed := proc(n: int) -> Error { scope_policy_probe.count = n; return sp_body() }
		sp_check(scope(typed, 3, opts) == .None) or_return
		sp_expect_drained() or_return
		sp_check(scope_policy_probe.count == 3) or_return
		sp_expect_errors(errs[:], want_errs) or_return
		sp_clear()
		errs = {}
		rep, err := scope_report(typed, 3, opts)
		sp_check_report(rep, err, want) or_return
		sp_expect_errors(errs[:], want_errs) or_return
		sp_clear()
		errs = {}
		rep, err = await(async_scope(typed, 3, opts))
		sp_check_report(rep, err, want) or_return
		return sp_expect_errors(errs[:], want_errs)
	}, "typed_argument_forms")
}
