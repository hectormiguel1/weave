package containerfs

import "base:runtime"

import w ".."

@(private) Async_Mount_Args :: struct {
	container, parent: ^Container,
	is_child:    bool,
	path:        string,
	entries:     []Entry,
	options:     Mount_Options,
	deadline_ns: i64,
}

@(private) async_mount_worker :: proc(args: Async_Mount_Args) -> w.Error {
	// mount and mount_child allocate their owned path index through context.allocator.
	// They run on the blocking pool, so explicitly use its thread-safe heap allocator.
	old_allocator := context.allocator
	context.allocator = runtime.heap_allocator()
	defer context.allocator = old_allocator

	if args.is_child && args.parent == nil { return .Invalid }
	return mount_over(args.container, args.parent, args.path, args.entries, args.options)
}

@(private) async_mount_entry :: proc(args: Async_Mount_Args) -> (w.Unit, w.Error) {
	mount_err, wait_err, ran := w.blocking_until_outcome(async_mount_worker, args, args.deadline_ns)
	if !ran { return {}, wait_err }
	if mount_err != .None { return {}, mount_err }

	// A deadline or cancellation can be reported after the blocking worker has
	// successfully mounted the container. In that case, undo only this mount on
	// a blocking worker before returning the late error to the Future's owner.
	if wait_err != .None {
		cleanup_err, cleanup_ran, pool_err := w.pool_run_cleanup(.Blocking, unmount, args.container)
		if !cleanup_ran || pool_err != .None { return {}, pool_err }
		if cleanup_err != .None { return {}, cleanup_err }
	}
	return {}, wait_err
}

/*
async_mount runs mount on a blocking-pool worker and resolves after the mapping
and owned index have been published. The caller must keep `c`, `path`, and
`entries` and the compression table alive and unchanged until the Future finishes. Read or publish the
container only after awaiting a successful Future.

On .None, the caller owns the mounted container and must call unmount before
discarding the container, including when the Future's Unit result is ignored.
If the blocking operation completes after its deadline or cancellation, this
function unmounts the mount on a blocking worker and returns that late error.
*/
async_mount :: proc(
	c: ^Container, path: string, entries: []Entry,
	deadline_ns: i64 = 0, options: Mount_Options = {},
) -> w.Future(w.Unit) {
	return w.async(async_mount_entry, Async_Mount_Args{
		container = c,
		path = path,
		entries = entries,
		options = options,
		deadline_ns = deadline_ns,
	})
}

/*
async_mount_child mounts a child over an already mounted parent's entry on a
blocking-pool worker. Await the parent's successful async_mount Future before
starting this operation. The caller keeps both containers, `path`, and
`entries` and the compression table alive and unchanged until this Future finishes.

On .None, the caller owns the child mount and must unmount it, even when the
Future's Unit result is ignored. A late deadline or cancellation after a
successful mount triggers cleanup on a blocking worker.
*/
async_mount_child :: proc(
	c: ^Container, parent: ^Container, path: string, entries: []Entry,
	deadline_ns: i64 = 0, options: Mount_Options = {},
) -> w.Future(w.Unit) {
	return w.async(async_mount_entry, Async_Mount_Args{
		container = c,
		parent = parent,
		is_child = true,
		path = path,
		entries = entries,
		options = options,
		deadline_ns = deadline_ns,
	})
}
