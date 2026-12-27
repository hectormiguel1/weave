package main

import "core:fmt"
import "core:os"
import "core:time"
import w "../.."

// On one worker the parent can cancel every child before its first dispatch.
// The timestamp includes admission, cancellation, draining and the outer join.
fail_parent :: proc(count: int) -> (int, w.Error) {
	for i in 0..<count {
		if err := w.spawn(proc() { panic("cancelled child ran") }); err != .None {
			return i, err
		}
	}
	return count, .IO
}

app :: proc() -> w.Error {
	for count in ([3]int{64, 512, 2048}) {
		for pass in 0..<6 {
			start := time.tick_now()
			admitted, err := w.async(fail_parent, count)->await()
			elapsed := time.tick_since(start)
			if admitted != count || err != .IO { return .Invalid }
			if pass > 0 { fmt.println(count, i64(elapsed)) }
		}
	}
	return .None
}

main :: proc() {
	if e := w.run(app, {workers = 1, max_tasks = 4096}); e != .None {
		fmt.eprintln(e)
		os.exit(1)
	}
}
