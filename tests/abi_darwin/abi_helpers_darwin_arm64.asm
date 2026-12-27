// Test-only helpers for the Darwin arm64 fiber ABI tests. Mach-O, assembled by
// Odin with clang for arm64-apple-macos. They call _weave_fiber_switch from the
// root package's fiber_darwin_arm64.asm. Symbols carry Mach-O's underscore.

    .section __TEXT,__text,regular,pure_instructions
    .p2align 2

// u64 weave_test_canary_switch(Fiber_Context *from /* x0 */,
//                              Fiber_Context to   /* x1 */,
//                              u64 magic          /* x2 */)
// Sets x19..x28 to magic+1..magic+10, x29 to magic+11 and d8..d15 to
// magic+0x108..magic+0x10F, switches, then checks them after resume. Returns
// the number of mismatched registers. The helper keeps the AAPCS64 callee-saved
// registers it clobbers, using the same 176-byte layout as the switch, and
// keeps magic at +176 in a 192-byte frame.
    .globl _weave_test_canary_switch
_weave_test_canary_switch:
    sub     sp, sp, #192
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
    str     x2, [sp, #176]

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

    bl      _weave_fiber_switch

    // Resumed. Count every register that differs from its expected value.
    // x12 accumulates; x9 holds the expected value; x10 the observed one.
    mov     x12, #0
    ldr     x9, [sp, #176]
    add     x9, x9, #1
    cmp     x19, x9
    cset    w10, ne
    add     x12, x12, x10
    ldr     x9, [sp, #176]
    add     x9, x9, #2
    cmp     x20, x9
    cset    w10, ne
    add     x12, x12, x10
    ldr     x9, [sp, #176]
    add     x9, x9, #3
    cmp     x21, x9
    cset    w10, ne
    add     x12, x12, x10
    ldr     x9, [sp, #176]
    add     x9, x9, #4
    cmp     x22, x9
    cset    w10, ne
    add     x12, x12, x10
    ldr     x9, [sp, #176]
    add     x9, x9, #5
    cmp     x23, x9
    cset    w10, ne
    add     x12, x12, x10
    ldr     x9, [sp, #176]
    add     x9, x9, #6
    cmp     x24, x9
    cset    w10, ne
    add     x12, x12, x10
    ldr     x9, [sp, #176]
    add     x9, x9, #7
    cmp     x25, x9
    cset    w10, ne
    add     x12, x12, x10
    ldr     x9, [sp, #176]
    add     x9, x9, #8
    cmp     x26, x9
    cset    w10, ne
    add     x12, x12, x10
    ldr     x9, [sp, #176]
    add     x9, x9, #9
    cmp     x27, x9
    cset    w10, ne
    add     x12, x12, x10
    ldr     x9, [sp, #176]
    add     x9, x9, #10
    cmp     x28, x9
    cset    w10, ne
    add     x12, x12, x10
    ldr     x9, [sp, #176]
    add     x9, x9, #11
    cmp     x29, x9
    cset    w10, ne
    add     x12, x12, x10

    ldr     x9, [sp, #176]
    add     x9, x9, #0x108
    fmov    x10, d8
    cmp     x10, x9
    cset    w11, ne
    add     x12, x12, x11
    ldr     x9, [sp, #176]
    add     x9, x9, #0x109
    fmov    x10, d9
    cmp     x10, x9
    cset    w11, ne
    add     x12, x12, x11
    ldr     x9, [sp, #176]
    add     x9, x9, #0x10A
    fmov    x10, d10
    cmp     x10, x9
    cset    w11, ne
    add     x12, x12, x11
    ldr     x9, [sp, #176]
    add     x9, x9, #0x10B
    fmov    x10, d11
    cmp     x10, x9
    cset    w11, ne
    add     x12, x12, x11
    ldr     x9, [sp, #176]
    add     x9, x9, #0x10C
    fmov    x10, d12
    cmp     x10, x9
    cset    w11, ne
    add     x12, x12, x11
    ldr     x9, [sp, #176]
    add     x9, x9, #0x10D
    fmov    x10, d13
    cmp     x10, x9
    cset    w11, ne
    add     x12, x12, x11
    ldr     x9, [sp, #176]
    add     x9, x9, #0x10E
    fmov    x10, d14
    cmp     x10, x9
    cset    w11, ne
    add     x12, x12, x11
    ldr     x9, [sp, #176]
    add     x9, x9, #0x10F
    fmov    x10, d15
    cmp     x10, x9
    cset    w11, ne
    add     x12, x12, x11

    mov     x0, x12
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
    add     sp, sp, #192
    ret

// u64 weave_test_sp_probe(void): returns sp as seen on entry to this helper.
    .globl _weave_test_sp_probe
    .p2align 2
_weave_test_sp_probe:
    mov     x0, sp
    ret

// u64 weave_test_get_fp_control(void): FPCR.
    .globl _weave_test_get_fp_control
    .p2align 2
_weave_test_get_fp_control:
    mrs     x0, fpcr
    ret

// void weave_test_set_fp_control(u64 fpcr)
    .globl _weave_test_set_fp_control
    .p2align 2
_weave_test_set_fp_control:
    msr     fpcr, x0
    ret

    .subsections_via_symbols
