# Fiber stacks on Linux amd64

Each task runs on a fixed-size fiber stack. The default is 256 KiB. Set
`Options.stack_size` before starting the runtime to choose another size. Values
below 64 KiB use the 256 KiB default. Include synchronous library calls and
deep recursion when estimating a task's stack needs.

The Linux amd64 API reports current usage and a page-residency estimate with
these calls.

- `stack_usage_current()` returns stack bounds, the current stack pointer,
  bytes in use, and remaining headroom.
- `stack_headroom()` returns the remaining bytes below the current frame.
- `stack_current_high_water()` estimates use from resident pages on the
  running task's stack.
- `stack_resident_high_water(stack)` makes the same estimate for a stack slice.

Check each call's `ok` result. Current-task queries fail outside a task. The
high-water queries scan with `mincore`, so use them for diagnostics rather
than a hot path. Their estimate is page-granular, misses pages discarded after
use, and can include pages left resident on a recycled stack.

Stacks reserve address space and have a 64 KiB guard region. A large stack
frame can jump over the guard, so move large buffers to the heap or a pool.
Zero-initialized large locals can touch every page when a task starts.

For a focused stack probe, build and run it from the repository root with the
pinned Odin compiler and NASM on `PATH`.

```sh
mkdir -p build
odin build probes/stack_growth -debug -out:build/sg_debug
odin build probes/stack_growth -o:speed -out:build/sg_speed
build/sg_debug
build/sg_speed
```

Compiler optimization affects measurements. Speed builds can remove unused
locals or turn a call into a tail call, so leave work after the sampled call
and pass a local's address to a `#force_no_inline` procedure when the frame
must remain present.
