package weave

import "core:time"

// Scope_Policy controls how a scope resolves after its children finish.
Scope_Policy :: enum {
	Fail_Fast,
	Wait_All,
	First_Complete,
	First_Success,
	Supervisor,
	Quorum,
}

// Scope_Options configures one scope. A zero value selects Fail_Fast. When
// errors is nonempty, each child outcome is stored at its zero-based launch
// index when that slot fits. Keep it alive until scope returns, or until an
// async_scope future resolves.
Scope_Options :: struct {
	policy: Scope_Policy,
	timeout: time.Duration,
	max_concurrency, quorum: int,
	errors: []Error,
}

// Scope_Report describes children submitted to a scope. winner is the
// zero-based launch index, or -1 when the policy has no winner.
Scope_Report :: struct {
	submitted: int, // Accepted children.
	rejected: int,  // Launch attempts rejected before admission.
	completed: int, // Accepted children that reached completion.
	succeeded, failed, cancelled, skipped: int,
	first_error: Error, // First failure published by a child.
	winner: int,       // Launch attempt index, or -1 when absent.
	errors_written: int,
}

scope :: proc{scope0_opts, scope0_policy, scope1_opts, scope1_policy}
scope_report :: proc{scope0_report_opts, scope0_report_policy, scope1_report_opts, scope1_report_policy}
async_scope :: proc{async_scope0_opts, async_scope0_policy, async_scope1_opts, async_scope1_policy}

// The options overloads also handle omitted options. Keep the policy
// overloads separate so callers can pass an inferred enum literal.
@(private) scope0_opts :: proc(fn: proc() -> Error, opts: Scope_Options = {}) -> Error {
	_, err := scope0_report_opts(fn, opts)
	return err
}

@(private) scope0_policy :: proc(fn: proc() -> Error, policy: Scope_Policy) -> Error {
	return scope0_opts(fn, Scope_Options{policy = policy})
}

@(private) scope1_opts :: proc(fn: proc($A) -> Error, arg: A, opts: Scope_Options = {}) -> Error {
	_, err := scope1_report_opts(fn, arg, opts)
	return err
}

@(private) scope1_policy :: proc(fn: proc($A) -> Error, arg: A, policy: Scope_Policy) -> Error {
	return scope1_opts(fn, arg, Scope_Options{policy = policy})
}

@(private) scope0_report_opts :: proc(fn: proc() -> Error, opts: Scope_Options = {}) -> (Scope_Report, Error) {
	return scope_join(fn, Unit{}, opts)
}

@(private) scope0_report_policy :: proc(fn: proc() -> Error, policy: Scope_Policy) -> (Scope_Report, Error) {
	return scope0_report_opts(fn, Scope_Options{policy = policy})
}

@(private) scope1_report_opts :: proc(
	fn: proc($A) -> Error, arg: A, opts: Scope_Options = {},
) -> (Scope_Report, Error) {
	return scope_join(fn, arg, opts)
}

@(private) scope1_report_policy :: proc(fn: proc($A) -> Error, arg: A, policy: Scope_Policy) -> (Scope_Report, Error) {
	return scope1_report_opts(fn, arg, Scope_Options{policy = policy})
}

@(private) async_scope0_opts :: proc(fn: proc() -> Error, opts: Scope_Options = {}) -> Future(Scope_Report) {
	return scope_launch(fn, Unit{}, opts)
}

@(private) async_scope0_policy :: proc(fn: proc() -> Error, policy: Scope_Policy) -> Future(Scope_Report) {
	return async_scope0_opts(fn, Scope_Options{policy = policy})
}

@(private) async_scope1_opts :: proc(fn: proc($A) -> Error, arg: A, opts: Scope_Options = {}) -> Future(Scope_Report) {
	return scope_launch(fn, arg, opts)
}

@(private) async_scope1_policy :: proc(fn: proc($A) -> Error, arg: A, policy: Scope_Policy) -> Future(Scope_Report) {
	return async_scope1_opts(fn, arg, Scope_Options{policy = policy})
}

@(private) scope_join :: proc(fn: $Fn, arg: $A, opts: Scope_Options) -> (Scope_Report, Error) {
	if fn == nil || blocking_region_active() { return Scope_Report{winner = -1}, .Invalid }
	// The pinned compiler can evaluate this generic receiver twice with ->await().
	report, err := await(scope_launch(fn, arg, opts))
	if err != .None && report.submitted == 0 && report.rejected == 0 { report.winner = -1 }
	return report, err
}

// The typed call lives in the scope task through the synchronous drain.
// Keep the policy engine independent of the argument and callback types.
@(private) scope_launch :: proc(fn: $Fn, arg: $A, opts: Scope_Options) -> Future(Scope_Report) {
	if fn == nil || blocking_region_active() { return future_launch_failed(Scope_Report, .Invalid) }
	Call :: struct { fn: Fn, arg: A, opts: Scope_Options }
	return async(proc(call: Call) -> (Scope_Report, Error) {
		body := proc(data: rawptr) -> Error {
			c := (^Call)(data)
			when Fn == (proc() -> Error) { return c.fn() } else { return c.fn(c.arg) }
		}
		frame := call
		return scope_execute(body, &frame, call.opts)
	}, Call{fn, arg, opts})
}
