# Host loop

The UI thread sends jobs to a Weave runtime on a background thread. Results return through a dispatcher, so the UI can update its model on the same thread that handles input.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../../docs/diagram/host-loop@2x.png">
  <source media="(prefers-color-scheme: light)" srcset="../../docs/diagram/host-loop.light@2x.png">
  <img src="../../docs/diagram/host-loop@2x.png" width="100%" alt="The UI submits work through a channel. A Weave task posts the result to a dispatcher. The UI pumps the dispatcher and runs the callback.">
</picture>

## How the loop works

1. The UI thread pumps the dispatcher, then tries to send a job. When the channel is full, `chan_try_send` returns `.Busy`. The host keeps the job and retries on the next iteration. If the loop makes no progress, it waits up to 1 ms for a wakeup.
2. The runner passes the session to its root task through `w.run_with_data`. Each job owns its future. It calls `then_on` to deliver the result. A full dispatcher returns `.Capacity` without consuming the future, so the job can retry.
3. The UI thread closes the channel after the last submission. It keeps pumping until every submitted job has either delivered its callback or failed. `host.verify` checks for incorrect values, duplicate callbacks and work on the wrong thread.

## Shutdown and ownership

At the deadline the host stops submitting jobs, closes the channel and signals the running jobs to stop. It pumps for at most the configured grace period, then joins the runner. The join can exceed the deadline if a job ignores the stop signal. The report distinguishes failed, unsubmitted and unaccounted jobs.

The session and outcome table live on the heap. Each request copies a job ID and a pointer to the session. The host joins the runner before destroying the dispatcher and channel. Release the report with `host.destroy_report`, including on error.

## Files

- `host/host.odin` contains the reusable host, including `run`, `Config`, `Report`,
  `destroy_report`, `verify`.
- `main.odin` runs a standalone demo with three sessions. It prints thread ids,
  per-job completions from the UI thread, and the invariant check.

## Running

Run from the repository root with the pinned compiler on `PATH`. The commands below use the Linux amd64 NASM wrapper. Omit the wrapper on other platforms.

```sh
scripts/with-nasm.sh odin check examples/host_loop
scripts/with-nasm.sh odin run examples/host_loop                    # demo output
scripts/with-nasm.sh odin build examples/host_loop -o:speed -out:host_loop
scripts/with-nasm.sh odin test tests/host_loop -define:ODIN_TEST_THREADS=16
```

## Output

- Completion order across jobs is not deterministic. The demo prints completions
  as they arrive.
- `main.odin` prints from the observer on the UI thread. In a real UI, the
  observer is where the state update goes.
