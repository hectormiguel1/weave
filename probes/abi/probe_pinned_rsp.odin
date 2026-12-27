package probe

// Probe: a pinned input cannot name rsp in its template.
// Result: "Undeclared asm parameter or constant 'rsp'".

set_sp :: asm(to: u64) [
	to = %rsp,
] {
	mov rsp, to
}

main :: proc() { }
