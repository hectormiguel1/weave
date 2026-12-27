# Linux arm64 fiber backend

Status: **verified under qemu-aarch64 user-mode emulation on this x86_64 host.
Not verified on native AArch64 hardware.** Nothing here claims native support.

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

Verified: the 4 KiB page size of the emulated kernel. Not verified: 16 KiB and 64 KiB
kernels. Those paths are plain arithmetic in the same code, but have not been run.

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

Mutation check. Each deliberate break below made the suite fail under qemu:

- FPCR restore removed: one test fails.
- d8 restore removed: one test fails.
- x19 restore removed: the test binary crashes (exit 135).

Not covered: the amd64 suite has write-below-guard SIGSEGV tests. The arm64 suite
has no equivalent yet, so the guard itself is checked only by the allocator's
mapping and size arithmetic.

## Verifying

    scripts/check-arm64.sh --install-emulator   # once: qemu-user, capstone, glibc sysroot
    scripts/check-arm64.sh

`--install-emulator` fetches three packages from Arch's `extra` repository into
`.tools/arm64/`. Each one's sha256 must match the repository database, and its
signature must verify against the Arch keyring that pacman installs. Nothing outside
the repository is changed. The emulator and the sysroot are both used only by this
script.

The script:

1. checks the compiler version against `odin-version.txt`;
2. assembles the switch and helpers with clang and checks the disassembly for the
   save/restore instructions and the 176-byte frame, with no relocations left;
3. copies only the arm64 files and `tests/abi_arm64` into a private directory, so
   unrelated edits in the live tree cannot affect those results;
4. runs `odin check` and `odin build -build-mode:obj` on that subset, and `odin check`
   on `tests/abi_arm64`;
5. copies the whole tree (without `.git` and `.tools`) into a private directory and
   runs `odin check` on the root package for `linux_arm64`. This step is gating;
6. runs `odin check` on each `examples/` package for `linux_arm64`;
7. builds `tests/abi_arm64` and the root package's tests, debug and speed, linked
   with clang's aarch64 driver against the glibc sysroot;
8. builds each example the same way;
9. runs every test binary and every example under `qemu-aarch64`. An example passes
   when it exits 0. Each binary runs inside the temporary directory, so a core dump
   is removed on exit.

Everything the script writes goes to `.tools/arm64/tmp/check.*`, which is removed on
exit. The live tree is not written to.

Steps 7 to 9 are SKIP when the emulator or sysroot is missing. Set
`WEAVE_ARM64_REQUIRE_RUN=1` to make a SKIP a failure.

Root package tests under emulation use 4 test threads by default, set by
`WEAVE_ARM64_ROOT_THREADS`. `tests/abi_arm64` uses one thread. The latest
integrated run passed at 16 root threads; root debug and speed each passed 163
tests in five repeated runs at 16 threads. All 12 examples passed. Native
AArch64 hardware has not been tested.

## Unresolved

- **PAC (pointer authentication).** Odin does not sign return addresses, and the
  bootstrap frame stores the raw trampoline address in x30. A build with
  `-mbranch-protection=pac-ret` would need the switch to sign and authenticate x30
  (`paciasp`/`autiasp` or the `retaa` form). Not implemented. Not tested.
- **BTI (branch target identification).** The linked test binary has no
  `.note.gnu.property` section, so BTI is not enforced. The trampoline's `blr x19`
  would need a `bti c` landing pad at the entry if a BTI-enforced build is used.
  Not implemented. Not tested.
- **Native hardware.** Everything above ran under qemu user-mode emulation. Native
  AArch64 timing, memory ordering, and the kernel's FPCR/FPSR behaviour are not
  verified.
- **Non-4 KiB pages.** See the stack section above.
- **Historical higher-thread hang.** An earlier FIFO open test used a fixed
  20 ms wait before cancelling. It now gates on `runtime_snapshot(.Pool_Job)`,
  and the queued-expiry fixture is deterministic. The prior cause is plausible,
  but not proven. The current QEMU evidence is five successful 163-test root
  debug runs and five successful 163-test root speed runs at 16 threads. This is
  repeated evidence, not a proof. Native AArch64 hardware has not been tested.
- **Stack usage on arm64.** `stack_usage_linux_amd64_test.odin` carries a
  `#+build linux amd64` guard, so the root package compiles for `linux_arm64`. The
  stack-usage API itself is amd64-only. It has no arm64 implementation and is not
  built for arm64.
