# Windows amd64

Use the [pinned Odin compiler](https://github.com/hectormiguel1/weave/blob/main/odin-version.txt) from its SDK directory. From the repository root in PowerShell, build and run the [service example](https://github.com/hectormiguel1/weave/blob/main/examples/service/main.odin).

```powershell
$env:WEAVE_ODIN = (Get-Command odin.exe).Source
New-Item -ItemType Directory -Force build | Out-Null
& $env:WEAVE_ODIN build examples\service -out:build\service.exe
.\build\service.exe
```

The example reads `README.md` from the working directory. To run the full Windows checks, use `odin run tools/weave-tool -- check-windows`. For a Linux build machine, see [cross-compiling for Windows](WINDOWS_TOOLCHAIN.md).

## Scheduler and fibers

A task resumes on the worker that first ran it. Windows chooses which CPU runs that worker. Each Win32 fiber reserves `Options.stack_size` bytes. Values below 64 KiB select the 256 KiB default. Windows manages the guard pages.

## Sockets

A Winsock call that would block parks the task for a 2 ms retry. Under load, it can take longer to resume. This polling also wakes idle connections. Each socket allows one waiting reader and one waiting writer. A second waiter in the same direction gets `.Busy`.

## Files and DNS

File I/O and DNS lookups normally run on the blocking pool. Set `Options.enable_iocp = true` to use a completion port for disk handles opened through the native `fs->open`. Cancellation waits for the pending operation to complete. The separate `open_file` API rejects `.Non_Blocking` on Windows. See [file recipes](RECIPES.md).

## Pipes and processes

`pipe_read` waits 1 ms between checks on an empty pipe. `process_run` launches a program directly with stdin connected to `NUL` and captures stdout and stderr. Cancellation and deadlines terminate the direct child. Descendants can keep running, and their later output may be lost.
