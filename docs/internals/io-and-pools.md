# I/O, pools, and dispatchers

This reference covers the socket reactors (`net_common.odin`, `net.odin`, `net_reactor_darwin.odin`, `net_windows.odin`), positional file I/O (`uring.odin`, `files.odin`, `file_port_windows.odin`), worker pools (`pools.odin`), process pipes (`proc_io.odin`), channels (`channel.odin`), streams (`stream.odin`), and host dispatchers (`dispatcher.odin`).

<figure class="weave-diagram">
  <img class="diagram-dark" src="../diagram/io-and-pools.svg" alt="Bit layouts for 64-bit socket generation handles and atomic Net_Entry.state, plus three swimlanes showing Weave fibers, platform I/O reactors and worker pools, and the host dispatcher loop.">
  <img class="diagram-light" src="../diagram/io-and-pools.light.svg" alt="Bit layouts for 64-bit socket generation handles and atomic Net_Entry.state, plus three swimlanes showing Weave fibers, platform I/O reactors and worker pools, and the host dispatcher loop.">
  <figcaption>Top: handle and refcount bit packing. Bottom: dataflow across task fibers, platform I/O reactors and pools, and the host dispatcher.</figcaption>
</figure>

## Socket table and generation handles

`TCP_Socket` and `UDP_Socket` store `{runtime: u64, fd: Socket_Fd, generation: u64}`. `NET_DEFAULT_MAX_SOCKETS` is `4096` and `NET_MAX_SOCKETS_LIMIT` is `1 << 20`. Generations pack a monotonically increasing sequence (starting at `1`) and the 20-bit slot index (`NET_SLOT_BITS = 20`) as `(sequence << 20) | slot`.

Copying handles is allowed. Closing one invalidates every copy by matching `generation` against the table entry. `_net_runtime` caches the active `^Net_Runtime` in TLS and invalidates it via atomic `net_registry_epoch` on `net_shutdown`.

`NET_SEND_CHUNK` is `64 << 10` (64 KiB).

## Platform socket reactors

### Linux epoll (`net.odin`)

Linux allocates one `epoll_create1({.FDCLOEXEC})` descriptor, one nonblocking `eventfd` wake descriptor (data `u64 = 0`), and a dedicated `net_reactor` thread. Each `Net_Entry` is `#align(64)` to prevent false sharing across workers.

`Net_Entry.state` packs two fields atomically:
- Bit 0 (`NET_STATE_OPEN = 1`) indicates the entry accepts new operations.
- Bits 1..63 (`NET_STATE_REF = 2` per pin) hold the in-flight syscall refcount.

`_net_pin` increments the refcount lock-free using CAS. `_net_retire` clears `NET_STATE_OPEN` under `e.mu`, removes the descriptor from epoll, spins until in-flight pins reach `0`, closes the descriptor (unless borrowed for a pipe), returns the slot to `free_slots`, and wakes waiters with `.Closed`. A descriptor cannot be closed or reused while another worker is inside a syscall on it.

Sockets register once with `EPOLLET` (edge-triggered) plus `.IN`, `.OUT`, `.RDHUP`, `.ERR`, and `.HUP`. Before each nonblocking syscall, callers snapshot `read_seq` or `write_seq`. If the syscall returns `EAGAIN`, `_net_wait` checks whether the sequence already moved; if so, it retries immediately without locking `e.mu` or calling `epoll_ctl`. Otherwise it stores the waiter under `e.mu` and parks. `net_reactor` calls `epoll_wait` with a 256-event buffer and increments `read_seq`/`write_seq` under `e.mu` before calling `wait_wake` outside the lock.

### Darwin kqueue (`net_reactor_darwin.odin`)

Darwin opens one `kqueue` descriptor with `FD_CLOEXEC` and registers an `EVFILT_USER` wake event (`ident = 1`, `EV_ADD | EV_CLEAR`). Waiters arm independent one-shot knotes (`EVFILT_READ` and `EVFILT_WRITE`) with `EV_ADD | EV_ONESHOT | EV_RECEIPT`, storing `generation` in `udata`. Passing a zero timeout returns receipts immediately while holding `r.mu`.

If `kevent` is interrupted or partially fails, `read_registered` / `write_registered` remain set so cleanup still issues `EV_DELETE` (ignoring `ENOENT` if already consumed). The reactor thread uses a 128-event buffer and a 1-second shutdown watchdog timeout.

### Windows WSAPoll (`net_windows.odin`)

Windows does not run a reactor thread. When a Winsock call returns `WSAEWOULDBLOCK`, `_net_wait` arms a scheduler timer for `NET_RETRY_INTERVAL` (`2 * time.Millisecond`) or the operation deadline, whichever is earlier. On retry ticks, the task wakes with `.None` and checks readiness via `WSAPoll(&pfd, 1, 0)`. Each socket tracks `read_owner` and `write_owner` across poll ticks; a second task waiting on the same direction receives `.Busy`.

## Worker pools (`pools.odin`)

Each runtime initializes one `Pools_Runtime` containing:
- `blocking` pool (default `POOL_WORKERS_DEFAULT = 2` threads)
- `cpu` pool (default `POOL_WORKERS_DEFAULT = 2` threads)
- queue capacity `POOL_QUEUE_CAPACITY_DEFAULT = 64` per pool
- optional `uring: Ring` on Linux (`POOL_NATIVE_RING_SUPPORTED`)
- optional `file_port: File_Port` on Windows

Tasks bypass the global `pools_lock` (fixed 32-runtime registry) via `scheduler_pools_enter`, which bumps `rt.pools_users` atomically before loading `rt.pools`. `pools_shutdown` clears `rt.pools` first and waits for `pools_users == 0` and `refs == 0` before closing pools or rings.

`Pool_Call(A, R)` stays on the calling task's stack when `size_of(Call) <= 512` bytes and allocates on the heap otherwise. Because `pool_submit_wait` parks non-interruptibly (`interruptible = false`), the stack frame remains valid until the worker stores `POOL_FINISHED_RAN` or `POOL_FINISHED_EXPIRED` and wakes the task. `pool_run` enters the runtime mutex once via `wait_begin_pool` to check cancellation, compute the inherited deadline, and register the wait.

After completing a job, a pool worker spins on `submit_seq` for up to `20_000` ns (when `p.spin` is true) before sleeping on `p.ready`. `pool_enqueue` bumps `submit_seq` when `p.spinning > 0` and signals `p.ready` only when `p.waiting > 0 && p.count > p.spinning`.

`pool_run_cleanup` disables the cancellation gate and deadline and retries on `.Capacity` after `yield()`, so descriptor closes and process reaps cannot be skipped by cancellation.

## Linux io_uring positional file I/O (`uring.odin`)

When `Options.enable_uring` is true on Linux, `pools_init_internal` opens a `Ring` with `URING_MAX_OUTSTANDING = 32` entries, an `eventfd` notifier, and one `weave-uring` dispatcher thread. If kernel setup returns `.Unsupported`, `ring_read` and `ring_write` transparently fall back to `linux.pread` / `linux.pwrite` on the blocking pool.

Only regular files (`is_regular_file` checked on the open worker, stored in `File.ring_eligible`) use the ring. Pipes, FIFOs, sockets, and devices stay on the blocking pool so a blocked device read cannot stall the ring.

Key invariants in `ring_worker`:
- Requests whose deadline expires while still `.queued` fail with `.Deadline` before `uring.read` / `uring.write` ever prepares an SQE.
- `ring_submit_batch` calls `uring_enter` and retries `EINTR` immediately; `EAGAIN`, `EBUSY`, and zero progress wait `1 ms` (`URING_ENTER_RETRY_DELAY`), up to `64` stalls (`URING_ENTER_RETRY_LIMIT`). On `EAGAIN` or `EBUSY`, it reaps ready CQEs first.
- Any refused SQE is withdrawn by resetting `sq.sqe_tail` and `sq.tail` to `sq.head` so the kernel never executes it.
- Accepted requests always drain before the caller regains its borrowed buffers, even on cancellation or deadline expiration.
- Batch reads (`ring_wave`, up to `RING_WAVE_SIZE = 16` requests) split at the first overlapping destination buffer (`independent_prefix`) and share one `Wait_Token`; only the final completion (`batch_left == 0`) wakes the caller.

## Windows IOCP file port (`file_port_windows.odin`)

When `Options.enable_iocp` is true on Windows, `file_port_init` creates one completion port with concurrency `1` and one `weave-iocp` thread running `GetQueuedCompletionStatus(..., win.INFINITE)`.

Only disk handles (`GetFileType == FILE_TYPE_DISK`) opened through the native `fs->open` (`file_port_open`) attach to this port. Each `File_Packet` embeds `win.OVERLAPPED` as its first field so the worker casts `^win.OVERLAPPED` back to `^File_Packet` in O(1). `file_port_transfer` chunks at `WIN_MAX_RW`, parks non-interruptibly (because synchronous success also posts a completion packet), and drains before returning the stack packet.

`open_file` on Windows rejects `.Non_Blocking` because the fallback positional API borrows a stack `OVERLAPPED` on synchronous handles.

## Files (`files.odin`)

`File` holds `{handle: ^os.File, ring_eligible: bool, busy: u32}`. Only one operation may be in flight per `File`; `file_begin_op` uses an atomic compare-and-exchange on `busy` and returns `.Busy` on overlap.

`read_entire_file_until` takes the staged positional path when `io_uring` is enabled; otherwise it runs `whole_heap_job` on the blocking pool and adopts the bytes into `context.allocator`. On `open_file_until`, if the worker succeeded after cancellation or deadline expiration, the caller immediately releases the descriptor through `pool_run_cleanup(.Blocking, close_job, res.value)`.

`file_sync` calls `fsync` on Linux and `F_FULLFSYNC` (with fallback to `fsync`) on Darwin.

## Anonymous streams and process pipes (`proc_io.odin`)

On Linux and Darwin, `pipe_make` creates a Unix stream socket pair instead of a POSIX pipe so writes suppress `SIGPIPE` per descriptor (`MSG_NOSIGNAL` on Linux, `SO_NOSIGPIPE` on Darwin). `capture_pipe_make` creates a true capture pipe where only the read end is nonblocking so child stdout/stderr writes remain blocking.

When a pipe syscall returns `Would_Block`:
1. On a single-worker runtime, `pipe_retry` tries one `scheduler_yield(true)` to catch a runnable peer before touching the reactor.
2. Otherwise `pipe_wait` temporarily borrows a slot from the socket table (`_net_track`), waits via `pio_wait`, and retires the slot without closing the fd (`pipe_untrack`).
3. If the socket table returns `.Capacity`, `pipe_wait` falls back to a 1 ms sleep poll bounded by the deadline.

`process_cleanup` kills and waits for an unreaped child on the blocking pool via `pool_run_cleanup`, falling back to `os.process_kill` only if the pool is already closed.

## Channels (`channel.odin`)

`Chan(T)` is a mutex-guarded FIFO ring buffer with intrusive doubly linked waiter lists (`senders`, `receivers`). Waiter records (`Chan_Waiter(T)`) live directly on the suspended caller's stack (or `select` frame), so enqueue, dequeue, and timeout unlink are O(1) with zero heap allocation.

- `capacity == 0` selects rendezvous handoff directly between sender and receiver.
- Zero-sized types (`size_of(T) == 0`, such as `Unit`) allocate no buffer storage and track only `count`.
- `chan_claim` unlinks waiters FIFO until `wait_wake(w.wait, .None)` succeeds, skipping waiters already claimed by another `select` arm.
- `chan_destroy` requires a closed channel with no waiting senders or receivers, then frees `buffer` using the allocator saved in `chan_init` / `chan_make`.

## Streams and host dispatchers (`stream.odin`, `dispatcher.odin`)

`Stream(T)` pairs a `Chan(T)` with an optional `Stream_Listener(T)`. `Sink(T)` and `Source(T)` are copyable pointers to the parent `Stream`.

`Dispatcher` is a bounded MPSC ring buffer connecting Weave tasks to a host thread (such as a UI or render loop):
- `dispatcher_init` binds storage to `context.allocator`. `dispatcher_attach` locks pumping to `sync.current_thread_id()`.
- `dispatcher_push_locked` fires the `wake` hook only on empty-to-non-empty transitions, outside `d.mutex`, while holding `d.active_wakes` elevated so `dispatcher_destroy` cannot free `wake_data` mid-call.
- `then_on` and `then_on_owned` reserve a dispatcher slot (`d.reserved += 1`) before awaiting the future. If reservation fails with `.Capacity`, the future stays unconsumed and owned by the caller.
- `dispatcher_pump(d, max_count, budget_ns)` executes up to `max_count` callbacks outside the lock, stopping when `budget_ns` elapses. For stream listeners (`item.stream == true`), pumping keeps the slot reserved while running up to `listener.batch` (default `32`) `chan_try_recv` calls, then calls `stream_signal(stream, true)` to re-arm or retire cleanly when closed and drained.
- `dispatcher_close(d, discard_pending)` refuses with `.Busy` while listeners, reservations, or (when `!discard_pending`) pending items exist. With `discard_pending = true`, discard cleanups run outside the lock and `active_discards` blocks `dispatcher_destroy` until every cleanup completes.
