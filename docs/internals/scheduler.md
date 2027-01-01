# Scheduler and scopes

This reference covers the scheduler core in `scheduler.odin`, structured scopes in `scope_engine.odin`, snapshots in `diagnostics.odin`, stall detection in `diagnostics_deadlock.odin`, and runtime shutdown in `shutdown.odin`.

## Task slot table and ABA protection

A runtime allocates one contiguous slice `rt.tasks` of length `max_tasks` (default `4096`, minimum `2`, hard limit `max(u32)`). Slot `0` is a sentinel that never holds a task. Slot `1` belongs to the root task created in `run_with_entry` with `generation = 1`. Slots `2..max_tasks-1` start on the singly linked freelist rooted at `rt.free_head`.

Every handle carries a `Task_Token`:

```odin
Task_Token :: struct { runtime: u64, slot, generation: u32 }
Wait_Token :: struct { task: Task_Token, generation: u32 }
```

When `task_submit` pops a slot from `rt.free_head`, it increments `t.generation` and skips `0`. `task_valid_locked` rejects a token if `t.runtime != rt.id`, `t.slot == 0`, `t.slot >= len(rt.tasks)`, `t.generation != token.generation`, or `t.state == .Free`. A second generation counter, `t.wait_generation` (also skipping `0`), guards every park/wake registration so a late timer or reactor edge from an earlier wait cannot wake a newer wait on the same task.

`Task_Record` splits hot launch state into `Task_Header` (cleared in one struct assignment on reuse) and keeps larger per-slot objects (`fiber`, `ctx`, `temp` default temp allocator, and `rng` PCG state) outside the reset.

## Task states and wait states

`Task_Status` has five states and pairs with a four-state `Wait_State` handshake under `rt.mutex`.

<figure class="weave-diagram">
  <img class="diagram-dark" src="../diagram/task-states.svg" alt="Task_Status transitions across Free, Queued, Running, Parked, and Complete, and Wait_State transitions across None, Registering, Parked, and Woken.">
  <img class="diagram-light" src="../diagram/task-states.light.svg" alt="Task_Status transitions across Free, Queued, Running, Parked, and Complete, and Wait_State transitions across None, Registering, Parked, and Woken.">
  <figcaption>Task slots move from Free through Queued, Running, Parked, and Complete; Wait_State avoids lost wakes when a wakeup lands before fiber_switch.</figcaption>
</figure>

A task also tracks `Wait_State` (`None`, `Registering`, `Parked`, `Woken`) under `rt.mutex`:

1. `wait_begin` calls `wait_register_locked`, sets `wait_state = .Registering`, bumps `wait_generation`, and arms the earliest effective deadline when `interruptible` is true.
2. If a wake arrives before the task switches out (`wait_wake_locked`), `wait_complete_locked` sets `wait_result` and `wait_state = .Woken` without queueing a second time.
3. `wait_park_locked` sees `.Woken` and returns immediately without calling `fiber_switch`. Otherwise it sets `wait_state = .Parked` and `state = .Parked`, unlocks `rt.mutex`, switches to `worker.fiber`, and re-locks on return.
4. `wait_clear_locked` removes any timer entry and resets `wait_state` to `.None`.

`Wait_Reason` classifies parks into `Other`, `Sleep`, `Join`, `Channel_Send`, `Channel_Receive`, `Select`, `Semaphore`, `Wait_Group`, `Socket_Read`, `Socket_Write`, `Pool_Job`, `File_IO`, and `Explicit`.

## Worker queues and scheduling

`run_with_entry` validates `0 <= workers <= 64` and `0 <= spare_workers <= 64 - n`. When `options.workers == 0`, `n = min(os.get_processor_core_count(), 8)`. Total threads created equal `n + spare_workers`.

Each `Worker` owns two FIFO `Task_Queue` lists guarded by `rt.mutex`:

- `fresh` holds tasks with `owner < 0` that have never started. `queue_push_locked` distributes fresh tasks round-robin via `rt.next_queue % rt.base_workers` and increments `rt.fresh_count`.
- `pinned` holds tasks already bound to that worker (`t.owner == worker.index`). Once a worker dispatches a task, `t.owner` stays fixed so its stack and TLS remain valid.

When `queue_pop_locked` runs on worker `w`, `limit := rt.base_workers + rt.blocked_workers`. A worker inside `0..<limit` can steal a fresh task from `(w + offset) % limit` when `rt.fresh_count > 0` and either `own.prefer_fresh` is true or `own.pinned.head == 0`. Alternating `prefer_fresh` prevents starvation between pinned resumes and fresh launches. Spares outside `limit` only resume their own pinned fibers.

Before sleeping on `worker.ready`, an idle worker checks `worker.short_waits > 0` (tasks parked on `.Pool_Job` or `.File_IO`). If `rt.spin` is enabled (`WEAVE_IDLE_SPIN` default `true` and core count > 1), it calls `scheduler_idle_spin` on `worker.wake_seq` with a `SCHEDULER_IDLE_SPIN_NS` budget of `20_000` ns (20 microseconds), spinning in chunks of 32 `sync.cpu_relax()` iterations without holding `rt.mutex`. On wakeup from a remote push onto `pinned`, `queue_push_locked` bumps `wake_seq` atomically and signals `worker.ready` if `worker.sleeping` is true.

## Timer heap

`rt.timer_heap` is a binary min-heap sized to `max_tasks`, indexed by `deadline_ns` on `time.tick_now()._nsec`. Each `Task_Record` stores its reverse index `timer_index` (`-1` when absent).

- `timer_push_locked` sifts up in O(log n) and wakes sleeping workers only when the new entry becomes the root (`deadline_ns < rt.timer_heap[0].deadline_ns`).
- `timer_remove_locked` swaps in the last element and sifts either up or down in O(log n).
- `worker_main` expires all roots with `deadline_ns <= now` under `rt.mutex`. Each entry validates `generation`, `wait_generation`, `wait_deadline_ns`, `wait_interruptible`, and `wait_state` before calling `wait_complete_locked`.
- On Windows, `scheduler_timer_wait_duration` clamps positive waits to at least 1 ms and caps them at `0xffff_fffe` ms because `cond_wait_with_timeout` converts nanoseconds to a `u32` millisecond count.

Effective deadlines combine three sources via `earlier_deadline` (where `0` means no deadline):

```odin
effective_deadline = min_nonzero(task_deadline_ns, inherited_deadline_ns, scope_deadline_ns)
```

`wait_rearm_deadline_locked` takes `min_nonzero(effective_deadline, wait_explicit_deadline_ns)`. Ties report `.Deadline`.

## Cooperative yielding and cancellation

`yield()` calls `scheduler_yield(false)`, which sets `t.state = .Queued`, saves `context`, pushes the task onto its worker's `pinned` queue, and switches to `worker.fiber`. `scheduler_yield(true)` switches only when a runnable peer exists on the same worker, used by pipe retries on single-worker runtimes. `checkpoint()` refuses active blocking regions, calls `check_cancel()`, yields, and calls `check_cancel()` again.

Cancellation is sticky:

- `cancel_wait_locked` sets `t.cancelled = true` and wakes interruptible waits (`.Registering` or `.Parked`) with `.Cancelled`.
- `task_cancel_subtree_locked` walks the parent's `child_head` / `sibling_next` tree iteratively without recursion.
- `cancel_task_locked` also notifies an explicit scope via `scope_external_cancel_locked` and unholds FIFO-queued children via `scope_cancel_held_locked`.
- Non-interruptible waits (pool jobs, file I/O, drain joins) ignore cancel wakeups until the OS call completes, then report `.Cancelled`.

Running tasks check cancellation cooperatively via `check_cancel()`, `checkpoint()`, or any interruptible wait. `prepare_task_locked` checks deadline expiration and `t.cancelled` before allocating a stack for a fresh task; resumed tasks always run so their `defer` blocks execute.

## Explicit scopes and policies

`scope_execute` runs inside a dedicated owner task with `Scope_Engine_State` allocated for the call. `rt.mutex` serializes child submission, permit promotion, decision recording, and terminal publication.

| Policy | Behavior on child completion or rejection |
| --- | --- |
| `.Fail_Fast` | First non-`.None` error decides the scope and cancels owner and subtree |
| `.Wait_All` | Waits for all children; returns `first_error` after drain |
| `.First_Complete` | First terminal child (or admission error unless externally cancelled) wins and cancels siblings |
| `.First_Success` | First `.None` child wins and cancels siblings; otherwise returns `first_error` or `.Invalid` |
| `.Quorum` | Wins once `succeeded >= opts.quorum`; fails early if `succeeded + pending < opts.quorum` after `body_done` |
| `.Supervisor` | Records child errors in `report` and `opts.errors`; scope returns `body_result` |

Concurrency limits (`opts.max_concurrency > 0`) hold excess children in `.Queued` state with `scope_parent_held = true`. They still occupy task slots. When an active child finishes, `scope_promote_held_locked` advances `promotion_cursor` FIFO and pushes eligible children onto the run queue (or cancels them directly if a decision or external cancel already occurred).

Even when a policy decides early, `scope_execute` calls `drain_children_locked` before returning. Every child finishes and releases its slot and cleanup outside `rt.mutex`. If `opts.errors` is non-empty, `scope_execute` copies up to `len(opts.errors)` per-child results in submission order.

## Implicit scope drain

A normal task that ever called `task_submit` (`t.submitted_child == true`) and did not run an explicit scope runs `task_scope_drain` inside `task_trampoline` before destroying its temp allocator. If the parent returned a non-`.None` error or any completed unobserved child failed, `task_scope_drain` sets `scope_closing = true`, cancels the entire subtree, and drains every remaining child with a non-interruptible join.

Detached tasks (`t.detached == true`) auto-reap when they complete without an active `join_waiter`: `publish_terminal_locked` unlinks the child, returns the slot to `free_head`, and records any unobserved error on the parent if the parent is not an explicit scope owner.

## Deadlock detection

When `Options.detect_deadlock` is true and a worker finds no runnable work and no earliest timer, `worker_main` calls `detect_deadlock_locked` under `rt.mutex`. A stall triggers only when every condition holds:

1. `rt.detect_deadlock` is true, `rt.stopping` is false, `rt.live > 0`, and `rt.blocked_workers == 0`.
2. Every slot `1..len(rt.tasks)-1` is `.Free`, `.Complete`, a held scope child (`.Queued` with `scope_parent_held`), or `.Parked`. No task is `.Running` or runnable `.Queued`.
3. Every `.Parked` task has `wait_state == .Parked`, zero `wait_deadline_ns`, zero `effective_deadline_locked`, and an internal `Wait_Reason` (`Channel_Send`, `Channel_Receive`, `Join`, `Select`, `Semaphore`, or `Wait_Group`).
4. No entry in `rt.timer_heap[:rt.timer_len]` still belongs to a live parked task's current `generation` and `wait_generation`.

On a confirmed stall, `detect_deadlock_locked` wakes every interruptible parked task with `.Deadlock`. Non-interruptible joins stay parked. Detection cannot observe foreign OS threads, so it defaults to `false`.

## Diagnostics and shutdown

`runtime_snapshot(runtime_id, out)` acquires `scheduler_registry_mutex` and then `rt.mutex` (the same lock order as `wait_wake` and `task_cancel`), copies `Task_Info` structs into caller storage without allocating or blocking, and returns aggregate `Runtime_Info` counters covering all slots even when `len(out)` is smaller.

`request_shutdown(runtime_id)` cancels slot `1` generation `1`, which propagates cancellation down the entire task tree. It does not kill worker threads. `wait_shutdown_until(runtime_id, deadline_ns)` is host-only (returns `.Invalid` if `tls_runtime != nil`) and polls `scheduler_runtimes[128]` every up to 1 ms until the runtime leaves the registry or the deadline passes.

The shutdown sequence in `run_with_entry` runs strictly in order:
1. Workers exit when `rt.live == 0` sets `rt.stopping = true`, then join and get destroyed.
2. `net_shutdown(rt.id)` stops the reactor, closes live sockets, and frees the socket table.
3. `pools_shutdown(rt.id)` detaches `rt.pools`, waits for `pools_users` and `refs` to hit zero, closes `io_uring` or IOCP, and joins blocking/CPU pool threads.
4. `scheduler_registry_remove(rt)` clears the runtime slot in `scheduler_runtimes`.
5. Non-Windows targets free remaining task stacks and each worker's 8-entry `stack_cache`.
