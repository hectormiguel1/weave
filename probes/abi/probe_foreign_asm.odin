package probe

// Step 1 probe: a foreign .asm file. Odin runs `nasm <file> -f elf64 -o <obj>`.
// Here nasm is not installed, so the build fails before any link.

foreign import probe_asm "probe_foreign_asm.asm"

foreign probe_asm {
	weave_probe_ret :: proc "c" () -> i64 ---
}

main :: proc() {
	_ = weave_probe_ret()
}
