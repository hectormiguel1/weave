; Test-only helpers for the Darwin amd64 fiber ABI tests. NASM, Mach-O 64-bit.
; They call _weave_fiber_switch from the root package's fiber_darwin_amd64.asm.
; Symbols carry Mach-O's underscore.

bits 64
default rel

section .text

global _weave_test_canary_switch
global _weave_test_sp_probe
global _weave_test_get_fp_control
global _weave_test_set_fp_control

extern _weave_fiber_switch

; u64 weave_test_canary_switch(Fiber_Context *from /* rdi */,
;                              Fiber_Context to   /* rsi */,
;                              u64 magic          /* rdx */)
; Sets rbx, r12..r15 and rbp to magic+1..magic+6, switches, then counts the
; registers that differ on resume. Returns the count in rax. The helper saves
; and restores the callee-saved registers it uses. rdx is kept at [rsp] in an
; 8-byte slot so the check can recompute the expected values.
_weave_test_canary_switch:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8                  ; entry rsp is 8 mod 16; six pushes plus this keep the call aligned
    mov [rsp], rdx

    lea rbx, [rdx+1]
    lea r12, [rdx+2]
    lea r13, [rdx+3]
    lea r14, [rdx+4]
    lea r15, [rdx+5]
    lea rbp, [rdx+6]

    call _weave_fiber_switch

    ; Resumed. rax accumulates mismatches; r10 is the expected value.
    xor eax, eax
    mov rcx, [rsp]
    lea r10, [rcx+1]
    cmp rbx, r10
    setne dl
    movzx edx, dl
    add eax, edx
    lea r10, [rcx+2]
    cmp r12, r10
    setne dl
    movzx edx, dl
    add eax, edx
    lea r10, [rcx+3]
    cmp r13, r10
    setne dl
    movzx edx, dl
    add eax, edx
    lea r10, [rcx+4]
    cmp r14, r10
    setne dl
    movzx edx, dl
    add eax, edx
    lea r10, [rcx+5]
    cmp r15, r10
    setne dl
    movzx edx, dl
    add eax, edx
    lea r10, [rcx+6]
    cmp rbp, r10
    setne dl
    movzx edx, dl
    add eax, edx

    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; u64 weave_test_sp_probe(void): returns rsp as seen on entry to this helper.
; A caller that keeps the SysV call alignment sees rsp % 16 == 8 here.
_weave_test_sp_probe:
    mov rax, rsp
    ret

; u64 weave_test_get_fp_control(void): MXCSR in the low 32 bits.
_weave_test_get_fp_control:
    sub rsp, 8
    stmxcsr [rsp]
    mov eax, [rsp]
    add rsp, 8
    ret

; void weave_test_set_fp_control(u64 mxcsr /* rdi */): loads the low 32 bits.
_weave_test_set_fp_control:
    sub rsp, 8
    mov [rsp], edi
    ldmxcsr [rsp]
    add rsp, 8
    ret
