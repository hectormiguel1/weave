# Weave cleanup specification V1

**Approved for independent implementation lane (cleanup + 5 bug fixes)**

## Objective

Trim dead prototypes, disabled compile-time flags, duplicated internal wrappers, and test bloat from Weave without changing its public API or breaking tuned hot paths.

Baseline on commit `419e4bf` (`next`), measured by `/home/hectorr/.agents/skills/ai-cleaner/scripts/odin-shape.sh`:

- Production Odin: 13,428 lines (10,433 root, 1,955 `containerfs`, 176 `archivefs`, 378 facades, 158 `memory`/`common`/`fsmodel`, 328 `ports/`).
- Test Odin: 17,263 lines across 81 files (3,835 lines more tests than production code).
- Shape counts: 73 manual error returns, 25 multi-statement lines, 103 lines over 120 chars, 2 library `fmt.println` calls (both in `ports/`).

Target after V1:

- Production Odin: <= 12,800 lines (estimated ~12,617, about -6.0%), plus -149 Odin and -70 asm lines outside the production count.
- Test Odin: strictly fewer lines than production Odin (estimated ~10,145, about -41.2%) while holding >= 80% executable coverage and zero tracked leaks.
- Every `odin-shape.sh` count at or below baseline, with 0 library prints and 0 multi-statement lines.

## Assumptions

The spec below rests on these assumptions. Correct any that differ before launching the implementation lane:

1. The public API is strictly locked: every documented type, procedure, parameter list, result, error code, and facade alias in `docs/API.md`, `docs/FILESYSTEMS.md`, `docs/RECIPES.md`, `docs/host-loop.md`, `docs/lifecycle.md`, `tasks/`, `files/`, `streams/`, `net/`, `memory/`, `containerfs/`, and `archivefs/` stays unchanged.
2. External callers in `../ff13-studio/{apps,ui,sdk}`, `../bifrost`, and `../bifrost-ui`, plus the studio keep list (`then_on_owned`, `runtime_status`, `process_run`, `walk`, `containerfs` with its catalog), stay untouched in signature and behavior.
3. `containerfs/compression.odin` and `containerfs/compression_test.odin` are off-limits because a parallel lane adds zstd support there.
4. Tuned hot paths in `scheduler.odin`, `pools.odin`, `uring.odin`, and `direct_io.odin` keep their runtime algorithms untouched unless backed by before and after measurements.
5. Implementation runs in a separate worktree branched from `next` (`git worktree add ../weave-cleanup -b cleanup next`), commits one subject per commit, and never pushes.

## Changes in scope

Execute in this order so each commit shrinks the next.

### 1. Delete dead bring-up prototypes

- Delete `ports/darwin/` (`fiber.odin`, `kqueue.odin`, `roundtrip.odin`, `fiber_darwin_arm64.asm`: 143 Odin + 61 asm). Nothing imports or references it; root `fiber_posix.odin`, `fiber_darwin_arm64.asm`, and `net_reactor_darwin.odin` are the live Darwin code.
- Delete `ports/windows/` (`fiber.odin`, `iocp.odin`, `roundtrip.odin`, `roundtrip/payload.bin`: 185 Odin). Remove the `ports/windows` check and roundtrip build/run blocks from `scripts/check-windows.sh` (lines 264, 301-309) and `scripts/check-windows.ps1` (lines 20, 403-418). Root `fiber_windows_amd64.odin`, `file_port_windows.odin`, `fiber_windows_amd64_test.odin`, and `files_windows_test.odin` cover the live Windows fiber and IOCP code.
- Delete `probes/abi/` (10 Odin + 1 asm: 149 Odin + 9 asm). Nothing references these Step 1 compiler probes. Keep `probes/stack_growth/main.odin` (referenced by `docs/STACKS.md`).

### 2. Delete disabled `#config` experiments

- Delete `frame_cache.odin` (47 lines, `CACHE_FRAMES :: #config(WEAVE_FRAME_CACHE, false)`), its two `when CACHE_FRAMES` lines in `scheduler.odin` (`worker_main`), and replace `task_frame`/`task_frame_cleanup` calls in `future.odin` and `direct_io.odin` with `alloc_frame`/`frame_free`. Zero callers enable `WEAVE_FRAME_CACHE`.
- Delete `SCHEDULER_ADAPTIVE_SPIN :: #config(WEAVE_ADAPTIVE_SPIN, false)`, `adaptive_spin`, and the unused `spin_budget` locals in `scheduler.odin` and `pools.odin` (~18 lines). Keep `SCHEDULER_SPIN_ENABLED` and the active fixed `scheduler_idle_spin` call unchanged.

### 3. Unify native whole-file reads

- In `files_whole.odin` and `files.odin`, remove `read_entire_file_two_trip`, `whole_read_job`, `Whole_Read_Args`, and `Whole_Read_Result` (~45 lines).
- Route non-ring `read_entire_file_until` through `whole_heap_job` (one blocking pool trip into heap memory) and call `fs_adopt(result.value, runtime.heap_allocator(), context.allocator)` to hand off zero-copy for heap callers or copy into `context.allocator` and free the heap scratch before returning.
- Preserve every contract: partial bytes returned on mid-read failure/cancellation/deadline belong to `context.allocator` and free cleanly with `delete(data, context.allocator)`, missing or refused opens return `nil` with zero leaked descriptors, and `read_entire_file_staged` stays for `enable_uring = true`.

### 4. Unify async I/O wrappers and unclaimed-result cleanup

- Add one package-private `release_result($T, value: T)` helper and one `take_result` clearing rule covering `[]byte`, `Blob`, `[]Dir_Entry`, and `TCP_Socket`, replacing the four scattered `when T == ...` cleanup blocks in `future.odin`, `direct_io.odin`, `promise.odin`, and `shared.odin`.
- Collapse duplicated `work` and `fallback` closures at `direct_async` call sites in `direct_io.odin`, `fs_paths.odin`, `fs_ops.odin`, `fs.odin`, `blob.odin`, `fs_handles.odin`, and `io_async.odin` (~85 lines). For pure blocking-pool operations (`stat_path`, `ls`, `fs_change`, non-IOCP `handle_async`), share one job procedure and let `direct_async` run `pool_run(.Blocking, ...)` as its fiber fallback rather than repeating validation and dispatch twice.
- Keep `direct_io_test.odin`'s zero-extra-stack behavior intact (`stack_allocations == 1`, `stack_reuses == 0`).
- In `io_async.odin`, fold repetitive anonymous-struct `async_*` wrappers (`async_file_stat`, `async_file_sync`, `async_read_ranges_at`, `async_write_ranges_at`, `async_resolve`, `async_send_to`, `async_recv_from`, etc.) using small polymorphic helpers matching the existing `async_positional` and `async_buffer` pattern (~35 lines saved).

### 5. Simplify promise, finish, and diagnostics glue

- In `promise.odin` and `scheduler.odin`: make `deferred(T)` park its admitted task slot directly in `.Parked` (`wait_reason = .Explicit`, `wait_interruptible = true`) without allocating a 256 KiB fiber stack or running `task_trampoline`. When `promise_resolve` succeeds (or cancellation/deadline fires), publish terminal state directly under `rt.mutex` via `publish_terminal_locked`. Preserve all `deferred` semantics: `.Invalid_Future` on stale/foreign runtime, `.Closed` on double-resolve or after cancellation/completion, Blob ownership transfer on success only, and scope accounting.
- In `future.odin` and `scheduler.odin`: fold `finish` (`cancel_and_join`'s only caller) into `future_consume` with a `take_value: bool` parameter (single lock acquisition instead of `task_join_internal` + `task_release`). When `take_value == false`, do not clear `result.value` before running `cleanup(data)` so unclaimed `[]byte`, `Blob`, `[]Dir_Entry`, and `TCP_Socket` values still free cleanly. Keep `finish` itself exported as a 2-line wrapper if anything external might rely on the symbol listed in `docs/lifecycle.md`.
- In `diagnostics.odin` and `status.odin`: share one internal task-slot counting helper under `rt.mutex` so both views stay in sync without duplicating the `rt.tasks[1:]` state switch (~25 lines).
- Inline trivial single-line internal forwarders: `batch_read_worker_stop` (`fs_batch.odin`), `file_ranges_job` (`file_ranges.odin`), `batch_read_pool_job` (`fs_batch.odin`).

### 6. Odin shape hygiene and privacy

- Convert the 73 manual `if err != .None { return ..., err }` checks flagged by `odin-shape.sh` to `or_return` where clear (~65 lines saved).
- Split all 25 multi-statement lines (`a; b`) onto one statement per line.
- Wrap or tighten the 103 lines exceeding 120 characters.
- Remove redundant post-`make` checks (`if err != nil || len(x) != n { if len(x) > 0 { delete(x) } }`) in `scheduler.odin`, `pools.odin`, `channel.odin`, and `select.odin` (~25 lines).
- Trim repetitive multi-paragraph diary comments and `// ----` section banners in `files.odin`, `fs_batch.odin`, `status.odin`, and `diagnostics_deadlock.odin` while keeping concise one-line comments for ownership, lock order, and caller rules.
- Mark internal-only helpers and types `@(private)` across `blocking_region.odin`, `diagnostics.odin`, `diagnostics_deadlock.odin`, `diagnostics_trace.odin`, `sync.odin`, `channel.odin`, `select.odin`, `uring.odin`, `net*.odin`, and `proc_io*.odin`, leaving every symbol in `docs/`, `scripts/check-aliases.py`, `tests/consumer/`, `tests/host_loop/`, and `tests/abi*` exported.

### 7. Five bug fixes (separate commits, test first)

Each bug gets its own commit with a failing test before the fix:

1. `net.odin:278` and `net_darwin.odin:26`: `_net_address` falls through when `ep.address == nil` and returns `.None` with zero family, making `listen_tcp({})` and `dial_tcp({})` fail with `.IO` instead of `.Invalid` (matching `net_windows.odin:97`). Return `a, .Invalid` when `ep.address == nil`.
2. `uring.odin:386`: `ring_io` fallback when `!available` returns `(0, err)` when `blocking_until` fails before running, instead of `(-1, err)` like every other error path in `ring_io`. Use `blocking_until_outcome` and return `(-1, err)` when `!ran`.
3. `proc_io_windows.odin:219`: `windows_command_line` ignores the allocator error from `make([]u16, len(wide)+1, allocator)` before writing `out[len(wide)] = 0`. Check the error and return `nil, .Out_Of_Memory`.
4. `containerfs/catalog.odin:59`: `catalog_loose` opens and stats `path` on disk before checking `catalog_write(t)`, returning `.IO` instead of `.Invalid`/`.Closed` for a nil or retired catalog. Check `t` state before calling `os.open`.
5. `containerfs/serialize.odin:13`: `mount_populated` runs `populate` before checking `check_fresh(c)`, doing wasted work when `c` is already mounted or retired. Check `check_fresh(c)` under `c.mu` before staging (and re-check on publish).

### 8. Consolidate tests below production line count

Target: cut 17,263 test lines to < 12,000 (estimate ~10,145) while keeping >= 80% executable coverage, leak detection, and all edge-case checks:

- Add one shared `test_helpers_test.odin` in root `weave` providing `run_serialised`, `test_in_dir`, `in_temp_dir`, `fail`, `wait_flag`, and `check`, replacing 11 per-file copies across `files_test.odin`, `fs_test.odin`, `fs_batch_test.odin`, `whole_file_test.odin`, `owned_consumer_test.odin`, `pools_test.odin`, `dispatcher_test.odin`, `future_test.odin`, `scope_policy_test.odin`, `uring_test.odin`, and `select_deadline_test.odin`.
- Replace one-line top-level dummy procedures and `@(test)`+`app_*` pairs with inline procedures and table-driven loops (`future_test.odin` currently has 77 procedures in 610 lines; `pools_test.odin` has 49 in 604 lines; `fs_test.odin` has 42 in 526 lines).
- Merge redundant or split suites where no doc links the filename: fold `whole_file_test.odin` into `files_test.odin`, `select_deadline_test.odin` into `select_test.odin`, `sync_deadline_test.odin` into `sync_test.odin`, `integration_deadline_test.odin` into `integration_test.odin`, and `containerfs/real_api_test.odin` into `containerfs/container_test.odin`.
- Keep doc-linked test filenames (`host_budget_test.odin`, `dispatcher_owned_test.odin`, `owned_consumer_test.odin`, `pipeline_shutdown_test.odin`, `archivefs/archive_test.odin`, `fs_provider_test.odin`), trimming duplicated assertions inside `owned_consumer_test.odin` (613 lines -> ~150) and `dispatcher_test.odin` (418 -> ~220).
- Route white-box tests in `scheduler_test.odin`, `scheduler_perf_test.odin`, `fs_batch_test.odin`, and `pools_test.odin` through the public API wherever behavior does not require a private hook; keep `uring_enter` fault injection and timer-heap invariant checks concise.
- Keep `tests/abi/`, `tests/abi_arm64/`, and `tests/abi_darwin/` as three standalone packages (required by `scripts/check.sh`, `scripts/check-arm64.sh`, and `scripts/check-darwin.sh`), compacting duplicated test boilerplate inside each (1,553 -> ~1,000 lines).
- Keep `tests/consumer/` and `tests/host_loop/` intact as external-package API verification, trimming repetitive setup (1,258 -> ~900 lines).
- Do not edit `containerfs/compression_test.odin` (stays untouched for the zstd lane).

## Toolchain and commands

Pinned compiler: `/home/hectorr/Development/SDK/Odin/odin` (`odin-version.txt`, `dev-2026-12-nightly:709b1cf`).

### Worktree rule

Run inside the dedicated `cleanup` worktree branched from local `next` (already created by T3 Code when launched via worktree strategy; if run manually, use `git worktree add ../weave-cleanup -b cleanup next`). Never edit the shared checkout directly and never push.

### Scratch directory rule

Always put scratch files and compiler temp output under the worktree's disk-backed `build/`, never `/tmp`:

```sh
mkdir -p build/tmp
export TMPDIR="$PWD/build/tmp" TEMP="$PWD/build/tmp" TMP="$PWD/build/tmp"
```

### Fast checks while working (no builds or test binaries)

Run `odin check` across all targets and verify aliases and shape counts after each slice:

```sh
WEAVE_ODIN=/home/hectorr/Development/SDK/Odin/odin
python3 -B scripts/check-aliases.py
bash /home/hectorr/.agents/skills/ai-cleaner/scripts/odin-shape.sh
git diff --check

for target in linux_amd64 linux_arm64 windows_amd64 darwin_arm64 darwin_amd64; do
  for pkg in . containerfs archivefs tasks files streams net memory common fsmodel tests/consumer tests/host_loop; do
    "$WEAVE_ODIN" check "$pkg" -no-entry-point -target:"$target" -thread-count:2
  done
done
"$WEAVE_ODIN" check tests/abi -no-entry-point -target:linux_amd64 -thread-count:2
"$WEAVE_ODIN" check tests/abi_arm64 -no-entry-point -target:linux_arm64 -thread-count:2
"$WEAVE_ODIN" check tests/abi_darwin -no-entry-point -target:darwin_arm64 -thread-count:2
"$WEAVE_ODIN" check tests/abi_darwin -no-entry-point -target:darwin_amd64 -thread-count:2
```

### Final verification (once, at the end)

Run one integrated build and test pass with `scripts/check.sh`, plus `odin-shape.sh` and line-count verification:

```sh
WEAVE_ODIN=/home/hectorr/Development/SDK/Odin/odin bash scripts/check.sh
bash /home/hectorr/.agents/skills/ai-cleaner/scripts/odin-shape.sh
python3 -B scripts/check-aliases.py
```

Clean up temporary scratch directories under `build/tmp` when finished. Do not run `scripts/check.sh` repeatedly between intermediate slices.

## Project structure and code style

Keep the existing package layout and keep the four isolated arm64 fiber files (`fiber_posix.odin`, `fiber_stack_posix.odin`, `fiber_stack_linux.odin`, `fiber_linux_arm64.asm`) self-contained because `scripts/check-arm64.sh` copies them standalone.

Style rules (from `ai-cleaner/references/odin.md` and `AGENTS.md`):

- Full words, one statement per line, lines <= 120 characters. No semicolon-cramming.
- Prefer `or_return`, `or_else`, `defer` next to acquisition, `#+private` or `@(private)`, and parametric procedures over copy-pasted wrappers.
- Never cram lines or push production logic into tests to inflate line savings.
- Comment only the why, lock order, or caller ownership rule in one line.

Example of target style:

```odin
@(private)
open_and_pin :: proc(c: ^Container, path: string) -> (v: View, err: w.Error) {
	if c == nil {
		return {}, .Invalid
	}
	pin(c) or_return
	defer if err != .None {
		unpin(c)
	}
	return borrow_pinned(c, path)
}
```

## Testing strategy and success criteria

Phase 2 and Phase 3 are complete when every condition below passes:

1. **Line reduction:** `odin-shape.sh` reports production Odin <= 12,800 lines (down from 13,428) and test Odin strictly below production Odin (down from 17,263).
2. **Shape gate:** Every count in `odin-shape.sh` is <= baseline; `a library that prints` is 0; `several statements on one line` is 0; `errors passed on by hand` drops by >= 60.
3. **API lock:** `python3 -B scripts/check-aliases.py` passes; `tests/consumer` and `tests/host_loop` pass unchanged in public signatures; `ff13-studio` and `bifrost-ui` symbols remain source-compatible.
4. **Cross-target checks:** `odin check` passes with zero errors across `linux_amd64`, `linux_arm64`, `windows_amd64`, `darwin_arm64`, and `darwin_amd64`.
5. **Final suite and coverage:** `scripts/check.sh` passes on Linux amd64 with zero failures, zero leaks, and >= 80% executable coverage.
6. **Bug coverage:** Each fixed bug has a regression test covering the failure mode.
7. **Whole-diff review (Phase 3):** One independent reviewer reads the complete diff against this spec before handing back.
8. **Graphify:** Check `graphify-out/coverage.json` freshness and record one concise source-backed result with `graphify save-result` and `graphify reflect` after verified work.

## Boundaries

- **Always:** Work alone during Phase 2 (`ai-cleaner` rule: one author holds the whole design); keep commits small, readable, and one subject per commit; keep `build/` scratch under the worktree; run `odin check` across all targets before committing; pass Caveman Ultra, Ponytail, and Unslop to the Phase 3 reviewer.
- **Ask first:** Any removal or signature change to a public symbol, facade alias, or exported root helper; any change to tuned hot-path algorithms in `scheduler.odin`, `pools.odin`, or `uring.odin`; any edit to `scripts/check.sh`.
- **Never:** Edit `containerfs/compression.odin` or `containerfs/compression_test.odin`; run `git push`; use `/tmp` for compiler scratch; run multiple full builds/test suites during Phase 2; silence failing tests or cut boundary validation to hit line targets; read or copy earlier `build/ai-cleaner*.md` files as design shortcuts.

## Out of scope (deferred to V2)

Protected by the V1 public API lock (~2,520 prod lines total); evaluate only if V2 permits breaking API changes:

- Collapsing 70 public `_until`/`_deadline`/`_timeout`/`_outcome`/`async_*` twins into defaulted parameters or multi-arg `async` (~620 lines).
- Unifying `File` (`files.odin`, Linux io_uring) and `FS_Handle` (`fs_handles.odin`, Windows IOCP) into one file handle type (~450 lines).
- Removing arrow-syntax method tables (`FS_Methods`, `Provider_Ops`, `Future_Ops`, handle/blob/walk/completion/shared/promise ops: ~385 lines).
- Removing the 4 facade alias packages (`tasks/`, `files/`, `streams/`, `net/`: 378 lines).
- Removing `containerfs/view_ring.odin` (255 lines, zero callers in `ff13-studio`, `bifrost`, or `bifrost-ui`).
- Merging `Runtime_Info`/`runtime_snapshot` with `Runtime_Status`/`runtime_status` (~270 lines).
- Removing standalone public `Ring` (`ring_init`/`ring_read*`/`ring_write*`/`ring_close`: ~120 lines).
- Note for the parallel zstd lane on `containerfs/compression.odin`: line 74 checks `spec.codec > Codec.LZ4_Frame` instead of `spec.codec > max(Codec)`.

## Decisions locked for V1

1. `ports/windows`: delete `ports/windows/` and `ports/darwin/` and remove the two `ports/windows` bring-up steps from `scripts/check-windows.sh` and `scripts/check-windows.ps1`.
2. Exported zero-caller or test-only root helpers (`task_join_until`, `wait_set_deadline`, `scheduler_stack_stats`, `pools_init_with_limits`, `task_status_of`, `fsmodel/`): keep under V1 API lock.
3. `containerfs/view_ring.odin` (255 lines, zero external callers): keep under V1 API lock.
4. Five bug fixes in Section 7: included in this lane, one commit per bug with a regression test.
