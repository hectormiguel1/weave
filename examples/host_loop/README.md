# host_loop: a UI-thread host driving a Weave runtime

This example shows the intended pattern for a UI or event-loop thread that hands
work to Weave and receives results back on the same thread. It does no network I/O.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../../docs/diagram/host-loop@2x.png">
  <source media="(prefers-color-scheme: light)" srcset="../../docs/diagram/host-loop.light@2x.png">
  <img src="../../docs/diagram/host-loop@2x.png" width="100%" alt="The UI submits work through a channel. A Weave task posts the result to a dispatcher. The UI pumps the dispatcher and runs the callback.">
</picture>

The runner receives each request and spawns a job task. After the last request, the UI closes the channel. It continues pumping completions until every job settles, then joins the runner.

## Rules this host follows

- **Pumping:** `dispatcher_pump` runs only on the UI thread, from the host loop.
  It never runs inside a callback or a Weave task.
- **Futures:** the UI thread never calls `await`, `cancel` or any other future
  operation. Each job's `async` future is consumed by its own task through `then_on`.
- **Callbacks:** every completion callback runs on the UI thread, inside
  `dispatcher_pump`. The report counts callbacks that ran elsewhere; that count
  must be zero.
- **Backpressure:** `chan_try_send` never blocks the UI thread. `.Busy` means the
  channel is full, so the host waits briefly (no more than 1 ms) and retries.
  `then_on` returning `.Capacity` means the dispatcher is full; the job sleeps
  and retries. Neither path loses a request. `then_on` returns `.Capacity`
  before it consumes the future, so the job can still join it.
- **Shutdown:** after the last request is accepted, the UI thread closes the
  channel. The root task drains it and returns, and `w.run` waits for every job.
  If the host deadline passes, it stops accepting new requests, sets an abort
  flag that job bodies check, keeps pumping until every accepted job settles,
  and then joins the runner. Nothing pumps after the join, so teardown is
  `dispatcher_close(discard)` followed by `dispatcher_destroy`.
- **Memory:** the session, dispatcher, channel and outcome table live on the
  heap, because the UI thread and runner thread share them. Requests are passed
  by value (`Job{id, session}`), never as pointers to the UI thread's stack.
  `w.run_with_data` passes the session to the root task.
- **Errors:** every error from `chan_try_send`, `then_on`, `spawn`, `async` and
  `w.run` lands in the report, and the report is checked by `host.verify`. A job
  whose launch fails is recorded as failed and never reaches the callback with a
  zero value.

## Files

- `host/host.odin`: the reusable host (`package host`): `run`, `Config`, `Report`,
  `destroy_report`, `verify`.
- `main.odin`: a standalone demo with three sessions. It prints thread ids,
  per-job completions from the UI thread, and the invariant check.
- `../../tests/host_loop/host_loop_test.odin`: tests for exactly-once delivery
  and overlap, Busy backpressure, repeated startup and teardown, bounded deadline
  shutdown, rejected configs, and concurrent hosts.

## Running

Run from the repository root with the pinned compiler on `PATH`. Linux amd64 also needs NASM.

```sh
odin check examples/host_loop
odin run examples/host_loop                    # demo output
odin build examples/host_loop -o:speed -out:host_loop
odin test tests/host_loop -define:ODIN_TEST_THREADS=16
```

## Limits

- The host returns `.Deadline` when the deadline passes. Joining the runner waits
  for job bodies, so a job body that ignores the abort flag delays shutdown by
  its own duration. Work that can block must check `abort` or use a bounded wait.
- Completion order across jobs is not deterministic. The demo prints completions
  as they arrive; the report and tests check counts and values instead.
- `main.odin` prints from the observer on the UI thread. In a real UI, the
  observer is where the state update goes.
