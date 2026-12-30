# Changelog

## 0.1.0 · 2026-12-30

Import [the packages you need](README.md#choosing-an-import) or keep using the root `weave` package.

### Tasks

- Tasks run ordinary Odin procedures on their own stacks. Collect results through typed futures or a completion queue.
- Tasks and pool jobs inherit the caller's [logger](docs/API.md#logging) when the runtime starts.
- Control child failures with six scope policies. Limit concurrency, inherit deadlines and drain children on exit.
- Pass messages through bounded channels, select across operations, or deliver results to a host thread with a dispatcher.
- Pass a typed capture to `then`, `then_on` or `listen`, or bind it with `capture` on a future.
- Use [`then_on_owned`](docs/API.md#dispatcher-lifetime-and-backpressure) to handle delivery or discard of a resource-owning result on a host dispatcher.
- Share a typed event stream across producers and consumers. Read batches, process events in a cooperative task or deliver them on a host thread.
- Inspect worker activity, task capacity, waits and I/O backend state with `runtime_status()`. Trace scheduler events and request shutdown from a host thread.

### I/O

- Read files, resolve names, exchange TCP and UDP data, and capture subprocess output. Use blocking and CPU pools for synchronous callbacks.
- Supply filesystem procedures through `FS`. Read and edit nested containers, borrow mapped views, work with compressed members, and import or write TAR and ZIP archives.
- Opt into io_uring for Linux positional file operations or IOCP for compatible Windows disk handles.
