# Changelog

## Unreleased

- Import [tasks, streams, files, networking or memory](README.md#choosing-an-import) separately. Existing `weave` imports continue to work.

### Tasks

- Tasks run ordinary Odin procedures on their own stacks. Collect results through typed futures or a completion queue.
- Tasks and pool jobs inherit the caller's [logger](docs/API.md#logging) when the runtime starts.
- Control child failures with six scope policies. Limit concurrency, inherit deadlines and drain children on exit.
- Pass messages through bounded channels, select across operations, or deliver results to a host thread with a dispatcher.
- Pass a typed capture to `then`, `then_on` or `listen`, or bind it with `capture` on a future.
- Share a typed event stream across producers and consumers. Read batches, process events in a cooperative task or deliver them on a host thread.
- Inspect parked tasks and trace scheduler events. Hosts can request shutdown and wait for a runtime to retire.

### I/O

- Read files, resolve names, exchange TCP and UDP data, and capture subprocess output. Use blocking and CPU pools for synchronous callbacks.
- Supply filesystem procedures through `FS`. Read and edit nested containers, borrow mapped views, work with compressed members, and import or write TAR and ZIP archives.
- Opt into io_uring for Linux positional file operations or IOCP for compatible Windows disk handles.
