package main

import "core:fmt"
import "core:os"
import w "../.."

work :: proc(value: int) -> int {
	w.yield()
	return value
}

app :: proc() -> w.Error {
	one := w.async(work, 1)
	four := w.async(work, 4)

	one_value := one->await() or_return
	four_value := four->await() or_return
	fmt.println(one_value)
	fmt.println(four_value)
	return .None
}

run_with_workers :: proc(worker_count: int) {
	options := w.Options{workers = worker_count}
	if err := w.run(app, options); err != .None {
		fmt.eprintln("weave error:", err)
		os.exit(1)
	}
}

main :: proc() {
	run_with_workers(1)
	run_with_workers(4)
}
