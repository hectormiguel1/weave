# Fibers and ABI

This reference covers Weave's cooperative context-switching backends in `fiber_posix.odin`, `fiber_linux_amd64.asm`, `fiber_linux_arm64.asm`, `fiber_darwin_amd64.asm`, `fiber_darwin_arm64.asm`, `fiber_windows_amd64.odin`, stack mapping in `fiber_stack_*.odin`, and stack introspection in `stack_usage_linux_amd64.odin`.

## Backend overview

| Target | Implementation | Assembler / API | Frame size | FPU state saved |
| --- | --- | --- | ---: | --- |
| Linux amd64 | `fiber_linux_amd64.asm` | NASM (`elf64`) | 64 bytes | `MXCSR`, x87 control word |
| Darwin amd64 | `fiber_darwin_amd64.asm` | NASM (`macho64`) | 64 bytes | `MXCSR`, x87 control word |
| Linux arm64 | `fiber_linux_arm64.asm` | Clang GAS (`aarch64-linux-gnu`) | 176 bytes | `FPCR`, `FPSR`, `d8`-`d15` |
| Darwin arm64 | `fiber_darwin_arm64.asm` | Clang GAS (`arm64-apple-macos11`) | 176 bytes | `FPCR`, `FPSR`, `d8`-`d15` |
| Windows amd64 | `fiber_windows_amd64.odin` | Win32 Fibers (`Kernel32.lib`) | OS-managed | `FIBER_FLAG_FLOAT_SWITCH` (`0x1`) |

On Linux and Darwin, `Fiber_Context` is `distinct rawptr` holding the suspended stack pointer. On Windows, `Fiber_Context` holds the opaque handle returned by `ConvertThreadToFiberEx` or `CreateFiberEx`.

<figure class="weave-diagram">
  <img class="diagram-dark" src="../diagram/fiber-frames.svg" alt="Suspended fiber stack frame layouts for x86-64 (64 bytes) and AArch64 (176 bytes) above 64 KiB PROT_NONE guard pages.">
  <img class="diagram-light" src="../diagram/fiber-frames.light.svg" alt="Suspended fiber stack frame layouts for x86-64 (64 bytes) and AArch64 (176 bytes) above 64 KiB PROT_NONE guard pages.">
  <figcaption>Left: x86-64 SysV 64-byte frame (Linux and Darwin). Right: AArch64 AAPCS64 176-byte frame (Linux and Darwin). Both sit above a 64 KiB PROT_NONE guard page.</figcaption>
</figure>

## x86-64 frame layout (Linux and Darwin)

Both `fiber_linux_amd64.asm` and `fiber_darwin_amd64.asm` follow the System V AMD64 ABI. A suspended fiber stores 64 bytes above the saved `rsp`: `MXCSR` (`u32`) at `+0`, x87 control word (`u16`) at `+4` with 2 padding bytes at `+6`, `r15`..`r12`, `rbx`, `rbp` at `+8`..`+48` (bootstrap puts `arg` in `r13`, `entry` in `r12`, and `0` in `rbp`), and the return address (resume PC or `weave_fiber_trampoline`) at `+56`.

`weave_fiber_switch(from /* rdi */, to /* rsi */)` pushes `rbp`, `rbx`, `r12`-`r15`, reserves 8 bytes, saves `MXCSR` with `stmxcsr` and x87 CW with `fnstcw`, stores `rsp` into `*from`, loads `rsp` from `to`, restores `MXCSR` (`ldmxcsr`) and x87 CW (`fldcw`), adds 8, pops `r15`-`r12`, `rbx`, `rbp`, clears the direction flag (`cld`), and executes `ret`.

On Darwin, Mach-O symbols carry an explicit leading underscore (`_weave_fiber_switch`, `_weave_fiber_trampoline_address`, `_weave_fiber_capture_fpu`) because NASM does not prepend it; LLVM adds the underscore automatically when referencing Odin's `link_name`.

Linux marks `section .note.GNU-stack noalloc noexec nowrite progbits` so the linker keeps the stack non-executable.

### x86-64 trampoline alignment

`fiber_prepare` aligns the stack top downward with `end &~ uintptr(15)` and subtracts `64` (`FIBER_BOOTSTRAP_FRAME_SIZE`). Because `64` is a multiple of 16, `ret` from `weave_fiber_switch` pops the 8-byte trampoline address and leaves `rsp % 16 == 0`. The trampoline executes `mov rdi, r13; call r12`. `call` pushes an 8-byte return address, so `entry` (`task_trampoline`) sees `rsp % 16 == 8`, matching the SysV AMD64 requirement on function entry. If `entry` ever returns, `ud2` traps.

## AArch64 frame layout (Linux and Darwin)

Both `fiber_linux_arm64.asm` and `fiber_darwin_arm64.asm` save AAPCS64 callee-saved state in 176 bytes above `sp` (keeping `sp` 16-byte aligned): `x19`..`x28` at `+0`..`+64` (bootstrap puts `entry` in `x19` and `arg` in `x20`), `x29` (fp) and `x30` (lr) at `+80`, `d8`..`d15` at `+96`..`+144`, and 64-bit slots for `FPCR` (`+160`) and `FPSR` (`+168`, low 32 bits used).

On Darwin arm64, `x18` is the platform register and the switch never touches it. Mach-O symbols carry explicit leading underscores (`_weave_fiber_switch`, `_weave_fiber_trampoline_address`, `_weave_fiber_capture_fpu`), and the trampoline uses the local symbol `Lweave_fiber_trampoline`. Linux uses `.section .note.GNU-stack,"",%progbits`.

Neither arm64 file needs NASM. Odin assembles `.asm` foreign imports for arm64 with `clang`.

### arm64 trampoline alignment

`fiber_prepare` computes `frame := (end &~ uintptr(15)) - 176`. `176` is a multiple of 16, so `add sp, sp, #176; ret` lands in the trampoline with `sp % 16 == 0`. `blr x19` does not push to the stack, so `entry` sees `sp % 16 == 0` as AAPCS64 requires. If `entry` ever returns, `brk #0` traps.

The bootstrap writes an unsigned trampoline address and omits BTI landing pads; builds enforcing PAC or BTI need a different trampoline.

## Bootstrap and ASan unpoisoning

`fiber_prepare` in `fiber_posix.odin` enforces `FIBER_MIN_STACK_SIZE :: 4 * 1024` and rejects address overflow (`end < base`). Before writing the bootstrap frame, it calls:

```odin
sanitizer.address_unpoison_rawptr(raw_data(stack), len(stack))
```

Without unpoisoning, a reused stack from a worker's `stack_cache` retains AddressSanitizer red zones from the previous task and triggers false ASan reports when the new task writes over them.

`fiber_prepare` also captures the caller's live floating-point control state via `_fiber_capture_fpu` so a fresh fiber inherits the worker's rounding mode and exception masks instead of whatever its neighbor left behind.

## Guard pages and stack allocation

`fiber_stack_posix.odin` defines `FIBER_STACK_GUARD_SIZE :: 64 * 1024` (64 KiB). `fiber_stack_alloc` rounds the requested size up to `mem.PAGE_SIZE`, checks that `page` is a power of two and divides `FIBER_STACK_GUARD_SIZE`, maps `FIBER_STACK_GUARD_SIZE + usable`, protects the bottom 64 KiB with `PROT_NONE`, and returns the slice starting immediately above the guard.

- On Linux (`fiber_stack_linux.odin`), `fiber_stack_map` calls `linux.mmap` with `{.READ, .WRITE}` and `{.PRIVATE, .ANONYMOUS, .NORESERVE, .STACK}`, then calls `linux.mprotect(mapping, FIBER_STACK_GUARD_SIZE, {})`.
- On Darwin (`fiber_stack_darwin.odin`), `fiber_stack_map` calls `posix.mmap` with `{.READ, .WRITE}` and `{.PRIVATE, .ANONYMOUS}` (no `.NORESERVE` or `.STACK`), then `posix.mprotect(mapping, FIBER_STACK_GUARD_SIZE, {})`.
- `fiber_stack_free` subtracts `FIBER_STACK_GUARD_SIZE` from `raw_data(stack)` and unmaps `FIBER_STACK_GUARD_SIZE + len(stack)`.

Each worker caches up to 8 retired stacks in `worker.stack_cache: [8][]byte`. Cache hits happen inside `rt.mutex` in `publish_terminal_locked`; `mmap`/`munmap` always run outside `rt.mutex`.

In `run_with_entry`, `options.stack_size < 64 * 1024` falls back to the default `256 * 1024` (256 KiB).

## Windows native fibers

`fiber_windows_amd64.odin` uses Win32 fibers directly instead of custom assembly:

- `fiber_worker_open` converts each worker thread with `ConvertThreadToFiberEx(nil, FIBER_FLAG_FLOAT_SWITCH)`. If conversion fails, `worker.startup_error = .IO` aborts startup cleanly.
- `fiber_task_create` calls `CreateFiberEx(0, win.SIZE_T(stack_reserve), FIBER_FLAG_FLOAT_SWITCH, start, parameter)`. Commit size is `0` so Windows commits pages on demand and manages guard pages.
- `fiber_task_start` wraps `task_trampoline` with the `"system"` calling convention and traps in `for {}` if it ever returns.
- `fiber_switch` ignores `from` (Windows stores state in the fiber object) and calls `win.SwitchToFiber(rawptr(to))`.
- `fiber_task_delete` calls `win.DeleteFiber` only after the task switches back to the worker's converted thread fiber.
- `fiber_worker_close` calls `ConvertFiberToThread` after every task fiber is deleted.

Windows does not populate `worker.stack_cache`.

## Task trampoline

`task_trampoline` (`proc "c"`) executes on the task's private stack:

1. Sets `context = runtime.default_context()`, initializes a 64 KiB minimum-block `Default_Temp_Allocator` backed by `runtime.heap_allocator()`, installs `rt.logger`, and seeds a per-task `rand.PCG_Random_State` from `rt.id * 0x9e3779b97f4a7c15 ~ slot ~ generation`.
2. Calls `t.entry(t.data)`.
3. Closes any lingering blocking region (returning `.Invalid` if one leaked).
4. Runs `task_scope_drain` if `t.submitted_child && !t.explicit_scope_drained`.
5. Calls `completion_cleanup(t)` and destroys the temp allocator.
6. Sets `worker.return_value` and `worker.returned = true`, then switches back to `worker.fiber`.

## Linux amd64 stack usage inspection

`stack_usage_linux_amd64.odin` exposes four `contextless` inspection procedures (re-exported in `tasks/`):

- `stack_usage_current()` returns `Stack_Usage{base, top, sp, size, used, headroom}` using `intrinsics.stack_pointer()`, returning `ok = false` outside a task or if `sp` lies outside `[base, top)`.
- `stack_headroom()` returns `sp - base`.
- `stack_resident_high_water(stack)` scans upward from `base` using `linux.mincore` in chunks of `STACK_RESIDENCY_CHUNK_PAGES :: 512` (2 MiB per syscall at 4 KiB pages) and stops at the first resident page. It returns `top - lowest_resident_page_addr`.
- `stack_current_high_water()` runs `stack_resident_high_water` on the current task's stack.

Because `mincore` inspects demand-paged residency, pages discarded with `MADV_DONTNEED` are not counted, and the granularity is 4096 bytes.
