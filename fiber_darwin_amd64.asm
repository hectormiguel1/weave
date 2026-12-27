; Darwin amd64 (x86-64) fiber switch. NASM syntax, Mach-O 64-bit object:
;   nasm fiber_darwin_amd64.asm -f macho64 -o <object>
; Odin invokes nasm for amd64 `.asm` imports on Darwin. The Mach-O symbols
; carry the leading underscore explicitly, because NASM does not add it. The
; Odin side names them without it and LLVM adds it when it references them.
;
; Fiber_Context is the saved stack pointer. A suspended fiber's stack holds,
; from the saved rsp upward (64 bytes):
;   +0  u32 MXCSR, +4 u16 x87 control word, +6 two unused bytes
;   +8  r15  +16 r14  +24 r13  +32 r12  +40 rbx  +48 rbp
;   +56 return address (the switch's return, or the trampoline for a fiber
;       that has never run)
; This is the System V AMD64 callee-saved set used by fiber_linux_amd64.asm.
; Darwin amd64 uses the same SysV register and stack rules.

bits 64
default rel

section .text

global _weave_fiber_switch
global _weave_fiber_trampoline_address
global _weave_fiber_capture_fpu

; void weave_fiber_switch(Fiber_Context *from /* rdi */, Fiber_Context to /* rsi */)
_weave_fiber_switch:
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
; rbp = 0. The ret into here leaves rsp 16-byte aligned, so the call makes
; entry see rsp % 16 == 8, as the SysV ABI requires. Entry never returns; if it
; did, ud2 traps.
_weave_fiber_trampoline:
    mov rdi, r13
    call r12
    ud2

; rax = address of the trampoline
_weave_fiber_trampoline_address:
    lea rax, [rel _weave_fiber_trampoline]
    ret

; void weave_fiber_capture_fpu(u32 out[2] /* rdi */)
; out[0] = MXCSR, low 16 bits of out[1] = x87 control word.
_weave_fiber_capture_fpu:
    stmxcsr [rdi]
    fnstcw [rdi+4]
    ret
