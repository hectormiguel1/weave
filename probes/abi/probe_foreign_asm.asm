bits 64

global weave_probe_ret
section .note.GNU-stack noalloc noexec nowrite progbits
section .text

weave_probe_ret:
    mov rax, 1
    ret
