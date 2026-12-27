# Changelog

## Unreleased

This is the initial public source tree. There are no tagged releases yet.

### Runtime

- Run ordinary Odin procedures as stackful tasks. Collect typed futures, wait for a group or consume completions as they arrive.
- Control child failures with six scope policies. Limit concurrency, inherit deadlines and drain children on exit.
- Pass messages through bounded channels, select across operations, or deliver results to a host thread with a dispatcher.
- Inspect parked tasks and trace scheduler events. Hosts can request shutdown and wait for a runtime to retire.

### I/O

- Read files, resolve names, exchange TCP and UDP data, and capture subprocess output. Use blocking and CPU pools for synchronous callbacks.
- Supply filesystem procedures through `FS`. Read and edit nested containers, borrow mapped views, work with compressed members, and import or write TAR and ZIP archives.
- Opt into io_uring for Linux positional file operations or IOCP for compatible Windows disk handles.

### Compatibility

Linux amd64 is the native test platform. Linux arm64 has QEMU coverage. Windows amd64 has Wine coverage, and both macOS targets have cross-build checks. See [platform support](README.md#platform-support) and [known limits](docs/API.md#open-items).
