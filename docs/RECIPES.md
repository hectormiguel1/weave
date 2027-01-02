# Collecting work and moving bytes

These examples run inside a Weave task and use `import w "../weave"`. See the [quick start](https://github.com/hectormiguel1/weave/blob/main/README.md#quick-start) for the surrounding program.

## Choose the waiting pattern

Use `await_all` for an input-ordered barrier, `await_any` for one winner, and a completion queue for repeatedly draining a changing set. The queue is bounded. Each accepted future gets the next zero-based index, even after the queue has reused earlier slots.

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

- The launching task owns the queue. Successful submission reserves the future for the queue. A rejected submission leaves the handle alone, so it can be retried.
- Futures that have already finished enter the queue in registration order. Others enter in completion order.
- A nonnegative index means the result was consumed, including a child error. An index of -1 means no result was taken. `try_next` returns `.Busy` when pending and `.Closed` when empty. A subsequent submit can refill an empty queue. A timed-out `next` takes no result, so it can be retried.
- Destroy detaches outstanding futures. Their original owner may await them or let the task's implicit scope drain them. Keep borrowed buffers alive through the join, including on early returns.

## Publish, share and transform

### Return a cached result

`f := w.ready_future(42)` publishes an immediate result without running a child body. It still takes a task slot and follows explicit scope admission limits.

### Complete a future from another thread

`f, producer := w.deferred(int)` gives the owner a future and gives an event source a one-shot producer. A native thread can call `producer->resolve(42)` or `producer->resolve(0, .IO)`. Check the returned error. Resolve the future or call `f->cancel_and_join()` before leaving the scope. A successful Blob publication transfers its reference. Keep the Blob if publication fails.

### Share one result across tasks

`s := w.shared(f)` transfers a future into a result that tasks in the same runtime can read repeatedly. Check `s.err`. Each independent owner calls `s->retain()` and later `s->release()`. Assignment only copies an alias. The launching task's scope still joins the producer. Each successful Blob read returns a reference of its own. Other pointer-backed values are borrowed and immutable, so retain the share while using them.

### Transform a successful result

`next := f->then(transform)` launches a same-type transform. Use `w.then(f, transform)` to change the result type. The callback runs only for a successful input, which it borrows for the call. Return independently owned data, or retain a Blob that aliases the input. Use `then_on` with an attached dispatcher to run a callback on a particular OS thread.

### Update a model on its own thread

Pass the model pointer as a capture. The task that owns the future queues the result. The thread that pumps the dispatcher updates the model.

```odin
Counter :: struct { value: int }

on_result :: proc(counter: ^Counter, value: int, err: w.Error) {
    if err == .None { counter.value = value }
}

deliver :: proc(f: w.Future(int), queue: ^w.Dispatcher, counter: ^Counter) -> w.Error {
    err := w.capture(f, counter)->then_on(queue, on_result)
    if err != .None { _, _ = w.await(f) }
    return err
}
```

Here the task joins the future if the queue refuses it. The [host loop](https://github.com/hectormiguel1/weave/blob/main/examples/host_loop/host/host.odin) retries on `.Capacity`. For a sequence of updates, use a [stream listener](API.md#deliver-events-to-a-host-thread) and request a redraw inside the host callback.

### Bound parallel work

`w.parallel_for(values, work, {concurrency = 4, policy = .Wait_All})` starts bounded workers under a child scope. Each worker claims an input index and calls `work(value) -> w.Error`. The default policy is fail-fast. Keep the input and optional errors slice alive through the call. Work is cooperative, so wrap blocking operations in a provider callback or `w.blocking`.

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

Use `w.native_fs()`, `w.bind_fs(raw)` or a mounted provider's filesystem. A zero `FS` works with free procedures but has no method table.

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

Many file operations can run directly as blocking-pool jobs. They still use task slots and follow normal join rules. A running callback retains its borrowed inputs until it returns. Cancellation and deadlines cannot stop arbitrary user code once it starts.

On Linux, `w.read_ranges_concurrent_at(&file, ranges, results, deadline_ns)` groups independent reads when `enable_uring` is available. It returns a completed prefix and per-range status. Use `read_ranges_at` when requests must stay in input order.

On Windows, set `Options.enable_iocp` to use completion ports for native file handles. Keep buffers alive through completion, including after a timeout. See the [Windows notes](WINDOWS.md#files-and-dns) for platform behavior.

See the [completion benchmark](https://github.com/hectormiguel1/weave/blob/main/benchmarks/completion/README.md) for the measurement method.
