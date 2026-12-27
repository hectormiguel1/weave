# How Weave runs a task

A call to `w.run(app)` creates a runtime and starts one root task. That task can launch children, wait for results and call ordinary Odin procedures several stack frames deep. When a Weave operation parks the task, its worker can run another task. When the operation completes, execution continues inside the original call.

<picture>
  <source media="(prefers-color-scheme: light)" srcset="diagram/schedule.light@2x.png">
  <img src="diagram/schedule@2x.png" width="100%" alt="A parks waiting for data. B runs on the same worker. A becomes runnable and resumes when B yields.">
</picture>

## What occupies a worker?

The [scheduler](../scheduler.odin) keeps a bounded table of tasks. A handle identifies a runtime, a slot and a generation. Reusing a slot changes its generation, so an old handle cannot consume a new result. A child can occupy a slot before it has started, or after it has finished but before the owner collects its result.

A worker can steal a task that has never run. Once a fiber starts, it stays on that worker. This keeps its stack and thread-local context on the same thread across calls to `yield`, channel waits and socket reads. See [stack sizing](STACKS.md) for the memory cost on Linux amd64.

Scheduling is cooperative. A loop that never yields can delay every other fiber pinned to its worker. Check cancellation and yield between chunks, or send a long computation to `w.cpu`. Use `w.blocking` for a synchronous library call that might sleep. The [two pools](../pools.odin) have separate worker limits.

## From a socket read to a wakeup

1. A task tries a nonblocking read. If bytes are available, it can return immediately.
2. If the socket would block, the task registers a wait. Each wait has its own generation, so a late notification from an earlier operation cannot satisfy a later one.
3. If readiness arrives during registration, the scheduler records the result. The task sees that result before parking. Otherwise it switches back to the scheduler and frees the worker to run other work.
4. A wakeup schedules a parked fiber on its worker. Readiness means the task can retry the system call. The call itself determines how many bytes it received.

[Linux](../net.odin) uses edge-triggered epoll and checks a readiness sequence around registration. [macOS](../net_reactor_darwin.odin) uses one-shot kqueue filters. [Windows](WINDOWS.md#sockets) uses timed retries. A deadline bounds the wait for readiness. A read can still make partial progress, so inspect the byte count alongside the error.

## Who owns the buffer?

A future represents a result and a single right to consume it. Copying a [future](../future.odin) copies the handle. It does not make an independent result. If a timed wait expires, use `await_until_outcome` to tell whether the operation finished or still owns its inputs.

For example, the [two-read example](../examples/read_pair/main.odin) launches both reads before joining either. It joins the second read even when the first fails. For a caller-supplied destination, the same ordering protects the buffer from reuse while a worker or the OS may still be writing to it.

Some [file operations](../direct_io.odin) can queue directly on the blocking pool without starting a fiber. They still consume a task slot and follow the same ownership rules. A deadline cannot interrupt an arbitrary running callback. See [file handles and memory](RECIPES.md#file-handles-and-memory) for leases, handle closure and batch reads.

## When can the parent return?

An [explicit scope](../scope_engine.odin) can decide its outcome before every child finishes. For example, `.First_Success` cancels the remaining children after a winner appears. The scope still waits for those children to finish cleanup before returning its report.

Every task also drains outstanding children after its body returns. Local variables in that body may already be out of scope by then. **Join users of a local buffer before leaving the block that owns it.** The [scope reference](API.md#scope-lifetime) covers cancellation, error handling and concurrency limits.

A host thread can receive results through a [dispatcher](../dispatcher.odin). The host owns the event loop and must pump it to deliver callbacks. The [host loop example](../examples/host_loop/README.md) shows when to stop accepting work and how to drain callbacks during shutdown.

## Diagnosing a stall

Use [runtime snapshots and traces](API.md#trace-and-deadlock) to distinguish a task waiting for I/O from one waiting to join a child. If a task is runnable but makes no progress, check what else runs on its owner worker. If launches return `.Capacity`, check pending children and unconsumed results before raising [runtime limits](API.md#runtime-limits).
