#+test
package consumer

import "core:testing"
import files "../../files"
import memory "../../memory"
import net "../../net"
import streams "../../streams"
import tasks "../../tasks"
import w "../.."

packages_double :: proc(value: int) -> (int, w.Error) {
	return value * 2, .None
}

@(test)
packages_alias_types_interoperate :: proc(t: ^testing.T) {
	testing.expect(t, net.TCP_Socket == w.TCP_Socket)
	testing.expect(t, net.UDP_Socket == w.UDP_Socket)
	testing.expect(t, net.Resolved_Addresses == w.Resolved_Addresses)
	resolve: proc(string) -> (net.Resolved_Addresses, w.Error) = net.resolve
	testing.expect(t, resolve != nil)

	transfer: files.Transfer = w.Transfer{n = 1}
	fs: w.FS = files.native_fs()
	testing.expect(t, files.File == w.File)
	testing.expect(t, files.File_Range == w.File_Range)
	testing.expect(t, files.FS == w.FS)
	testing.expect_value(t, transfer.n, 1)
	testing.expect(t, fs.methods != nil)

	testing.expect(t, streams.Chan(int) == w.Chan(int))
	testing.expect(t, streams.Select_Case(int) == w.Select_Case(int))
	testing.expect(t, streams.Stream(int) == w.Stream(int))
	testing.expect(t, streams.Sink(int) == w.Sink(int))
	testing.expect(t, streams.Source(int) == w.Source(int))
	testing.expect(t, streams.Dispatcher == w.Dispatcher)

	testing.expect(t, tasks.Future(int) == w.Future(int))
	testing.expect(t, tasks.Promise(int) == w.Promise(int))
	testing.expect(t, tasks.Completion_Queue(int) == w.Completion_Queue(int))
	testing.expect(t, tasks.Unit == w.Unit)
	testing.expect_value(t, tasks.Scope_Policy.Fail_Fast, w.Scope_Policy.Fail_Fast)

	testing.expect(t, memory.Buffer_Pool == w.Buffer_Pool)
	testing.expect(t, memory.Blob == w.Blob)
	pool, pool_err := memory.buffer_pool(1, 16)
	testing.expect_value(t, pool_err, w.Error.None)
	if pool != nil {
		defer testing.expect_value(t, w.buffer_pool_destroy(pool), w.Error.None)
		blob, acquire_err := memory.buffer_acquire(pool)
		testing.expect_value(t, acquire_err, w.Error.None)
		if acquire_err == .None {
			testing.expect_value(t, len(blob.bytes), 16)
			w.blob_release(blob)
		}
	}
}

packages_streams_app :: proc() -> (res: w.Error) {
	channel, make_err := streams.chan_make(int, 1)
	if make_err != .None { return make_err }
	root_channel: ^w.Chan(int) = &channel
	defer {
		if err := w.close_channel(root_channel); res == .None && err != .None { res = err }
		if err := streams.chan_destroy(&channel); res == .None && err != .None { res = err }
	}
	if err := streams.chan_try_send(&channel, 5); err != .None { return err }
	value, recv_err := w.chan_try_recv(root_channel)
	if recv_err != .None || value != 5 { return .Invalid }

	events, stream_err := streams.stream_make(int, 2)
	if stream_err != .None { return stream_err }
	root_events: ^w.Stream(int) = &events
	outgoing: streams.Sink(int) = streams.sink(&events)
	incoming: w.Source(int) = w.source(root_events)
	defer {
		if err := streams.close_stream(&events); res == .None && err != .None { res = err }
		for {
			if _, err := streams.try_receive(incoming); err != .None { break }
		}
		if err := w.stream_destroy(root_events); res == .None && err != .None { res = err }
	}
	if err := streams.try_emit(outgoing, 9); err != .None { return err }
	event, event_err := streams.try_receive(incoming)
	if event_err != .None || event != 9 { return .Invalid }

	dispatcher: streams.Dispatcher
	if err := streams.dispatcher_init(&dispatcher, 2); err != .None { return err }
	root_dispatcher: ^w.Dispatcher = &dispatcher
	defer {
		if err := w.dispatcher_close(root_dispatcher); res == .None && err != .None { res = err }
		if err := streams.dispatcher_destroy(root_dispatcher); res == .None && err != .None { res = err }
	}
	if err := w.dispatcher_attach(root_dispatcher); err != .None { return err }
	return .None
}

packages_tasks_app :: proc() -> w.Error {
	root_future: w.Future(int) = tasks.async(packages_double, 21)
	value, wait_err := tasks.await(root_future)
	if wait_err != .None || value != 42 { return .Invalid }

	transformed := tasks.then(tasks.ready_future(4), proc(n: int) -> (int, w.Error) {
		return n * 3, .None
	})
	scaled, scale_err := transformed->await()
	if scale_err != .None || scaled != 12 { return .Invalid }

	deferred_future, producer := tasks.deferred(int)
	root_deferred: w.Future(int) = deferred_future
	deferred_awaited := false
	defer if !deferred_awaited { _ = tasks.cancel_and_join(root_deferred) }
	if err := w.promise_resolve(producer, 7); err != .None { return err }
	resolved, resolve_err := tasks.await(root_deferred)
	deferred_awaited = true
	if resolve_err != .None || resolved != 7 { return .Invalid }

	shared_future := tasks.shared(tasks.ready_future(5))
	defer tasks.shared_release(shared_future)
	shared_value, shared_err := shared_future->await()
	if shared_err != .None || shared_value != 5 { return .Invalid }

	queue := tasks.completion_queue(int, 2)
	defer tasks.completion_destroy(queue)
	queued := tasks.ready_future(3)
	if err := tasks.completion_submit(queue, queued); err != .None {
		_ = tasks.cancel_and_join(queued)
		return err
	}
	index, item, item_err := tasks.completion_next(queue)
	if item_err != .None || index != 0 || item != 3 { return .Invalid }
	return .None
}

@(test)
packages_streams_interoperate_with_root :: proc(t: ^testing.T) {
	testing.expect_value(t, tasks.run(packages_streams_app), w.Error.None)
}

@(test)
packages_tasks_interoperate_with_root :: proc(t: ^testing.T) {
	testing.expect_value(t, w.run(packages_tasks_app), w.Error.None)
}
