package probe

// Naked-convention probe 2. proc "naked" with a parameter and a return value.
// Result: LLVM "cannot use argument of naked function". Arguments are not
// usable in a naked body, so no incoming rdi/rsi can be read.

sw :: proc "naked" (x: int) -> int {
	return x
}

main :: proc() { _ = sw(1) }
