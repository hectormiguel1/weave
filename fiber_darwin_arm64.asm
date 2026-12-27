// Darwin arm64 (AArch64) fiber switch. GNU/Clang assembler syntax for Mach-O,
// assembled by Odin with clang for the target:
//   clang --target=arm64-apple-macos11 -c fiber_darwin_arm64.asm -o <object>
// No NASM, no ELF directives. Symbols carry Mach-O's leading underscore because
// the assembler does not add it; the Odin side names them without it, and LLVM
// adds it when it references them.
//
// Fiber_Context is the saved stack pointer. A suspended fiber's stack holds,
// from the saved sp upward (176 bytes, sp stays 16-byte aligned):
//   +0   x19, x20    +16 x21, x22    +32 x23, x24    +48 x25, x26
//   +64  x27, x28    +80 x29 (fp), x30 (lr: the switch's return address, or
//                        the trampoline for a fiber that has never run)
//   +96  d8, d9      +112 d10, d11   +128 d12, d13   +144 d14, d15
//   +160 FPCR (64-bit slot, low 32 bits meaningful)
//   +168 FPSR (64-bit slot, low 32 bits meaningful)
// x18 is the platform register on Darwin and is never touched here.
// Matches the AAPCS64 callee-saved set used by fiber_linux_arm64.asm.

    .section __TEXT,__text,regular,pure_instructions
    .p2align 2

// void weave_fiber_switch(Fiber_Context *from /* x0 */, Fiber_Context to /* x1 */)
    .globl _weave_fiber_switch
_weave_fiber_switch:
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

// First-entry trampoline. The bootstrap frame sets x19 = entry, x20 = arg and
// x30 = this address. `ret` from the switch lands here with sp at the aligned
// frame top, so the call below makes entry see sp % 16 == 0. Entry never
// returns; if it did, brk traps.
    .p2align 2
Lweave_fiber_trampoline:
    mov     x0, x20
    blr     x19
    brk     #0

// void *weave_fiber_trampoline_address(void)   // returned in x0
    .globl _weave_fiber_trampoline_address
    .p2align 2
_weave_fiber_trampoline_address:
    adr     x0, Lweave_fiber_trampoline
    ret

// void weave_fiber_capture_fpu(u64 out[2] /* x0 */)
// out[0] = FPCR, out[1] = FPSR.
    .globl _weave_fiber_capture_fpu
    .p2align 2
_weave_fiber_capture_fpu:
    mrs     x1, fpcr
    mrs     x2, fpsr
    stp     x1, x2, [x0]
    ret
