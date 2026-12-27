package probe

// Step 1 probe: an asm declaration compiles, but it is expanded inline into each
// caller. At -o:none there is no symbol for probe_asm, only the add in main.
// That means there is no call/ret boundary and no ABI prologue to rely on.

probe_asm :: asm(x: u64, y: u64) -> (r: u64) [
	x -> r = %rax,
	y = %rcx,
] {
	add x, y
}

main :: proc() {
	v := probe_asm(1, 2)
	_ = v
}
