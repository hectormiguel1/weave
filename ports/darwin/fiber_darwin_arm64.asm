// Darwin arm64 context switch, assembled as Mach-O by clang.
// Frame layout matches the AAPCS64 callee-saved set, like the Linux adapter,
// but exported symbols use Mach-O's leading underscore convention.

    .section __TEXT,__text,regular,pure_instructions
    .p2align 2

    .globl _weave_darwin_fiber_switch
_weave_darwin_fiber_switch:
    sub     sp, sp, #176
    stp     x19, x20, [sp, #0]
    stp     x21, x22, [sp, #16]
    stp     x23, x24, [sp, #32]
    stp     x25, x26, [sp, #48]
    stp     x27, x28, [sp, #64]
    stp     x29, x30, [sp, #80]
    stp     d8, d9, [sp, #96]
    stp     d10, d11, [sp, #112]
    stp     d12, d13, [sp, #128]
    stp     d14, d15, [sp, #144]
    mrs     x2, fpcr
    mrs     x3, fpsr
    stp     x2, x3, [sp, #160]
    mov     x4, sp
    str     x4, [x0]
    mov     sp, x1
    ldp     x2, x3, [sp, #160]
    msr     fpcr, x2
    msr     fpsr, x3
    ldp     d14, d15, [sp, #144]
    ldp     d12, d13, [sp, #128]
    ldp     d10, d11, [sp, #112]
    ldp     d8, d9, [sp, #96]
    ldp     x29, x30, [sp, #80]
    ldp     x27, x28, [sp, #64]
    ldp     x25, x26, [sp, #48]
    ldp     x23, x24, [sp, #32]
    ldp     x21, x22, [sp, #16]
    ldp     x19, x20, [sp, #0]
    add     sp, sp, #176
    ret

    .p2align 2
    .globl _weave_darwin_fiber_trampoline_address
_weave_darwin_fiber_trampoline_address:
    adr     x0, Lweave_darwin_fiber_trampoline
    ret

    .p2align 2
Lweave_darwin_fiber_trampoline:
    mov     x0, x20
    blr     x19
    brk     #0

    .p2align 2
    .globl _weave_darwin_fiber_capture_fpu
_weave_darwin_fiber_capture_fpu:
    mrs     x1, fpcr
    mrs     x2, fpsr
    stp     x1, x2, [x0]
    ret
