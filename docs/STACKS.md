# Fiber stacks on Linux amd64: usage, reservations, purging, limits

These notes cover Linux amd64 fiber stack use and limits. Stack copying and
growth are not supported. A fiber keeps the same stack address for its lifetime,
so pointers into the stack remain valid.

## Instrumentation API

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

## Checking stack use

On Linux amd64, run `scripts/check.sh` to check stack instrumentation and ABI
tests. The isolated probe exercises reservations, purging, guard faults, and
frame sizes:

```sh
mkdir -p build
odin build probes/stack_growth -debug -out:build/sg_debug
odin build probes/stack_growth -o:speed -out:build/sg_speed
build/sg_debug
build/sg_speed
```

Set `WEAVE_ODIN` to the compiler pinned in `odin-version.txt` and put NASM on
`PATH`.

## Limits

- **No growth or movement.** A fiber's stack address is fixed when its context
  is prepared, and pointers into it stay valid. Growing a stack would need
  copying, which breaks those pointers, or in-place extension, which the probe
  showed cannot be relied on. Reserve the full size up front. Reservations cost
  address space, not RSS.
- **Mapping count.** Each stack uses two VMAs, one `PROT_NONE` guard and one
  read/write region. The process mapping limit also bounds the number of stacks.
- **Overcommit mode.** Linux overcommit policy can affect large reservations.
  Check the host policy when reserving stacks near the process address-space or
  commit limit.
- **Guard size versus frame size.** The guard is 64 KiB. A frame larger than
  the guard can step over it into a neighbouring mapping if its low part is
  never touched. The zero-initialised `[N]T` locals were checked in
  `probes/stack_growth` disassembly: the memset starts at the frame bottom and
  touches the guard first. Uninitialised locals (`= ---`) skip that, and no
  stack-clash probe loop was seen. Keep large locals out of fibers, or raise
  the guard when large frames are required.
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

## Compiler behavior

- `-o:speed` can remove arrays whose only uses are a few stores, and write those
  stores into the red zone. To keep a frame for measurement, pass its address
  to a `#force_no_inline` procedure.
- LLVM turns a call followed by `return` into a tail call. The caller's frame
  is then gone before the callee samples the stack. Keep work after the
  sample.
- `#force_no_inline` stops inlining, and it does not stop dead-store removal
  or red-zone placement on its own.
