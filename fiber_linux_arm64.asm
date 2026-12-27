// Linux arm64 (AArch64) fiber switch. GNU assembler syntax. Odin assembles
// `.asm` foreign imports with clang for the target, so this file is
// assembled as
//   clang --target=aarch64-linux-gnu -c fiber_linux_arm64.asm
// and needs no NASM. See docs/ARM64.md.
//
// Fiber_Context is the saved stack pointer. A suspended fiber's stack holds,
// from the saved sp upward (176 bytes, sp stays 16-byte aligned):
//   +0   x19, x20    +16 x21, x22    +32 x23, x24    +48 x25, x26
//   +64  x27, x28    +80 x29 (fp), x30 (lr: the switch's return address, or
//                        weave_fiber_trampoline for a fiber that never ran)
//   +96  d8, d9      +112 d10, d11   +128 d12, d13   +144 d14, d15
//   +160 FPCR (64-bit slot, low 32 bits meaningful)
//   +168 FPSR (64-bit slot, low 32 bits meaningful)
// These are the AAPCS64 callee-saved registers (x19-x29, the low 64 bits of
// v8-v15, sp) plus the floating-point control and status registers, which are
// per-thread state a fiber must not inherit from its neighbour.

    .text

// void weave_fiber_switch(Fiber_Context *from /* x0 */, Fiber_Context to /* x1 */)
    .globl weave_fiber_switch
    .type  weave_fiber_switch, %function
weave_fiber_switch:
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
    ldp     d8,  d9,  [sp, #96]
    ldp     x29, x30, [sp, #80]
    ldp     x27, x28, [sp, #64]
    ldp     x25, x26, [sp, #48]
    ldp     x23, x24, [sp, #32]
    ldp     x21, x22, [sp, #16]
    ldp     x19, x20, [sp, #0]
    add     sp, sp, #176
    ret
    .size  weave_fiber_switch, .-weave_fiber_switch

// First-entry trampoline. The bootstrap frame sets x19 = entry, x20 = arg and
// x30 = this address. `ret` from the switch lands here with sp at the aligned
// frame top, so the call below makes entry see sp % 16 == 0. Entry never
// returns; if it did, brk traps.
    .type  weave_fiber_trampoline, %function
weave_fiber_trampoline:
    mov     x0, x20
    blr     x19
    brk     #0
    .size  weave_fiber_trampoline, .-weave_fiber_trampoline

// void *weave_fiber_trampoline_address(void)
    .globl weave_fiber_trampoline_address
    .type  weave_fiber_trampoline_address, %function
weave_fiber_trampoline_address:
    adr     x0, weave_fiber_trampoline
    ret
    .size  weave_fiber_trampoline_address, .-weave_fiber_trampoline_address

// void weave_fiber_capture_fpu(u64 out[2] /* x0 */)
// out[0] = FPCR, out[1] = FPSR.
    .globl weave_fiber_capture_fpu
    .type  weave_fiber_capture_fpu, %function
weave_fiber_capture_fpu:
    mrs     x1, fpcr
    mrs     x2, fpsr
    stp     x1, x2, [x0]
    ret
    .size  weave_fiber_capture_fpu, .-weave_fiber_capture_fpu

    .section .note.GNU-stack,"",%progbits
