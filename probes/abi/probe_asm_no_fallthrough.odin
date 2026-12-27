package probe

// Step 1 probe: a template that leaves through ret is rejected. An asm template
// must fall through, or be declared diverging with -> !.

sw :: asm(x: u64) -> (r: u64) [
	x -> r = %rax,
] {
	mov r, x
	ret
}

main :: proc() {}
