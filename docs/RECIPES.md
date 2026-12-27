# Collecting work and moving bytes

These examples use `import w "../weave"` and run inside a Weave task. Adjust the relative import for your checkout. See the [quick start](../README.md#quick-start) for the surrounding program.

## Choose the waiting pattern

Use `await_all` for an input-ordered barrier, `await_any` for one winner, and a completion queue for repeatedly draining a changing set. The queue is bounded. Each successful admission reserves one event slot and gets the next zero-based index, even when a previous slot has already been reused.

```odin
square :: proc(i: int) -> int { return i*i }

collect :: proc() -> w.Error {
    q := w.completion_queue(int, 64)
    if q.err != .None { return q.err }
    defer q->destroy()
    for i in 0..<64 {
        q->submit(w.async(square, i)) or_return
    }
    for q->pending() != 0 {
        index, value, err := q->next()
        if err != .None { return err }
        if value != index*index { return .Invalid }
    }
    return .None
}
```

- The launching task owns the queue. Successful submission reserves consumption of the future. A rejected submission leaves the handle alone. Save a copy if you may need to retry.
- Already-finished children enter the ring in registration order. Others enter in completion order under the scheduler mutex. The queue does no waiter scan over the remaining futures. Queue lookup walks the owner's list of queues.
- A nonnegative index means the result was consumed, including a child error. An index of -1 means no result was taken. `try_next` returns `.Busy` when pending and `.Closed` when empty. A subsequent submit can refill an empty queue. `next(deadline_ns)` permits retry after a waiter deadline.
- Destroy detaches outstanding futures. Their original owner may await them or let the task's implicit scope drain them. Keep borrowed buffers alive through the join, including on early returns.

## Publish, share and transform

### Return a cached result

`f := w.ready_future(42)` publishes an immediate result without allocating a fiber. Like other launches, it takes a task slot and follows explicit scope admission limits. A held launch waits for a permit.

### Complete a future from another thread

`f, producer := w.deferred(int)` gives a future to the owner and a one-shot producer to an event source. A native thread can call `producer->resolve(42)` or `producer->resolve(0, .IO)`. Check the returned error. A repeated, cancelled or retired completion is refused. An unresolved future uses a parked child task, so resolve it or call `f->cancel_and_join()` before leaving the scope. A successful publication of a Blob transfers its reference. Keep it on producer failure.

### Share one result across tasks

`s := w.shared(f)` transfers the original future into a multi-reader result. Check `s.err`. Tasks in the same runtime may call `s->await(deadline_ns)` repeatedly. A wait timeout leaves the producer running. Each independent owner calls `s->retain()` and later `s->release()`. Ordinary assignment only copies an alias. The launcher's scope still joins the producer. Each successful Blob observation returns its own reference. Treat other pointer-backed payloads as borrowed and immutable, including byte slices, listings and socket handles. Retain the share while using them.

### Transform a successful result

`next := f->then(transform)` launches a child for a same-type transform. Use `w.then(f, transform)` to change the result type. Only successful inputs reach the callback. Its input is borrowed during the call. Return independently owned data, using `retain` for a Blob that aliases the input. For callbacks on a particular OS thread, use `then_on` with an attached dispatcher.

### Bound parallel work

`w.parallel_for(values, work, {concurrency = 4, policy = .Wait_All})` creates a fixed number of workers under a child scope. Each worker claims an input index and calls `work(value) -> w.Error`. The default policy is fail-fast. The optional errors slice is updated at indices that ran. Keep the input and output slices alive through the call. This primitive schedules cooperative work. Wrap blocking operations in a provider callback or `w.blocking`.

## File handles and memory

```odin
read_pair :: proc(fs: w.FS, path: string) -> w.Error {
    file, err := fs->open(path)
    if err != .None { return err }
    defer file->close()
    bytes: [8192]byte
    left := file->async_read_at(bytes[:4096], 0)
    right := file->async_read_at(bytes[4096:], 4096)
    n, a := left->await()
    m, b := right->await()
    if a != .None { return a }
    if b != .None { return b }
    if n + m != len(bytes) { return .EOF }
    return .None
}
```

Use `w.native_fs()`, `w.bind_fs(raw)`, or a mounted provider's filesystem. A zero FS is valid for free procedures. It has no method table.

- Modes are `.Read`, `.Read_Write`, and `.Create` (create or truncate). Synchronous-looking `read_at` and `write_at` return a Transfer. The asynchronous forms return a Future of the byte count. Handle offsets are absolute. Use distinct destination buffers. Sequence overlapping writes explicitly.
- The owner must stop new callers before closing. A close attempt returns `.Busy` while operations still own references. Consume or drain every future, including discarded, cancelled and timed-out operations. Close once inside the runtime and discard the pointer. A provider's close error can still consume the handle.
- A read-only mounted handle pins a snapshot. Editable handles follow their path between operations. Catalog handles support reading. A custom provider supplies `open` returning `Open_File` with read, write and close callbacks. Set `serial` when a provider needs exclusive cursor access. Unsupported operations return `.Unsupported`.

### Borrow bytes and reuse storage

- `fs->load_blob(path)` and `fs->async_load(path)->await()` return a Blob. Providers can implement `borrow` returning a `Byte_Lease` and a thread-safe release callback. Mapped containers pin a view. Other providers use heap-backed loading. A Blob owns a reference and exposes immutable `bytes`. Call `w.blob_release(b)` even when processing a partial result. This free procedure accepts a zero value. Copies alias a reference. Both `b->retain()` and `b->slice(start, end)` create a new one to release. Slices are half-open.
- `fs->load_many(paths, out, concurrency, deadline_ns)` groups identical path bytes before issuing bounded loads. Allocate one empty `w.Load_Result` per input. Each output owns a separate reference even for duplicates. Release all slots, including on aggregate error. A later call gets a fresh snapshot. The runtime does no global caching or implicit path normalization.
- `pool, err := w.buffer_pool(count, block_size)` allocates all blocks and lease records up front. `pool->acquire()` returns an exclusive Blob or `.Capacity`. Fill it before sharing. Reused bytes may be stale. Publish only the initialized range. Stop acquisitions before `pool->destroy()`, which returns `.Busy` while any lease or slice remains.

### Walk a directory

`it := fs->walk(".", {recursive = true})` walks sorted directory listings depth-first. Check for nil on allocation failure. Use `defer it->close()`, `entry: w.Walk_Entry`, and `for it->next(&entry) { ... }`. Check `it.err` at the end. Names and paths last until the next call or close. The walker keeps one listing per active level and follows entries reported as directories. Default maximum depth is 128.

## Execution and tuning

Pool-backed asynchronous path reads, batches, stat, listings, mutations, Blob loads and handle transfers can run directly as pool jobs. They retain normal task slots and join semantics. A held scope launch, a full pool queue or a native completion backend can take the ordinary fiber path. A running blocking callback retains its borrowed inputs until it returns. Deadlines and cancellation cannot preempt arbitrary user callbacks.

On Linux, `w.read_ranges_concurrent_at(&file, ranges, results, deadline_ns)` groups independent reads on a regular `w.File` into waves of at most 16 with `enable_uring`. Each wave uses one park and one final wake. The caller gets a completed prefix and per-range status. Cancellation can complete a whole admitted wave. The portable fallback uses the blocking pool. Keep `read_ranges_at` for strict request ordering.

On Windows, set `Options.enable_iocp` for native `fs->open` disk handles. One pump per opted-in runtime dispatches overlapped file completions. Successful synchronous submissions also wait for a completion packet. Buffers stay live through completion even on timeout. The ordinary `w.File` API rejects Windows `.Non_Blocking`. Sockets retain the separate readiness implementation.

Two optional build settings are disabled by default. `-define:WEAVE_FRAME_CACHE=true` caches up to 64 small launch frames per scheduler worker. `-define:WEAVE_ADAPTIVE_SPIN=true` shortens polling after misses and lengthens it on a hit. Measure both CPU use and latency for your application.

See the [completion benchmark](../benchmarks/completion/README.md) for the measurement method.
