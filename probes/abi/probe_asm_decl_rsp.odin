package probe

// Step 1 probe: the asm-declaration form cannot name rsp, rbp, rdi or rsi in
// its template. Operands must be declared parameters or constraint registers.
// Result: "Undeclared asm parameter or constant 'rsp'" and similar errors.

sw :: asm(from: rawptr, to: rawptr) -> (ret: rawptr) [
	from -> ret = %rdi,
	to -> ret = %rsi,
] {
	push rbp
	mov [rdi], rsp
	mov rsp, rsi
	pop rbp
	ret
}

main :: proc() {}
