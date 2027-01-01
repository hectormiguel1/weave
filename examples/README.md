# Weave examples

[Quick start](../README.md#quick-start) · [API reference](../docs/API.md) · [Platform support](../README.md#platform-support)

Run `odin run examples/hello` from the repository root with the [pinned compiler](../odin-version.txt). Substitute any example directory below. Linux amd64 needs NASM. If you use the copy under `.tools/`, run `odin run tools/weave-tool -- nasm -- odin run examples/hello`.

## Tasks and cancellation

| Example | What to try |
| --- | --- |
| [hello](hello/main.odin) | Launch a child and print its result, `42`. |
| [parallel](parallel/main.odin) | Launch two children before awaiting either. Repeat with one and four workers. |
| [futures](futures/main.odin) | Poll, retry a wait, chain a result and post to a dispatcher. |
| [fan_in](fan_in/main.odin) | Identify one completed task, then collect a new batch in input order. |
| [scopes](scopes/main.odin) | Compare the same failure under `.Wait_All` and `.Supervisor`. |
| [events](events/main.odin) | Compute progress in a listener task and update a model on the host thread. |
| [pipeline](pipeline/main.odin) | Pass owned strings through bounded channels. A deliberate stall returns `.Deadline`. |
| [diagnostics](diagnostics/main.odin) | Inspect a parked receiver and its trace. The second run deliberately triggers `.Deadlock`. |

## Files and streams

| Example | What to try |
| --- | --- |
| [read_pair](read_pair/main.odin) | Read the compiler pin and license with a common deadline. Run from the repository root. |
| [service](service/main.odin) | Echo a loopback message, run a timer, read the README and cancel a stalled read. |
| [process](process/main.odin) | Capture the output of a child command and check its exit status. |
| [virtual_files](virtual_files/main.odin) | Switch among disk, packed data and a custom provider. Check range reads and provider errors. |
| [nested_pack](nested_pack/main.odin) | Await a mount, open a child container and use a borrowed pointer across a joined task. |
| [compressed_pack](compressed_pack/main.odin) | Decode nested members, borrow a view and queue requests in a ring. |

## Host applications

Start with [ui_queue](ui_queue/main.odin) for a single completion. The [host loop](host_loop/README.md) shows how to handle a full queue and shut down while jobs are still running.

## Linux load tests

Build [bench](bench/README.md) with `-o:speed` to measure yields, joins, parked tasks, timer latency and runtime restarts. [idle_clients](idle_clients/main.odin) starts paired loopback connections. Begin with a small count. Each pair uses two descriptors, and the runtime needs additional descriptors for the listener and reactor.

```sh
odin run examples/idle_clients -o:speed -- 100
```
