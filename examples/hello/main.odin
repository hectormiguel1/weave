package main

import "core:fmt"
import "core:os"
import w "../.."

answer :: proc() -> int {
	return 40 + 2
}

app :: proc() -> w.Error {
	value := w.async(answer)->await() or_return
	fmt.println(value)
	return .None
}

main :: proc() {
	if err := w.run(app); err != .None {
		fmt.eprintln("weave error:", err)
		os.exit(1)
	}
}
