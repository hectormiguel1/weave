# Lifecycle, ownership and limits

This page records how Weave behaves in the sources it links. It inventories existing exports and adds no support promise. The behaviour of single calls stays in the [API reference](API.md), the [filesystem guide](FILESYSTEMS.md) and the [recipes](RECIPES.md).

## API groups and dependency direction

A facade is a set of forwarding declarations to the root package. The root import and a facade reach the same declaration, which the [consumer test](https://github.com/hectormiguel1/weave/blob/main/tests/consumer/packages_test.odin) checks. [CONTRIBUTING.md](https://github.com/hectormiguel1/weave/blob/main/CONTRIBUTING.md) asks for a new public alias in the matching facade.

| Facade | Aliases | Groups |
| --- | --- | --- |
| [`tasks`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin) | 114 | Futures, launch forms, promises, shared futures, group waits, completion queues, scopes, runtime lifecycle, blocking regions, semaphores, fiber mutexes, wait groups, pool calls, diagnostics, `runtime_status`, `then_on_owned` |
| [`files`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin) | 106 | `File` handles, positional I/O, ranges, Blob, the `FS` record, providers, path mutations, `FS_Handle`, directory walks, async file calls |
| [`streams`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin) | 44 | Channels, `select`, event streams, listeners, the dispatcher, `then_on`, `then_on_owned` |
| [`net`](https://github.com/hectormiguel1/weave/blob/main/net/aliases.odin) | 34 | Sockets, DNS, async socket calls |

Start with the [API reference](API.md) when choosing a facade. The root also exposes lower-level calls.

- Advanced integration exports own or inspect runtime services. They are the pool lifecycle in `tasks`, the socket-table lifecycle and `NET_*` constants in `net`, diagnostics snapshots and traces, and the explicit `Ring` calls that only the root exports.
- These root helpers have no facade alias. [`future.odin`](https://github.com/hectormiguel1/weave/blob/main/future.odin) exports `launch`, `finish`, `owned_data`, `alloc_frame` and `frame_free`. [`pools.odin`](https://github.com/hectormiguel1/weave/blob/main/pools.odin) exports `pool_run`, `pool_run_cleanup`, `pool_submit_wait`, `pools_acquire`, `pools_release` and the `POOL_FINISHED_*` values. [`scheduler.odin`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin) exports `wait_set_deadline`, `task_join_until` and `scheduler_stack_stats`.
- [`direct_io.odin`](https://github.com/hectormiguel1/weave/blob/main/direct_io.odin) uses `#+private`. Only Weave can call its helpers, including `direct_async` and `owned_async`.
- `@(private)` keeps a declaration inside its package. For example, the scheduler shares `Task_Token` with other Weave files. Use `@(private = "file")` for file scope. The dispatcher keeps `dispatcher_post_owned` and `queue_completion` package-private.

| Layer | Imports |
| --- | --- |
| [`common`](https://github.com/hectormiguel1/weave/blob/main/common/error.odin), [`fsmodel`](https://github.com/hectormiguel1/weave/blob/main/fsmodel/fs.odin) | Nothing from Weave |
| [`memory`](https://github.com/hectormiguel1/weave/blob/main/memory/blob.odin) | `common` |
| Root `weave` | `common`, `memory`, `fsmodel` |
| `tasks`, `files`, `streams`, `net` | The root only |
| [`containerfs`](https://github.com/hectormiguel1/weave/blob/main/containerfs/container.odin) | The root |
| [`archivefs`](https://github.com/hectormiguel1/weave/blob/main/archivefs/archive.odin) | The root and `containerfs` |

The root depends on the three data packages. Facades import the root.

## Operation lifecycle

One task holds one slot of the task table for its whole life. [`scheduler.odin`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin) keeps a slot in `Free`, `Queued`, `Running`, `Parked` or `Complete`, and a wait moves through `Registering`, `Parked` and `Woken`. `Runtime.mutex` serializes every change to slots, queues, timers and cancellation flags.

| Step | Lock held | What changes | Outcome of a race |
| --- | --- | --- | --- |
| Admit in `task_submit` | `Runtime.mutex` | A free slot becomes `Queued` and a child of the caller. It inherits the caller's effective deadline. | A cancelled or expired parent, a nil entry or a full table refuses before a slot is taken. A scope refusal returns the slot. |
| Hold for a scope | `Runtime.mutex` | Under `max_concurrency` an admitted child keeps its slot until [`scope_promote_held_locked`](https://github.com/hectormiguel1/weave/blob/main/scope_engine.odin) grants a permit and queues it. | A held child cancelled before dispatch ends `.Cancelled` without running and counts as skipped. |
| Submit a direct job | `Runtime.mutex`, then the pool lock | A pool worker runs the body with no fiber. The slot is `Parked` on `Pool_Job` and is not interruptible. | A full or closed pool leaves the child on the ordinary queue. |
| Dispatch | `Runtime.mutex`, released before the switch | A fresh task gets a stack and an owner worker. | An expired or cancelled fresh task publishes its error without running. A resumed task always runs so its defers execute. |
| Register a wait | `Runtime.mutex` | The wait generation increments and the timer is armed. | An interruptible wait on a cancelled task returns `.Cancelled` at once. |
| Park | None around the fiber switch | The slot is `Parked`. `Pool_Job` and `File_IO` make an idle worker spin before it sleeps. | A wake that lands during registration is consumed without a second queue push. |
| Run a pool job | Pool lock only to dequeue | An expired queued job is skipped. A started job runs to completion and publishes `finished` first. | The caller waits for `finished`, so a cancelled or timed-out waiter keeps its argument alive until the job stops. |
| Wake | Channel, wait-group or registry lock, then `Runtime.mutex` | A wake for the current wait generation in `Registering` or `Parked` clears the timer and queues the task. | A stale wake returns false and changes nothing. |
| Publish terminal | `Runtime.mutex`, released for stack free and detached cleanup | The result is stored, `live` drops, the scope permit returns and the policy decides. | It happens once per task, from the worker, the direct worker or `task_submit` for a ready result. A detached child with no join waiter is freed here. |
| Consume | `Runtime.mutex`, cleanup outside | The owner validates, joins, marks the result observed and frees the slot in one section. The value leaves the frame first. | A cancelled caller still consumes through `await`. A second consume gets `.Invalid_Future`. |
| Abandon | `Runtime.mutex`, cleanup outside | On return, `task_scope_drain` joins each remaining child. A body error or unobserved child error triggers subtree cancellation. | A child waiting on an unresolved promise can delay a successful drain. Resolve or cancel it before leaving scope. |
| Cancel | `Runtime.mutex`, registry first from another runtime | The sticky flag reaches the whole subtree. | An interruptible wait wakes with `.Cancelled`. Cancellation does not interrupt `await`, a running pool job or a blocking region. `pool_submit_wait` drains the job before checking the waiter’s cancellation flag, so it can report `.Cancelled` after the body finishes. |

| Outer lock | Inner lock | Where |
| --- | --- | --- |
| `scheduler_registry_mutex` | `Runtime.mutex` | `promise_resolve`, `runtime_snapshot`, and `wait_wake` or `task_cancel` from another runtime |
| Channel or wait-group lock | `Runtime.mutex` | A peer completes a waiter through `wait_wake` |
| Channel lock | `Dispatcher.mutex` | `stream_signal` and listener registration in [`stream.odin`](https://github.com/hectormiguel1/weave/blob/main/stream.odin) |
| `Runtime.mutex` | Pool lock | `direct_submit_locked` enqueues a direct job |
| Container tree `writer` | Container tree `mu` | Edits and `visit_tree` in [`tree.odin`](https://github.com/hectormiguel1/weave/blob/main/containerfs/tree.odin) |

The [dispatcher](https://github.com/hectormiguel1/weave/blob/main/dispatcher.odin) releases its mutex before calling delivery and discard handlers. The scheduler drops `Runtime.mutex` around child cleanup in `drain_children_locked`. Pool shutdown removes the pool set from its registry and waits for borrowers to leave.

Shutdown is a cancel of the root token in [`shutdown.odin`](https://github.com/hectormiguel1/weave/blob/main/shutdown.odin). `run` returns after `live` reaches zero and the workers are joined. Before the runtime leaves the registry it shuts down pools and the socket table, and `wait_shutdown_until` returns once that removal happened.

## Ownership matrix

Arguments are shallow copies. A pointer, slice or string passed to a child stays borrowed until the child is joined or its callback has run. Frames come from `runtime.heap_allocator()` in [`future.odin`](https://github.com/hectormiguel1/weave/blob/main/future.odin), and [`direct_io.odin`](https://github.com/hectormiguel1/weave/blob/main/direct_io.odin) adds the retire and unclaimed-result cleanup.

| Constructor | Input | Allocator | Refused before start | Result when consumed or abandoned | Side effects |
| --- | --- | --- | --- | --- | --- |
| `async`, `spawn` | Copy of the procedure and its argument | Heap frame | The frame is freed and `await` or `spawn` returns the admission error | The consumer owns a `[]byte`, `[]Dir_Entry`, `TCP_Socket` or `Blob` result. Other values are shallow copies. The drain frees an abandoned frame without releasing its result | A body that started keeps what it did |
| `async_read_file`, `async_read_file_at`, `async_read_files_at`, `async_*` path changes | Paths, buffers and provider state stay borrowed | Heap frame and heap bytes for `async_read_file` | A refused launch runs the frame cleanup | An abandoned frame frees unclaimed bytes, releases a listing or closes nothing else | A started OS call or provider callback cannot be interrupted. A started change can take effect with `.Cancelled` or `.Deadline` |
| `load_blob`, `async_load`, `load_many` | Path and `FS` stay borrowed | Heap Blob record over a provider lease or a heap copy of the whole file | `blob_adopt` releases the lease when its own allocation fails. `load_blob` returns no Blob with an error | A Blob is a reference count over one immutable lease. `blob_retain` and `blob_slice` add a reference and the last `blob_release` runs the lease release | Read only. The release callback must be thread safe and must not block |
| Handle `async_read_at`, `async_write_at`, `async_dial_tcp`, `async_accept` | `async_read_at` and `async_write_at` borrow the `File` and acquire it inside the child. Keep it open until the child joins. Closing early can cause `.Closed` or `.Busy`. `async_dial_tcp` and `async_accept` retain an unclaimed result socket in the frame | Heap frame | Cleanup runs on a failed frame allocation and on a refused launch | Consumed, abandoned or refused, cleanup runs once. An unclaimed socket is closed, and a successful dial or accept transfers it | A started transfer completes |
| `deferred`, `ready_future` | Value and error are copied into the promise frame | Heap frame | A refused launch frees the frame only. A refused `promise_resolve` leaves the value with the producer | Cleanup releases a `Blob` result and nothing else | Resolved at most once. `.Closed` after completion, cancellation or an earlier resolve. Nobody may mutate a published result |
| `then`, `shared` | The transform borrows a successful input for the call | Heap continuation frame and share record | A refused transform launch removes the share and leaves the producer and its data alone | `shared_await` copies the value and retains a `Blob` for each awaiter. The last released reference runs the producer cleanup | The transform runs only on success |
| `then_on` | Captured pointers stay valid until delivery or discard | Dispatcher allocator | Refusal before `await` leaves the future and capture with the caller | The attached thread delivers a queued result during a pump. Failed publication or discard frees the wrapper alone. | One slot reserved during the wait |
| `then_on_owned` | Same capture rule | Dispatcher allocator | Same as `then_on` | Exactly one callback takes the result and capture. The pump delivers, the closing thread discards queued work, and the producer discards on publication failure. | Callbacks run outside the queue lock |
| `dispatcher_post` | `data` stays with the caller | Item array from `context.allocator` at init | `.Capacity` queues nothing | The callback runs once inside a pump on the attached thread, or never | The private `dispatcher_post_owned` adds a cleanup that `dispatcher_close(&d, discard_pending = true)` runs once per dropped item, outside the lock |
| `completion_queue`, `completion_submit` | A future handle | Heap state and ring | A failed submit leaves the future with the caller | `next` and `try_next` consume one result. `destroy` detaches pending futures, which the owner keeps | One ring slot per submitted future until it is taken |
| `blocking`, `cpu` | Argument in a call record of at most 512 bytes on the caller's stack, larger records use `context.allocator` | Caller or `context.allocator` | A cancelled or expired caller, a full queue or a closed pool refuses before enqueue | The waiter parks without interruption and the record lives until the job stops | `ran` from the `_outcome` forms is the only proof the body ran |

Use `ran` from the pool `_outcome` calls to check whether the body ran. `Transfer.n` counts bytes transferred. Future status reports readiness, and `completed` from `await_until_outcome` reports whether the caller consumed a terminal result. A queued job or fresh task can expire before it starts and still return `.Deadline`. Check the operation’s own result before retrying a mutation.

## Limits by unit

| Unit | Limit | Default | Refusal |
| --- | --- | --- | --- |
| Task slots | `max_tasks`. One per task, including a scope body, a held child and a `Complete` result not yet consumed. Slot 0 is reserved | 4096 | `.Capacity` |
| Workers | `workers` plus `spare_workers`, at most 64 in total | The smaller of the CPU count and 8, no spare | `.Invalid` from `run`, `.Capacity` from `enter_blocking` |
| Stack bytes | One fixed stack per task. Below 64 KiB selects the default | 256 KiB | `.Out_Of_Memory` as the task result at first dispatch |
| Scope permits | `max_concurrency` bounds children that have started, not children admitted | Open | None. The child is held |
| Pool jobs | `pool_capacity` per pool, with 2 threads per pool | 64 | `.Capacity` |
| Sockets | `max_sockets` | 4096, at most 1,048,576 | `.Capacity`, or `.Invalid` from `run` |
| Runtimes | 128 schedulers and 32 pool sets at once | Fixed | `.Capacity` from `run` |
| Dispatcher items | `capacity`, with reserved slots counted | Caller sets it | `.Capacity` |
| Channel and stream events | `capacity` elements. Zero pairs each send with a waiting receiver | Caller sets it | `.Busy` from the try forms |
| Completion results | `capacity`, one slot reserved per submitted future | Caller sets it | `.Capacity` |
| io_uring entries | 32 at most, a power of two, in [`uring.odin`](https://github.com/hectormiguel1/weave/blob/main/uring.odin) | 32 | `.Invalid` |
| Trace records | 256, with the oldest overwritten in [`diagnostics_trace.odin`](https://github.com/hectormiguel1/weave/blob/main/diagnostics_trace.odin) | Off | None |
| Process output | `output_limit` for stdout and stderr combined in [`process.odin`](https://github.com/hectormiguel1/weave/blob/main/process.odin) | 8 MiB | `.Capacity`, partial output freed |
| Decoded members | `cache_bytes` per mount, an optional shared budget and a ratio of at most 1032 in [`compression.odin`](https://github.com/hectormiguel1/weave/blob/main/containerfs/compression.odin) | 256 MiB | `.Capacity` or `.Invalid` at mount |
| Archive import | Decoded payload, entries and ratio in [`archivefs.Options`](https://github.com/hectormiguel1/weave/blob/main/archivefs/archive.odin) | 256 MiB, 65,536 entries, 1032 | `.Capacity`, `.Invalid` or `.Unsupported` |

Whole-file reads have no byte cap. `read_file`, `async_read_file`, `load_blob` and `copy_file` hold the entire file, and a native read grows its buffer by doubling. `runtime_status()` in [`status.odin`](https://github.com/hectormiguel1/weave/blob/main/status.odin) returns the task, worker and pool counts of the calling runtime.

## Filesystem provider semantics

A zero `FS` selects native I/O in [`fs.odin`](https://github.com/hectormiguel1/weave/blob/main/fs.odin). Any set field makes a custom `FS` that never falls back to disk. Callbacks run on blocking workers with the worker's default context and must not use the task context or call task APIs.

| Provider | Whole-file read | Bounded read | Handle identity | Changes |
| --- | --- | --- | --- | --- |
| Native | Pool read, or io_uring when enabled | `read_file_at` opens and reads per request. One operation in flight per `File`, a second returns `.Busy` | The descriptor. An `FS_Handle` from [`fs_handles.odin`](https://github.com/hectormiguel1/weave/blob/main/fs_handles.odin) closes only when nothing uses it | All operations. A whole-file write can leave a partial file |
| Callback `FS` | Needs `load` | Needs `read_at`, else `.Unsupported` | Needs `ops.open` | Needs `ops.change`. A missing callback returns `.Unsupported` |
| Typed provider from [`provider_fs`](https://github.com/hectormiguel1/weave/blob/main/fs_provider.odin) | Same record built from provider fields | Same | Same | Same. A field left nil is `.Unsupported` |
| Mounted [`Container`](https://github.com/hectormiguel1/weave/blob/main/containerfs/container.odin) | Copies the entry. A compressed member decodes in full on first use | `read_at` copies from a borrowed view | Read mode leases one version. Write modes follow the path and see the current version | Copy on write in memory, one writer per mount, lost at unmount |
| [`Catalog`](https://github.com/hectormiguel1/weave/blob/main/containerfs/catalog.odin) | Copies through the layer search | Same | Read only | `.Unsupported` |
| [`archivefs`](https://github.com/hectormiguel1/weave/blob/main/archivefs/archive.odin) | `mount` expands the archive into an editable tree on a worker | Through its container | Through its container | `save` encodes the tree in memory under the writer lock and replaces the destination with no atomic guarantee |

Bounded reads copy at most `len(dst)` bytes and return `Transfer`. `n` counts the bytes completed before `err`, and a short read reports `.EOF`. [`read_files_at`](https://github.com/hectormiguel1/weave/blob/main/fs_batch.odin) processes requests in order and writes only the completed prefix. A custom batch runs in one pool trip and sees cancel or deadline between callbacks. A compressed member may still require a full decode.

`read_file` returns memory from `context.allocator` and `async_read_file` from the heap. `copy_file` in [`fs_paths.odin`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin) reads the whole source before it replaces the destination. `cf.unmount` returns `.Busy` while a read, view or child mount is in flight and changes nothing. A container is one-shot, and every call through its `FS` returns `.Closed` after unmount.
