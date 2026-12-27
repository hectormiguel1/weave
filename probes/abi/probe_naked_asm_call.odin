package probe

// Naked-convention probe 3. A naked body that only calls an asm declaration
// ending in ret. Result: compiles. The asm is inlined, there is no prologue, and
// the body is `jmp` plus `ret`. Operand names cannot express rsp (see
// probe_asm_decl_rsp.odin), so this does not give a usable stack switch.

ret_asm :: asm() -> ! [] {
	ret
}

sw :: proc "naked" () {
	ret_asm()
}

main :: proc() { sw() }
