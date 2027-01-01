# Weave

Weave is a cooperative task runtime for Odin. Launch a task with `async`, wait for its typed result with `->await()`, and keep the worker thread running other tasks while sockets, timers, channels, or pool jobs wait.

<figure class="weave-diagram">
  <img class="diagram-dark" src="diagram/schedule.svg" alt="Task A parks waiting for a socket read while task B runs on the same worker.">
  <img class="diagram-light" src="diagram/schedule.light.svg" alt="Task A parks waiting for a socket read while task B runs on the same worker.">
  <figcaption>Task A parks on a socket read while task B runs on the same worker; when B yields, A resumes on its original stack.</figcaption>
</figure>

## Architecture

A single `w.run(app)` call starts one runtime with a bounded task table, a pool of worker OS threads, a blocking pool, a CPU pool, and a platform I/O backend.

<figure class="weave-diagram">
  <img class="diagram-dark" src="diagram/architecture.svg" alt="Weave runtime architecture showing host loop, runtime task table, timer heap, worker queues, fiber switching, worker pools, and platform socket reactors.">
  <img class="diagram-light" src="diagram/architecture.light.svg" alt="Weave runtime architecture showing host loop, runtime task table, timer heap, worker queues, fiber switching, worker pools, and platform socket reactors.">
  <figcaption>Host threads exchange work through channels and dispatchers; the runtime owns task slots, timers, workers, fibers, pools, and socket reactors.</figcaption>
</figure>

Every task occupies one slot from submission until its owner consumes the result or the runtime auto-reaps a detached child. Generation counters prevent stale handles from matching reused slots. Once a worker runs a task for the first time, that task stays pinned to the worker so its stack and thread-local context remain valid across suspensions.

## Quick start

Use the pinned Odin compiler from `odin-version.txt` (`dev-2026-12-nightly:709b1cf`). On Linux amd64, install NASM.

```sh
git clone https://github.com/hectormiguel1/weave.git
cd weave
odin run examples/hello
```

Run verification through the pure Odin CLI.

```sh
odin run tools/weave-tool -- check
odin run tools/weave-tool -- stress
```

Regenerate API reference pages from source with `tools/docgen`.

```sh
odin run tools/docgen -- --out docs/reference
odin run tools/docgen -- --out docs/reference --check
```

## Where to go next

- Start with [Runtime overview](DESIGN.md) and [Recipes](RECIPES.md) to write tasks, scopes, channels, and file reads.
- Read [Task lifecycle](lifecycle.md) and [Host event loop](host-loop.md) before embedding Weave inside a windowed application.
- Read [Scheduler and scopes](internals/scheduler.md), [Fibers and ABI](internals/fibers-and-abi.md), [I/O, pools, and dispatchers](internals/io-and-pools.md), and [Tooling and CI](internals/tooling-and-ci.md) for source-verified implementation details.
- Browse the auto-generated [Package index](reference/index.md) for exact signatures across `weave`, `tasks`, `streams`, `files`, `net`, `memory`, `fsmodel`, `containerfs`, and `archivefs`.
- Check [Linux arm64](ARM64.md), [macOS](DARWIN.md), [Windows amd64](WINDOWS.md), and [Windows cross-compilation](WINDOWS_TOOLCHAIN.md) for target requirements.

## Packages

| Package | Role |
| --- | --- |
| [`weave`](reference/weave.md) | Root runtime, scheduler, scopes, channels, streams, files, and networking |
| [`tasks`](reference/tasks.md) | Re-export package for tasks, futures, promises, scopes, and groups |
| [`streams`](reference/streams.md) | Re-export package for channels, select, streams, and dispatchers |
| [`files`](reference/files.md) | Re-export package for async file I/O, providers, and batch reads |
| [`net`](reference/net.md) | Re-export package for TCP, UDP, DNS, and socket transfers |
| [`memory`](reference/memory.md) | Reference-counted byte leases and buffer pools without a runtime |
| [`fsmodel`](reference/fsmodel.md) | Filesystem entry metadata, open flags, and mutation request types |
| [`containerfs`](reference/containerfs.md) | Hierarchical container filesystem with catalog, compression, and views |
| [`archivefs`](reference/archivefs.md) | Read-only archive filesystem with nested mounting |
