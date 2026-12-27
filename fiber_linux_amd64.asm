; Linux amd64 fiber switch. NASM syntax, assembled by Odin with
;   nasm <file> -f elf64 -o <object>
; Fiber_Context is the saved stack pointer. A suspended fiber's stack holds,
; from the saved rsp upward (64 bytes):
;   +0  u32 MXCSR, +4 u16 x87 control word, +6 two unused bytes
;   +8  r15  +16 r14  +24 r13  +32 r12  +40 rbx  +48 rbp
;   +56 return address (the switch's return, or weave_fiber_trampoline
;       for a fiber that has never run)
; Callee-saved state is pushed in the same order the restore pops it.

bits 64

global weave_fiber_switch
global weave_fiber_trampoline_address
global weave_fiber_capture_fpu

section .note.GNU-stack noalloc noexec nowrite progbits
section .text

; void weave_fiber_switch(Fiber_Context *from /* rdi */, Fiber_Context to /* rsi */)
weave_fiber_switch:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    stmxcsr [rsp]
    fnstcw [rsp+4]
    mov [rdi], rsp
    mov rsp, rsi
    ldmxcsr [rsp]
    fldcw [rsp+4]
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    cld
    ret

; First-entry trampoline. The bootstrap frame sets r12 = entry, r13 = arg and
; rbp = 0. Odin's ret into here leaves rsp 16-byte aligned, so the call below
; makes entry see rsp % 16 == 8, as the SysV ABI requires.
weave_fiber_trampoline:
    mov rdi, r13
    call r12
    ud2

; rax = address of weave_fiber_trampoline
weave_fiber_trampoline_address:
    lea rax, [rel weave_fiber_trampoline]
    ret

; void weave_fiber_capture_fpu(u32 out[2] /* rdi */)
; out[0] = MXCSR, low 16 bits of out[1] = x87 control word.
weave_fiber_capture_fpu:
    stmxcsr [rdi]
    fnstcw [rdi+4]
    ret
