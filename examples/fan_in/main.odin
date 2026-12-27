package main

import "core:fmt"
import "core:os"
import "core:time"
import w "../.."

work :: proc(value: int) -> (int, w.Error) {
	_ = w.sleep(time.Duration(value) * time.Millisecond)
	if value == 3 { return value * 10, .IO }
	return value * 10, .None
}

app :: proc() -> w.Error {
	futures := [?]w.Future(int){w.async(work, 20), w.async(work, 5), w.async(work, 3)}
	index, value, err := w.await_any(futures[:])
	fmt.printf("first completion: index=%d value=%d error=%v\n", index, value, err)
	for f, i in futures {
		if i == index { continue }
		_, child_err := w.await(f)
		if child_err != .None && child_err != .IO { return child_err }
	}
	// await_any consumed one handle, so the all-at-once demonstration uses a
	// separate batch of futures.
	all := [?]w.Future(int){w.async(work, 20), w.async(work, 5), w.async(work, 3)}

	values: [3]int
	errors: [3]w.Error
	if wait_err := w.await_all(all[:], values[:], errors[:], w.deadline_after(2*time.Second)); wait_err != .None {
		return wait_err
	}
	fmt.printf("all results: %v; per-child errors: %v\n", values, errors)
	return .None
}

main :: proc() {
	if err := w.run(app, w.Options{workers = 3}); err != .None {
		fmt.eprintln("weave error:", err)
		os.exit(1)
	}
}
