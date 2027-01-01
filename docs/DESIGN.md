# How Weave runs a task

`w.run(app)` creates a runtime and starts one root task. That task can call ordinary Odin procedures, launch children and wait for results. When a Weave operation parks it, the worker runs another task. The original call stack resumes when its operation completes.

<picture>
  <source media="(prefers-color-scheme: light)" srcset="diagram/schedule.light@2x.png">
  <img src="diagram/schedule@2x.png" width="100%" alt="A parks waiting for data. B runs on the same worker. A becomes runnable and resumes when B yields.">
</picture>

## What occupies a worker?

The scheduler keeps a bounded table of tasks. A handle identifies a runtime, slot and generation. Reusing a slot changes its generation, which prevents an old handle from consuming a newer result. A task uses a slot before it starts and until its owner collects the result.

An idle worker can take a task that has never run. Once started, a task stays on that worker so its stack and thread-local context remain valid across yields and waits. See [stack sizing](STACKS.md) for memory limits.

Scheduling is cooperative. A loop that never waits or yields can hold its worker and delay every task pinned there. Break long work into chunks and yield, or send CPU-heavy work to `w.cpu`. Use `w.blocking` for a synchronous call that may sleep.

## From a socket read to a wakeup

Weave first tries a nonblocking socket operation. If it would block, the task registers for readiness and parks. A readiness notification wakes the task so it can retry the system call. Readiness does not promise a full transfer, so check the byte count and error.

Linux uses epoll, macOS uses kqueue and Windows retries on a timer. A deadline bounds time spent waiting for readiness. See the [socket reference](API.md#sockets) for call behavior.

## Who owns the buffer?

Copies of a future refer to the same result. Only the task that launched it can consume it, and only once. If `await_until` times out, keep the inputs alive and join the child later. Use `await_until_outcome` when the child's own result can also be `.Deadline`.

Start independent reads before joining either one. Keep destination buffers and handles alive until every operation using them has finished, even when an earlier read fails. The [file recipe](RECIPES.md#file-handles-and-memory) shows this pattern.

Some file operations queue directly on the blocking pool without starting a fiber. They still use a task slot and follow the same ownership rules. A deadline cannot interrupt a callback that has started.

## When can the parent return?

When a task body returns, Weave joins any remaining children. If the body returned an error, Weave cancels them first. A scope can choose a result early and still has to wait for cleanup.

If a child borrows a local array, join it explicitly before leaving the array's scope. By the time automatic cleanup starts, that local is gone.

A host can receive results through a dispatcher. The host owns its event loop and must pump the dispatcher to run callbacks. See the [host loop example](https://github.com/hectormiguel1/weave/blob/main/examples/host_loop/README.md) for shutdown and callback draining.

## Diagnosing a stall

Use [runtime snapshots and traces](API.md#trace-and-deadlock) to see whether tasks are parked or runnable. If a task is runnable but not progressing, inspect other work on its worker. When launches return `.Capacity`, check for pending children and unconsumed results before changing [task capacity](API.md#runtime-options).
