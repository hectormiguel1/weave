package probe

// Naked-convention probe 1. proc "naked" with an asm { } group in its body.
// Result: "Illegal use of a asm group". Naked bodies accept no asm group.

sw :: proc "naked" (from: ^rawptr, to: rawptr) {
	asm {
		"push %rbp",
	}
}

main :: proc() {}
