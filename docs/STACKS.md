# Fiber stacks on Linux amd64

Each fiber has a fixed-size stack. The default reservation is 256 KiB. Use `Options.stack_size` to change it before starting the runtime. Budget for the deepest call chain in a task, including synchronous libraries it calls.

## Instrumentation API

| Call | What it measures |
| --- | --- |
| `stack_usage_current()` | A snapshot of the running task's stack pointer, size, bytes used and remaining headroom. |
| `stack_headroom()` | The bytes available below the current stack pointer. |
| `stack_current_high_water()` | An estimate of the running task's deepest stack use from pages still resident in memory. |
| `stack_resident_high_water(stack)` | The same estimate for a supplied stack slice. |

Check the returned `ok` flag. The current-task calls return false outside a fiber. In a `Stack_Usage` snapshot, `used = top - sp` and `headroom = sp - base`. The sample includes the call to the query itself.

## Checking stack use

On Linux amd64, run `scripts/check.sh` to check stack instrumentation and ABI
tests. The isolated probe exercises reservations, purging, guard faults, and
frame sizes. Run it from the repository root with the pinned compiler and NASM on `PATH`.

```sh
mkdir -p build
odin build probes/stack_growth -debug -out:build/sg_debug
odin build probes/stack_growth -o:speed -out:build/sg_speed
build/sg_debug
build/sg_speed
```

## Limits

- Each stack reserves address space up front. Its 64 KiB guard and writable region use separate mappings. Check the process mapping limit and the host's memory overcommit policy when running many fibers.
- A large stack frame can skip the guard region entirely. Move large buffers to the heap or a pool. Zero-initializing a large local can touch every page on entry. Use `= ---` only if the code writes each byte before reading it.
- The high-water queries use `mincore`. They measure the distance to the lowest resident page, so they miss pages discarded after use. Recycled stacks can still contain resident pages from earlier tasks. Use the result as a sizing estimate.

## Compiler behavior

- `-o:speed` can remove arrays whose only uses are a few stores and write those
  stores into the red zone. To keep a frame for measurement, pass its address
  to a `#force_no_inline` procedure.
- LLVM can turn a call followed by `return` into a tail call. The caller's frame
  is then gone before the callee samples the stack. Keep work after the
  sample.
- `#force_no_inline` stops inlining, and it does not stop dead-store removal
  or red-zone placement on its own.
