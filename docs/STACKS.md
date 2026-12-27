# Fiber stacks on Linux amd64: usage, reservations, purging, limits

Scope: research notes and instrumentation for the Linux amd64 fiber stacks.
Nothing here changes the scheduler, the context switch, or signal handling.
Live stack copying and growable (movable) stacks are not implemented and are
not recommended for this runtime (see Limits).

## What was added

| File | Purpose |
| --- | --- |
| `stack_usage_linux_amd64.odin` | `stack_usage_current`, `stack_headroom`, `stack_resident_high_water`, `stack_current_high_water`. Read-only. |
| `stack_usage_linux_amd64_test.odin` | Outside-task check, four-task nested-frame run on four workers, and a mincore high-water check. |
| `probes/stack_growth/main.odin` | Isolated probe (not part of the root package). Reservations, fixed addresses, retain/purge, guard fault, frame sizes. |

### Instrumentation API

- `stack_usage_current() -> (Stack_Usage, bool)`. Uses `tls_runtime`,
  `tls_task` and `tls_runtime.tasks[tls_task].stack`. The current stack
  pointer comes from `intrinsics.stack_pointer()`. The query returns false
  outside a task or when the pointer lies outside its stack.
- `Stack_Usage` holds `base`, `top`, `sp`, `size`, `used = top - sp` and
  `headroom = sp - base`. `used + headroom == size` holds by construction.
- `stack_resident_high_water(stack)` uses `mincore` in 2 MiB chunks, scanning
  upward from the base and stopping at the first resident page. The result is
  the page-granular distance from the top to the lowest resident page. It
  counts pages that are still resident. Pages discarded with `MADV_DONTNEED`
  do not count.

## Measured results

Environment: Linux 7.3 (CachyOS), 16 CPUs, 31 GiB RAM, `vm.overcommit_memory=0`,
`vm.max_map_count=1048576`, `ulimit -v` unlimited. Compiler
`dev-2026-12-nightly:709b1cf`, NASM 3.02 from `.tools/bin`.
Probe built with `-debug` and `-o:speed` (`probes/stack_growth`). Output
numbers below are from one run of each build.

### 1. Large fixed reservations demand-page

Each reservation is `mmap(NORESERVE|STACK)` plus a 64 KiB `PROT_NONE` guard
below the usable region, as in `fiber_stack_alloc`.

| Reservation | mmap+mprotect | RSS after reserve | RSS after touching top 64 KiB |
| --- | --- | --- | --- |
| 256 KiB | 2-4 us | +0 KiB | +64 KiB (16 pages) |
| 8 MiB | 1 us | +0 KiB | +64 KiB (16 pages) |
| 256 MiB | 1 us | +0 KiB | +64 KiB (16 pages) |
| 4 GiB | 1 us | +0 KiB | +64 KiB (16 pages) |
| 64 GiB | 1 us | +0 KiB | +64 KiB (16 pages) |

Result: reservation size does not change committed memory. Only touched pages
are resident. The cost is virtual address space and mapping count, not RSS.

Fixed addresses: `MAP_FIXED_NOREPLACE` with hints `0x7e0000000000` and
`0x7f0000000000` for 1 GiB reservations returned the hinted address (guard at
the hint, usable base 64 KiB above it).

Adjacent growth: a second 64 MiB reservation requested directly below an
existing one with `FIXED_NOREPLACE` was refused in both builds. The space below
a mapping is normally taken, so an in-place downward extension cannot be
relied on.

### 2. Retaining and purging while the stack is inactive

1 MiB reservation, 256 KiB used, then the stack is made inactive:

| Step | Resident pages |
| --- | --- |
| touched 256 KiB deep | 64 |
| `MADV_DONTNEED` below a 16 KiB hot window | 4 (the hot window) |
| read a purged byte | 0x00, was 0xAA: content discarded |
| re-touch one purged page | 5, zero-filled on fault |
| refill 256 KiB, then `MADV_FREE` below the hot window | 64 (no pressure, so lazy free kept them) |

Findings:
- `DONTNEED` drops RSS at once and zeroes the content. A purged stack must not
  be assumed to keep data. This is the only purge that frees memory
  deterministically.
- `MADV_FREE` is lazy. Pages stay resident until the kernel reclaims them
  under memory pressure. It was not measured under pressure.
- A retained hot window plus `DONTNEED` for the rest is the practical policy.
  Purged pages cost a page fault and zero-fill on reuse. The cost was not
  timed.

### 3. Guard region

A forked child wrote one byte just below the usable region (inside the
guard). The child kept the default SIGSEGV action, and the parent read
`wait4` status: terminated by signal 11. No signal handler is installed.

### 4. Frame sizes measured by stack-pointer distance

| Case | Debug | -o:speed |
| --- | --- | --- |
| one 96 KiB local, address escaped | 96 KiB | 96 KiB |
| one 96 KiB local, only two volatile stores | 96 KiB | **0 KiB** |
| 8 nested 16 KiB locals, escaped | 128 KiB | 128 KiB |

In `-o:speed` the unescaped array is removed. The two stored bytes move to the
red zone below `rsp`. The frame looks empty, and a tail call can also remove
it. Taking the address of the local and passing it to a non-inlined procedure
keeps the full frame. This is why the root tests and the probe use
`stack_escape_frame` / `escape_frame`.

### 5. Root instrumentation tests

- Outside a task: `stack_usage_current`, `stack_headroom` and
  `stack_current_high_water` all report false on the test thread.
- Nested 16 KiB frames, eight levels, four tasks on four workers, with
  `stack_size = 256 KiB`. Each level must grow `used` by at least one frame and
  shrink `headroom` by at least one frame. Passed in `-debug` and `-o:speed`.
  Mutation check: removing the escape in the test makes the `-o:speed` run fail
  with the levels not growing, so the escape is required and checked.
- High-water: a fresh 256 KiB stack with one byte touched 32 KiB below the top
  reports exactly 32 KiB. Passed in both modes.
- Existing ABI tests (`tests/abi`, `ODIN_TEST_THREADS=1`): 15 of 15 passed in
  `-debug` and `-o:speed`. Guard and switch checks in those tests are unchanged.

The nested test allocates its frames with `intrinsics.alloca` using a runtime
size. This keeps them on the fiber stack when AddressSanitizer moves fixed
locals to its own storage. The same depth checks run in all three builds.

## Limits

- **No growth or movement.** A fiber's stack address is fixed when its context
  is prepared, and pointers into it stay valid. Growing a stack would need
  copying, which breaks those pointers, or in-place extension, which the probe
  showed cannot be relied on. Reserve the full size up front. Reservations cost
  address space, not RSS.
- **Mapping count.** Each stack is two VMAs (PROT_NONE guard, RW usable). With
  `max_map_count=1048576` the practical limit is around 500k stacks per
  process, before other mappings. This was read from sysctl, not stressed.
- **Overcommit mode.** `NORESERVE` was tested only with `overcommit_memory=0`.
  With mode 2 the reservation would count against the commit limit. Not tested.
- **Guard size versus frame size.** The guard is 64 KiB. A frame larger than
  the guard can step over it into a neighbouring mapping if its low part is
  never touched. The zero-initialised `[N]T` locals were checked in
  `probes/stack_growth` disassembly: the memset starts at the frame bottom and
  touches the guard first. Uninitialised locals (`= ---`) skip that, and no
  stack-clash probe loop was seen. Keep large locals out of fibers, or raise
  the guard, if this matters.
- **Frame size is not a bound.** Source size is not stack use under
  `-o:speed`: unescaped locals disappear, and tail calls remove frames. Use the
  sampled `Stack_Usage`, not a computed sum, to judge depth.
- **Zero-initialisation commits pages.** `var: [N]u8` memsets all `N` bytes, so
  a large local commits its whole frame on entry. Use `---` for buffers that
  do not need zeroing.
- **Sampling accuracy.** `used` includes any frame the query adds.
  `stack_resident_high_water` is page-granular and cannot see a
  deeper frame that skipped its lowest page, or pages purged after use.
- **Recycled stacks.** The runtime reuses stacks through `stack_cache`. A
  recycled stack keeps its old resident pages, so its high-water mark reports
  the deepest use across all its tasks since the last purge.

## Compiler constraints observed

- `-o:speed` drops arrays whose only uses are a few stores, and writes those
  stores into the red zone. Force a full frame by passing the address to a
  `#force_no_inline` procedure.
- LLVM turns a call followed by `return` into a tail call. The caller's frame
  is then gone before the callee samples the stack. Keep work after the
  sample.
- `#force_no_inline` stops inlining, and it does not stop dead-store removal
  or red-zone placement on its own.

## Reproduce

```
odin build probes/stack_growth -debug -out:<dir>/sg_debug
odin build probes/stack_growth -o:speed -out:<dir>/sg_speed
<dir>/sg_debug
```

Run `scripts/check.sh` on Linux amd64 for the instrumentation and ABI tests.
Set `WEAVE_ODIN` to the [pinned compiler](../odin-version.txt) and put NASM on `PATH`.
