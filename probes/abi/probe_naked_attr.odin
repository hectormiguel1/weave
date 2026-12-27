package probe

// Step 1 probe: does Odin have an @(naked) attribute for a stack-switch body
// with no prologue? Result on dev-2026-12-nightly:709b1cf: no. The attribute is
// rejected, and an `asm { }` statement group is not valid in a proc body.

@(naked)
sw :: proc "contextless" (from: ^rawptr, to: rawptr) {
	asm {
		"push %rbp",
		"mov %rsp, (%rdi)",
		"mov %rsi, %rsp",
		"pop %rbp",
		"ret",
	}
}

main :: proc() {}
