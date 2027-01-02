# Host loop

One host thread owns a bounded dispatcher and pumps it. Weave tasks post results to that thread with `then_on`. Streams deliver value batches to the same pump. The loop below uses `max_count=1`, so each step runs at most one dispatcher item and the host stays responsive.

`host_budget_test.odin` runs this shape end to end. `examples/host_loop/host/host.odin` shows the same shape with channels, retries, and timeouts.

## Setup

Init once, attach on the thread that will pump, then register streams.

```odin
d: w.Dispatcher
w.dispatcher_init(&d, 8, wake, &sema) or_return
w.dispatcher_attach(&d) or_return

s1 := w.stream_make(int, 2) or_return
s2 := w.stream_make(int, 2) or_return
w.listen(w.source(&s1), &d, &m1, on_s1, batch = 1) or_return
w.listen(w.source(&s2), &d, &m2, on_s2, batch = 1) or_return
```

`wake` runs outside the dispatcher lock when a post reaches an empty queue. It also runs when an idle stream closes. Use it to post a semaphore. It does not run for posts to a nonempty queue, so the host must drain before it sleeps.

Attach binds pumping to the calling OS thread. `dispatcher_pump` returns `.Invalid` on any other thread. Posts work from any thread.

## Loop

Pump one item, then call your application’s `service_ui` even when the queue is empty. It returns true on shutdown.

```odin
for !done {
    ran, err := w.dispatcher_pump(&d, 1, budget_ns)
    if err != .None { break }
    done = service_ui()
    if !done && ran == 0 {
        // Idle. Wait for the wake semaphore with a timeout.
        _ = sync.sema_wait_with_timeout(&sema, time.Millisecond)
    }
}
```

Set `budget_ns` to 0 for no time limit. A positive budget is checked after each callback, so a queued item still runs once even with a tiny budget. `ran == 0` means the queue is empty at that moment. Treat it as the idle transition and wait. Do not wait after `ran > 0`, because later posts add no new wake while items remain.

Ordinary posts keep caller ownership of `data`:

```odin
w.dispatcher_post(&d, on_event, rawptr(&item)) or_return
```

A full queue returns `.Capacity` and queues nothing. The caller keeps its data and retries later.

## Weave to host

Call `then_on` inside a Weave task. It waits for the future, then queues the result for the host thread. The callback runs inside `dispatcher_pump`.

Plain form, for a callback with no extra state:

```odin
on_value :: proc(value: int, err: w.Error) {
    // Runs on the host thread.
}

job :: proc(d: ^w.Dispatcher) -> w.Error {
    f := w.ready_future(21)
    return w.then_on(f, d, on_value)
}
```

Captured form, for a model pointer plus extra fields:

```odin
Capture :: struct { model: ^Model, add: int }

on_capture :: proc(c: Capture, value: int, err: w.Error) {
    c.model.calls += 1
    c.model.value = c.add + value
}

job :: proc(args: Args) -> w.Error {
    f := w.ready_future(args.value)
    return w.then_on(f, args.d, Capture{args.model, 5}, on_capture)
}
```

`then_on` reserves a slot before it consumes the future. A `.Capacity` refusal leaves the future intact, so the task can await it, join it, or retry. After admission the queue owns the completion storage and frees it after delivery or discard.

For a result that owns memory, use `w.then_on_owned(f, d, on_value, on_discard)`. With a capture, put it between `d` and `on_value`. Both callbacks have the same signature. Admission refusal leaves the future and capture with the caller. After consumption, exactly one callback owns the result and capture. Delivery runs on the attached pump thread. Discard runs on the closing thread, or on the producer if publication fails. Both paths run outside the dispatcher mutex. Keep borrowed pointers live through that callback. See the [Blob tests](https://github.com/hectormiguel1/weave/blob/main/dispatcher_owned_test.odin).

## Streams

Each host listener holds one dispatcher slot. One scheduled batch counts as one pump item and delivers up to `batch` values to the callback. With `batch = 1` and two streams, two pumps deliver one value from each stream in post order.

```odin
w.try_emit(w.sink(&s1), 11) or_return
w.try_emit(w.sink(&s2), 22) or_return

ran, _ := w.dispatcher_pump(&d, 1) // first stream batch
ran, _ = w.dispatcher_pump(&d, 1)  // second stream batch
```

Keep pumping while producers run. Keep callback models alive until the last batch has run. A direct receiver on the same stream competes with the listener, so use one or the other.

## Shutdown

Close streams after producers stop, drain their last batches, then close the dispatcher.

For idle streams with no pending values, close retires the listener at once and posts one wake per stream. There is no last batch to pump in that case.

```odin
w.close_stream(&s1) or_return
w.close_stream(&s2) or_return
// No values were pending, so no drain pumps are needed here.
// If values were pending, pump with max_count=1 until ran == 0 first.

w.stream_destroy(&s1) or_return
w.stream_destroy(&s2) or_return
w.dispatcher_close(&d) or_return
w.dispatcher_destroy(&d) or_return
```

`dispatcher_close` returns `.Busy` while a listener or reservation remains. Pending items also block close unless you request discard. Close streams and drain first. `dispatcher_destroy` needs a closed queue with no items, listeners, reservations, pumps, wakes, or discards in flight. After destroy, posts return `.Closed`.

Join producers before destroying streams or the dispatcher. The allocator used at initialization must remain available on every posting and pumping thread through destruction. See [owned results](https://github.com/hectormiguel1/weave/blob/main/owned_consumer_test.odin) and [pipeline shutdown](https://github.com/hectormiguel1/weave/blob/main/pipeline_shutdown_test.odin).
