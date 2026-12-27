; Test-only helpers for the Linux amd64 fiber ABI tests. NASM syntax.
; They call weave_fiber_switch from the root package's fiber_linux_amd64.asm.

bits 64

extern weave_fiber_switch

global weave_test_canary_switch
global weave_test_set_fpu
global weave_test_alignment_entry

section .note.GNU-stack noalloc noexec nowrite progbits
section .text

; u64 weave_test_canary_switch(Fiber_Context *from /* rdi */,
;                              Fiber_Context to   /* rsi */,
;                              u64 magic          /* rdx */)
; Loads rbx, r12, r13, r14, r15 and rbp with magic+1 .. magic+6, switches,
; then checks them on return. Returns the number of mismatched registers.
; Any callee-saved value that another fiber clobbers shows up as a mismatch.
weave_test_canary_switch:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov [rsp], rdx
    lea rbx, [rdx+1]
    lea r12, [rdx+2]
    lea r13, [rdx+3]
    lea r14, [rdx+4]
    lea r15, [rdx+5]
    lea rbp, [rdx+6]
    call weave_fiber_switch
    mov rcx, [rsp]
    xor eax, eax
    lea r8, [rcx+1]
    xor edx, edx
    cmp rbx, r8
    setne dl
    add rax, rdx
    lea r8, [rcx+2]
    xor edx, edx
    cmp r12, r8
    setne dl
    add rax, rdx
    lea r8, [rcx+3]
    xor edx, edx
    cmp r13, r8
    setne dl
    add rax, rdx
    lea r8, [rcx+4]
    xor edx, edx
    cmp r14, r8
    setne dl
    add rax, rdx
    lea r8, [rcx+5]
    xor edx, edx
    cmp r15, r8
    setne dl
    add rax, rdx
    lea r8, [rcx+6]
    xor edx, edx
    cmp rbp, r8
    setne dl
    add rax, rdx
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; void weave_test_set_fpu(u32 mxcsr /* edi */, u16 fcw /* esi */)
weave_test_set_fpu:
    sub rsp, 8
    mov [rsp], edi
    mov [rsp+4], si
    ldmxcsr [rsp]
    fldcw [rsp+4]
    add rsp, 8
    ret

; Fiber entry (Odin calls it through the trampoline with rdi = record).
; record layout: +0 u64 rsp & 15 at entry, +8 Fiber_Context self,
; +16 Fiber_Context back. Records the alignment, then switches back forever.
; It never returns, so the trampoline's ud2 is not reached.
weave_test_alignment_entry:
    mov rax, rsp
    and rax, 15
    mov [rdi], rax
    push rbx
    mov rbx, rdi
weave_test_alignment_loop:
    lea rdi, [rbx+8]
    mov rsi, [rbx+16]
    call weave_fiber_switch
    jmp weave_test_alignment_loop
