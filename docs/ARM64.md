# Linux arm64 fiber backend

The backend has been checked under qemu-aarch64 user-mode emulation. Native
AArch64 hardware has not been tested.

## Files

| File | Role |
| --- | --- |
| `fiber_linux_arm64.asm` | Switch, first-entry trampoline, FPCR/FPSR probe. GNU assembler syntax. |
| `fiber_posix.odin` | `Fiber_Context`, `fiber_switch`, `fiber_prepare` for arm64. |
| `fiber_stack_posix.odin` and `fiber_stack_linux.odin` | Guarded stack allocation using the kernel page size. |
| `tests/abi_arm64/` | Real-switch ABI tests and their assembly helpers. |
| `scripts/check-arm64.sh` | Assembly, cross-check, build, test and emulator run. |

The shared POSIX bootstrap selects the assembly file and saved register layout
at compile time using `ODIN_OS` and `ODIN_ARCH`. The public
names (`Fiber_Context`, `fiber_prepare`, `fiber_switch`, `fiber_stack_alloc`,
`fiber_stack_free`, `FIBER_MIN_STACK_SIZE`, `FIBER_STACK_GUARD_SIZE`) match the
amd64 backend.

## Assembly toolchain

Odin assembles a `.asm` foreign import with `clang` for the target triple. On
arm64 this file is GNU syntax, not NASM. The check script assembles it directly:

    clang --target=aarch64-linux-gnu -c fiber_linux_arm64.asm -o <tmp>.o

No object file is committed. Assembled objects exist only in temporary
directories.

## Context switch

AAPCS64 callee-saved state is saved in a 176-byte frame, with `sp` kept at 16
bytes alignment at every point:

| Offset | Contents |
| --- | --- |
| 0 | x19, x20 |
| 16 | x21, x22 |
| 32 | x23, x24 |
| 48 | x25, x26 |
| 64 | x27, x28 |
| 80 | x29 (fp), x30 (lr) |
| 96 | d8, d9 |
| 112 | d10, d11 |
| 128 | d12, d13 |
| 144 | d14, d15 |
| 160 | FPCR |
| 168 | FPSR |

`weave_fiber_switch` stores the current `sp` through `from`, loads `to` as the new
`sp`, restores FPCR and FPSR, then the saved registers, and `ret`s to x30.

A fiber that has never run gets a bootstrap frame. Its x19 is the entry procedure,
x20 is the argument, and x30 is `weave_fiber_trampoline`. The frame's top is
aligned down to 16 bytes. The trampoline moves x20 to x0, calls x19 with `blr`,
and executes `brk` if the entry returns. The entry sees `sp % 16 == 0`. The new
fiber takes the FPCR and FPSR of the thread that called `fiber_prepare`. The
frame's FPCR and FPSR come from `weave_fiber_capture_fpu`.

FPCR and FPSR are saved whole, including the FPSR cumulative exception flags, so
each fiber keeps its own flags and does not leak them to the next fiber.

## Stack guard and page size

`fiber_stack_alloc` maps `FIBER_STACK_GUARD_SIZE` (64 KiB) of `PROT_NONE` below the
usable region. `mem.PAGE_SIZE` is read from `sysconf(_PAGESIZE)` at program start
on Linux, so the usable size is rounded to the kernel's page size. The allocator
refuses a page size that is not a power of two, or that does not divide the guard.

The emulated kernel uses 4 KiB pages. Test stack allocation on the target kernel
before deploying to a machine with 16 KiB or 64 KiB pages.

## Tests

`tests/abi_arm64` covers:

1. Ping-pong with live locals and nested yields, 50 000 switches.
2. Three fibers round-robin with their own arguments.
3. Entry stack alignment on a misaligned stack start (`sp % 16 == 0` at entry).
4. NEON `#simd[4]f32` locals live across switches.
5. Canaries in x19..x29 and d8..d15, each fiber against the scheduler.
6. FPCR round-toward-zero and FPSR markers per fiber. A new fiber starts with the
   preparing thread's FPCR and FPSR.
7. Stack usable region: page-multiple size, writable first and last bytes, and
   rejected sizes.

The suite checks guard mapping and size arithmetic, but does not exercise a write
below the usable region for a guard fault.

## Verifying

    scripts/check-arm64.sh --install-emulator   # once: qemu-user, capstone, glibc sysroot
    scripts/check-arm64.sh

`--install-emulator` fetches three packages from Arch's `extra` repository into
`.tools/arm64/`. Each one's sha256 must match the repository database, and its
signature must verify against the Arch keyring that pacman installs. Nothing outside
the repository is changed. The emulator and the sysroot are both used only by this
script.

The script checks the pinned compiler, assembles and inspects the switch, then
builds the ABI tests, package tests and examples in a temporary directory.
For a run that requires the emulator and sysroot, use
`WEAVE_ARM64_REQUIRE_RUN=1 scripts/check-arm64.sh`. Otherwise the script can
skip execution when either dependency is missing.

Root package tests under emulation use 4 test threads by default. Set
`WEAVE_ARM64_ROOT_THREADS` to change the count. `tests/abi_arm64` uses one
thread. Native AArch64 hardware has not been tested.

## Deployment limits

- The switch restores a raw trampoline address in x30. Use a build without
  return-address signing or enforced branch target identification. The
  bootstrap lacks PAC signing and a BTI landing pad.
- QEMU exercises the ABI on 4 KiB pages. Check memory ordering, FPCR/FPSR
  preservation and the target page size on native hardware.
- [Stack instrumentation](STACKS.md) is specific to Linux amd64.
