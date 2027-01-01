# Host loop

Run [this example](main.odin) to send jobs to a background runtime and handle their results on the UI thread. The callbacks can arrive in any order.

```sh
odin run tools/weave-tool -- nasm -- odin run examples/host_loop
```

Run the command from the repository root. Omit the NASM wrapper outside Linux amd64.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../../docs/diagram/host-loop@2x.png">
  <source media="(prefers-color-scheme: light)" srcset="../../docs/diagram/host-loop.light@2x.png">
  <img src="../../docs/diagram/host-loop@2x.png" width="100%" alt="The UI submits work through a channel. A Weave task posts the result to a dispatcher. The UI pumps the dispatcher and runs the callback.">
</picture>

## When a queue fills up

The [host](host/host.odin) pumps the dispatcher before submitting each job. If `chan_try_send` returns `.Busy`, keep the job and try again on the next pass. Waiting for space on the UI thread would stop it from processing results.

Each job calls `w.then_on(future, &s.dispatcher, job, on_complete)`. The callback gets the job ID and session from the captured job. The worker returns the value and its thread ID. If the dispatcher is full, the job gets `.Capacity` and still owns the future. It can retry as the UI pumps callbacks. In a windowed app, update the model in that callback and request a repaint.

## Closing the window

Close the request channel after the last submission. Keep pumping until every submitted job has delivered its callback or failed. If the deadline expires, the host signals the jobs to stop and pumps for a grace period. When the grace period ends, the host stops pumping. Jobs whose callbacks are still queued can appear in `report.unaccounted`. Joining the runner can take longer if a job ignores cancellation.

Join the runner before destroying the dispatcher, channel or session. The report counts failed, unsubmitted and unaccounted jobs. Release it with `host.destroy_report` even on error.
