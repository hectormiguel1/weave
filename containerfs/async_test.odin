#+test
package containerfs

import "core:testing"

import w ".."

Async_Mount_Probe :: struct {
	root:          ^Container,
	child:         ^Container,
	backing_path:  string,
	root_entries:  []Entry,
	child_entries: []Entry,
}

async_mount_nested_app :: proc(probe: Async_Mount_Probe) -> w.Error {
	// A nil parent must stay on the child path and fail without trying to map
	// the host path as a root container.
	bad_child := async_mount_child(probe.child, nil, "nested", probe.child_entries)
	if _, err := w.await(bad_child); err != .Invalid {
		return .Invalid
	}
	if probe.child.state != .Fresh { return .Invalid }

	// The parent is not published until its Future resolves. Attempting the
	// child mount before that point must fail as closed.
	early_child := async_mount_child(probe.child, probe.root, "nested", probe.child_entries)
	if _, err := w.await(early_child); err != .Closed {
		return .Invalid
	}
	if probe.child.state != .Fresh { return .Invalid }

	parent_future := async_mount(probe.root, probe.backing_path, probe.root_entries)
	if _, err := w.await(parent_future); err != .None {
		return err
	}
	if probe.root.state != .Mounted { return .Invalid }

	// Keep raw pointers in an anonymous record and pass them to the child API.
	// Both addresses remain stable until run_with_data returns.
	child_args := struct {
		container: ^Container,
		parent:    ^Container,
		path:      string,
		entries:   []Entry,
	}{
		container = probe.child,
		parent = probe.root,
		path = "nested",
		entries = probe.child_entries,
	}
	child_future := async_mount_child(child_args.container, child_args.parent, child_args.path, child_args.entries)
	if _, err := w.await(child_future); err != .None {
		return err
	}
	if probe.child.state != .Mounted { return .Invalid }

	// Parent bytes are pinned while the child is mounted.
	if err := unmount(probe.root); err != .Busy { return .Invalid }

	dst := make([]byte, 31)
	defer delete(dst)
	tr := read_at(rawptr(probe.child), "leaf", dst, 0)
	if tr.err != .None || tr.n != len(dst) { return .Invalid }
	for i in 0 ..< len(dst) {
		if dst[i] != payload_byte(109 + i) { return .Invalid }
	}

	// A successful mount belongs to the caller even when its Unit value is
	// otherwise ignored. Unmount the child before its parent.
	if err := unmount(probe.child); err != .None { return err }
	if err := unmount(probe.root); err != .None { return err }
	return .None
}

@(test)
test_async_mount_and_nested_child_publish_after_await :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	root: Container
	child: Container
	root_entries := [1]Entry{{path = "nested", offset = 100, size = 200}}
	child_entries := [1]Entry{{path = "leaf", offset = 9, size = 31}}
	probe := Async_Mount_Probe{
		root = &root,
		child = &child,
		backing_path = fx.path,
		root_entries = root_entries[:],
		child_entries = child_entries[:],
	}
	testing.expect_value(t, w.run_with_data(async_mount_nested_app, probe, w.Options{workers = 2, blocking_workers = 1, pool_capacity = 8}), w.Error.None)
}

Async_Mount_Deadline_Probe :: struct {
	container:    ^Container,
	backing_path: string,
	entries:      []Entry,
}

async_mount_expired_deadline_app :: proc(probe: Async_Mount_Deadline_Probe) -> w.Error {
	future := async_mount(probe.container, probe.backing_path, probe.entries, deadline_ns = 1)
	if _, err := w.await(future); err != .Deadline { return .Invalid }
	if probe.container.state != .Fresh { return .Invalid }
	return .None
}

@(test)
test_async_mount_expired_deadline_does_not_publish :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1024)
	if !ok { return }
	defer fixture_remove(fx)

	c: Container
	entries := standard_entries()
	probe := Async_Mount_Deadline_Probe{container = &c, backing_path = fx.path, entries = entries[:]}
	testing.expect_value(t, w.run_with_data(async_mount_expired_deadline_app, probe, w.Options{workers = 2, blocking_workers = 1, pool_capacity = 8}), w.Error.None)

	// The rejected Future did not leave a mapping behind or consume the one-shot container.
	testing.expect_value(t, mount(&c, fx.path, entries[:]), w.Error.None)
	testing.expect_value(t, unmount(&c), w.Error.None)
}
