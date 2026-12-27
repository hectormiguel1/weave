package probe

// Naked-convention probe 4. A diverging asm declaration with pinned operands.
// Result: "Parameter tied with 'from' must be an output parameter", then
// "Undeclared asm parameter or constant 'rbp'" in the template.

sw :: asm(from: ^rawptr, to: rawptr) -> ! [
	from -> from = %rdi,
	to = %rsi,
] {
	push rbp
	mov [from], rsp
	mov rsp, to
	pop rbp
	ret
}

main :: proc() {}
