package main

import "core:fmt"
import "core:os"
import w "../.."

child :: proc(value: int) -> w.Error {
	if value == 3 { return .IO }
	return .None
}

work :: proc(value: int) -> w.Error {
	_ = w.async(child, value)
	_ = w.async(child, value + 1)
	return .None
}

app :: proc() -> w.Error {
	// The scope joins launched children, so the body does not await either one.
	joined, err := w.scope_report(work, 3, {policy = .Wait_All})
	if err != .IO || joined.submitted != 2 || joined.failed != 1 { return .Invalid }
	fmt.println("Wait_All:", joined.succeeded, "succeeded,", joined.failed, "failed:", err)

	// Supervisor is also available as a short policy argument.
	if err = w.scope(work, 3, .Supervisor); err != .None { return err }
	fmt.println("Supervisor: child failure was observed and suppressed")

	async_future := w.async_scope(work, 10, .Wait_All)
	async_result := async_future->await() or_return
	if async_result.submitted != 2 || async_result.succeeded != 2 { return .Invalid }
	fmt.println("async_scope:", async_result.succeeded, "children succeeded")
	return .None
}

main :: proc() {
	if err := w.run(app, w.Options{workers = 2, max_tasks = 64}); err != .None {
		fmt.eprintln("scope error:", err)
		os.exit(1)
	}
}
