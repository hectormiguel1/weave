package memory

import "base:runtime"
import "core:log"
import "core:sync"
import "../common"

// All storage and lease records are allocated at construction. Acquire
// grants exclusive write access until the caller publishes the bytes.
// Reused blocks can contain old data. Only share the initialized prefix.
Buffer_Pool :: struct {
	using methods: ^Buffer_Methods,
	mu:            sync.Mutex,
	storage:       []byte,
	blocks:        []Blob_State,
	head:          ^Blob_State,
	active:        int,
}

@(private) Buffer_Methods :: struct {
	acquire: proc(_: ^Buffer_Pool) -> (Blob, common.Error),
	destroy: proc(_: ^Buffer_Pool) -> common.Error,
}
@(private) buffer_methods := Buffer_Methods{buffer_acquire, buffer_pool_destroy}

buffer_pool :: proc(capacity, block_size: int) -> (^Buffer_Pool, common.Error) {
	if capacity <= 0 ||
	   block_size <= 0 ||
	   capacity > max(int) / max(block_size, size_of(Blob_State)) {
		log.debugf("weave/memory: invalid buffer_pool args (capacity=%d block_size=%d)", capacity, block_size)
		return nil, .Invalid
	}
	context.allocator = runtime.heap_allocator()
	p, e := new(Buffer_Pool)
	if e != nil {
		log.errorf("weave/memory: failed to allocate Buffer_Pool: %v", e)
		return nil, .Out_Of_Memory
	}
	p.methods = &buffer_methods
	p.storage, e = make([]byte, capacity * block_size)
	if e != nil {
		log.errorf("weave/memory: failed to allocate buffer storage (%d bytes): %v", capacity * block_size, e)
		free(p)
		return nil, .Out_Of_Memory
	}
	p.blocks, e = make([]Blob_State, capacity)
	if e != nil {
		log.errorf("weave/memory: failed to allocate %d buffer descriptors: %v", capacity, e)
		delete(p.storage)
		free(p)
		return nil, .Out_Of_Memory
	}
	for &b, i in p.blocks {
		b.pool, b.next = p, p.head
		b.lease.bytes = p.storage[i * block_size:(i + 1) * block_size]
		p.head = &b
	}
	log.debugf("weave/memory: buffer_pool initialized (capacity=%d block_size=%d)", capacity, block_size)
	return p, .None
}

buffer_acquire :: proc(p: ^Buffer_Pool) -> (Blob, common.Error) {
	if p == nil {return {}, .Invalid}
	sync.lock(&p.mu)
	b := p.head
	if b == nil {
		active := p.active
		sync.unlock(&p.mu)
		log.debugf("weave/memory: buffer_pool exhausted (active=%d)", active)
		return {}, .Capacity
	}
	p.head = b.next
	p.active += 1
	b.refs = 1
	sync.unlock(&p.mu)
	return {&blob_ops, b.lease.bytes, b}, .None
}

@(private) buffer_return :: proc(b: ^Blob_State) {
	p := b.pool
	sync.lock(&p.mu)
	b.next = p.head
	p.head = b
	p.active -= 1
	sync.unlock(&p.mu)
}

// Stop new acquisitions before destroy. Busy leaves the pool intact.
buffer_pool_destroy :: proc(p: ^Buffer_Pool) -> common.Error {
	if p == nil {return .Invalid}
	sync.lock(&p.mu)
	active := p.active
	sync.unlock(&p.mu)
	if active != 0 {
		log.debugf("weave/memory: buffer_pool_destroy busy (active=%d)", active)
		return .Busy
	}
	context.allocator = runtime.heap_allocator()
	delete(p.blocks)
	delete(p.storage)
	free(p)
	log.debug("weave/memory: buffer_pool destroyed")
	return .None
}
