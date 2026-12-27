// Test-only helpers for the Linux arm64 fiber ABI tests. GNU assembler syntax,
// assembled by clang for aarch64-linux-gnu. They call weave_fiber_switch from
// the root package's fiber_linux_arm64.asm.

    .text

    .globl weave_test_canary_switch
    .type  weave_test_canary_switch, %function
// u64 weave_test_canary_switch(Fiber_Context *from /* x0 */,
//                              Fiber_Context to   /* x1 */,
//                              u64 magic          /* x2 */)
// Sets x19..x28 to magic+1..magic+10, x29 to magic+11 and d8..d15 to bit
// patterns magic+0x108..magic+0x10F, switches, then checks them on return.
// Returns the number of mismatched registers. The helper itself keeps the
// AAPCS64 callee-saved registers it clobbers, using the same 176-byte layout
// as weave_fiber_switch, with the magic value kept at +160.
weave_test_canary_switch:
    sub     sp, sp, #176
    stp     x19, x20, [sp, #0]
    stp     x21, x22, [sp, #16]
    stp     x23, x24, [sp, #32]
    stp     x25, x26, [sp, #48]
    stp     x27, x28, [sp, #64]
    stp     x29, x30, [sp, #80]
    stp     d8,  d9,  [sp, #96]
    stp     d10, d11, [sp, #112]
    stp     d12, d13, [sp, #128]
    stp     d14, d15, [sp, #144]
    str     x2, [sp, #160]

    add     x19, x2, #1
    add     x20, x2, #2
    add     x21, x2, #3
    add     x22, x2, #4
    add     x23, x2, #5
    add     x24, x2, #6
    add     x25, x2, #7
    add     x26, x2, #8
    add     x27, x2, #9
    add     x28, x2, #10
    add     x29, x2, #11
    add     x9, x2, #0x108
    fmov    d8, x9
    add     x9, x2, #0x109
    fmov    d9, x9
    add     x9, x2, #0x10A
    fmov    d10, x9
    add     x9, x2, #0x10B
    fmov    d11, x9
    add     x9, x2, #0x10C
    fmov    d12, x9
    add     x9, x2, #0x10D
    fmov    d13, x9
    add     x9, x2, #0x10E
    fmov    d14, x9
    add     x9, x2, #0x10F
    fmov    d15, x9

    bl      weave_fiber_switch

    ldr     x2, [sp, #160]
    mov     x0, #0

    .macro check_x reg, k
    add     x9, x2, #\k
    cmp     \reg, x9
    cset    x10, ne
    add     x0, x0, x10
    .endm

    .macro check_d reg, k
    fmov    x9, \reg
    add     x11, x2, #\k
    cmp     x9, x11
    cset    x10, ne
    add     x0, x0, x10
    .endm

    check_x x19, 1
    check_x x20, 2
    check_x x21, 3
    check_x x22, 4
    check_x x23, 5
    check_x x24, 6
    check_x x25, 7
    check_x x26, 8
    check_x x27, 9
    check_x x28, 10
    check_x x29, 11
    check_d d8,  0x108
    check_d d9,  0x109
    check_d d10, 0x10A
    check_d d11, 0x10B
    check_d d12, 0x10C
    check_d d13, 0x10D
    check_d d14, 0x10E
    check_d d15, 0x10F

    ldp     x19, x20, [sp, #0]
    ldp     x21, x22, [sp, #16]
    ldp     x23, x24, [sp, #32]
    ldp     x25, x26, [sp, #48]
    ldp     x27, x28, [sp, #64]
    ldp     x29, x30, [sp, #80]
    ldp     d8,  d9,  [sp, #96]
    ldp     d10, d11, [sp, #112]
    ldp     d12, d13, [sp, #128]
    ldp     d14, d15, [sp, #144]
    add     sp, sp, #176
    ret
    .size  weave_test_canary_switch, .-weave_test_canary_switch

    .globl weave_test_set_fpcr
    .type  weave_test_set_fpcr, %function
// void weave_test_set_fpcr(u64 fpcr /* x0 */)
weave_test_set_fpcr:
    msr     fpcr, x0
    ret
    .size  weave_test_set_fpcr, .-weave_test_set_fpcr

    .globl weave_test_set_fpsr
    .type  weave_test_set_fpsr, %function
// void weave_test_set_fpsr(u64 fpsr /* x0 */)
weave_test_set_fpsr:
    msr     fpsr, x0
    ret
    .size  weave_test_set_fpsr, .-weave_test_set_fpsr

    .globl weave_test_alignment_entry
    .type  weave_test_alignment_entry, %function
// Fiber entry (the trampoline calls it with x0 = record).
// record layout: +0 u64 sp & 15 at entry, +8 Fiber_Context self,
// +16 Fiber_Context back. Records the alignment, then switches back forever.
weave_test_alignment_entry:
    mov     x19, x0
    mov     x9, sp
    and     x9, x9, #15
    str     x9, [x19]
1:
    add     x0, x19, #8
    ldr     x1, [x19, #16]
    bl      weave_fiber_switch
    b       1b
    .size  weave_test_alignment_entry, .-weave_test_alignment_entry

    .section .note.GNU-stack,"",%progbits
