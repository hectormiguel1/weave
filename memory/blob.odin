package memory

import "base:runtime"
import "core:log"
import "core:sync"
import "../common"

// The provider transfers one immutable lease. Release must be thread safe,
// nonblocking and callable outside a Weave task.
Byte_Lease :: struct {
	bytes:   []byte,
	user:    rawptr,
	release: proc(_: rawptr, _: []byte),
}

@(private) Blob_State :: struct { refs: int, lease: Byte_Lease, pool: ^Buffer_Pool, next: ^Blob_State }

// Copies alias the same lease. Use retain or slice for a new lifetime.
Blob :: struct { using methods: ^Blob_Methods, bytes: []byte, state: ^Blob_State }

@(private) Blob_Methods :: struct {
	retain:  proc(_: Blob) -> Blob,
	slice:   proc(_: Blob, _: int, _: int) -> (Blob, common.Error),
	release: proc(_: Blob),
}
@(private) blob_ops := Blob_Methods{blob_retain, blob_slice, blob_release}

blob_adopt :: proc(lease: Byte_Lease) -> (Blob, common.Error) {
	state, err := new(Blob_State, runtime.heap_allocator())
	if err != nil {
		log.errorf("weave/memory: failed to allocate Blob_State: %v", err)
		if lease.release != nil {lease.release(lease.user, lease.bytes)}
		return {}, .Out_Of_Memory
	}
	state.refs, state.lease = 1, lease
	return {&blob_ops, lease.bytes, state}, .None
}

blob_retain :: proc(b: Blob) -> Blob {
	if b.state != nil {sync.atomic_add(&b.state.refs, 1)}
	return b
}

// Half-open [start, end) with an independent reference.
blob_slice :: proc(b: Blob, start, end: int) -> (Blob, common.Error) {
	if b.state == nil || start < 0 || end < start || end > len(b.bytes) {
		log.debugf("weave/memory: invalid blob_slice (has_state=%v start=%d end=%d len=%d)",
			b.state != nil, start, end, len(b.bytes))
		return {}, .Invalid
	}
	out := blob_retain(b)
	out.bytes = b.bytes[start:end]
	return out, .None
}

blob_release :: proc(b: Blob) {
	if b.state == nil || sync.atomic_sub(&b.state.refs, 1) != 1 {return}
	if b.state.pool != nil {buffer_return(b.state);return}
	lease := b.state.lease
	if lease.release != nil {lease.release(lease.user, lease.bytes)}
	free(b.state, runtime.heap_allocator())
}
