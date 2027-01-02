package containerfs

import "base:runtime"
import "core:compress"
import "core:compress/deflate"
import "core:compress/lz4"
import "core:log"
import "core:sync"

import w ".."

Codec :: enum u8 { Zlib, Deflate, Gzip, LZ4_Block, LZ4_Frame }

// The archive parser supplies one row per compressed member. Entry.size is
// always the stored length. decoded_size is the exact logical length.
Compression :: struct { path: string, codec: Codec, decoded_size: i64 }

DEFAULT_CACHE_BYTES :: 256 << 20

MAX_RATIO :: 1032

// Zero initialization selects the default byte limit. Keep this object at a
// stable address and its limit unchanged through the last attached unmount.
Cache_Budget :: struct { limit: int, mu: sync.Mutex, used, count: int, hand: ^Decode_Slot }

cache_usage :: proc(b: ^Cache_Budget) -> int {
	if b == nil { return 0 }
	sync.guard(&b.mu)
	return b.used
}

Mount_Options :: struct {
	compression: []Compression,
	cache_bytes: int, // per mount, zero selects DEFAULT_CACHE_BYTES
	budget: ^Cache_Budget, // optional aggregate cap, inherited by children
	max_ratio: int, // zero selects MAX_RATIO, may be lowered
	paths: Path_Mode,
}

// Only compressed members pay for these slots. While the container is pinned,
// refs is 0 for cold, -1 during decode, 1 for idle and 1 + N for N borrowers.
// A hit takes a lease with one CAS. Eviction can only claim an idle slot.
@(private) Decode_Slot :: struct {
	refs: int,
	codec: Codec,
	size: int,
	data: [dynamic]byte,
	cache: ^Decode_Cache,
	prev, next: ^Decode_Slot,
}

@(private) Decode_Cache :: struct {
	local: Cache_Budget,
	budget: ^Cache_Budget,
	ready: sync.Cond,
	slots: []Decode_Slot,
	limit, used: int,
}

@(private)
cache_init :: proc(cache: ^Decode_Cache, records: []Record, opts: Mount_Options, allocator: runtime.Allocator) -> w.Error {
	if opts.cache_bytes < 0 || len(opts.compression) > len(records) { return .Invalid }
	if opts.max_ratio < 0 || opts.max_ratio > MAX_RATIO { return .Invalid }
	ratio := opts.max_ratio if opts.max_ratio > 0 else MAX_RATIO
	b := opts.budget
	if b == nil { b = &cache.local; b.limit = opts.cache_bytes }
	if b.limit < 0 { return .Invalid }
	limit := opts.cache_bytes
	if limit == 0 { limit = DEFAULT_CACHE_BYTES }
	limit = min(limit, budget_limit(b))
	if len(opts.compression) == 0 { cache.budget = b; return .None }
	slots, err := make([]Decode_Slot, len(opts.compression), allocator)
	if err != nil { return .Out_Of_Memory }
	ok := false
	defer if !ok { delete(slots, allocator) }
	for spec, i in opts.compression {
		r, found := find(records, spec.path, opts.paths)
		if !found || r.slot != nil || r.size == 0 || spec.decoded_size < 0 { return .Invalid }
		if spec.codec > Codec.LZ4_Frame { return .Unsupported }
		if spec.decoded_size > i64(limit) { return .Capacity }
		// ceil(decoded / stored) <= ratio without multiplying untrusted sizes.
		if spec.decoded_size > 0 && (spec.decoded_size-1)/r.size >= i64(ratio) { return .Invalid }
		slots[i].cache = cache
		slots[i].codec, slots[i].size = spec.codec, int(spec.decoded_size)
		r.slot = &slots[i]
	}
	cache.limit, cache.slots, cache.budget = limit, slots, b
	ok = true
	return .None
}

// Cached data is shared across workers and lives on the thread-safe heap, regardless of the allocator that owns the
// immutable index. Only load asks for other memory. Mounting has checked the size against the ratio and the limit.
@(private) decode :: proc(s: ^Decode_Slot, stored: []byte, allocator: runtime.Allocator) -> ([dynamic]byte, w.Error) {
	heap := runtime.heap_allocator()
	limit := max(1, s.size)
	out, alloc_err := make([dynamic]byte, 0, limit, allocator)
	if alloc_err != nil { return nil, .Out_Of_Memory }
	input := stored
	ctx := compress.init_context_from_slice(&input, &out)
	opts := compress.Options{max_output_size = limit}
	err: compress.Error
	switch s.codec {
	case .Zlib:      err = deflate.decompress_zlib(&ctx, s.size, opts, heap)
	case .Deflate:   err = deflate.decompress_raw(&ctx, s.size, opts, heap)
	case .Gzip:      err = deflate.decompress_gzip(&ctx, s.size, opts, heap)
	case .LZ4_Block: err = lz4.decompress_block(&ctx, s.size, opts, allocator = heap)
	case .LZ4_Frame: err = lz4.decompress_frame(&ctx, s.size, opts, allocator = heap)
	}
	if err != nil || len(ctx.window) != 0 || len(out) != s.size {
		got, remaining := len(out), len(ctx.window)
		delete(out)
		if _, oom := err.(runtime.Allocator_Error); oom {
			log.errorf("containerfs: decode OOM (codec=%v expected=%d)", s.codec, s.size)
			return nil, .Out_Of_Memory
		}
		log.warnf("containerfs: decode failed (codec=%v expected=%d got=%d remaining=%d err=%v)",
			s.codec, s.size, got, remaining, err)
		return nil, .IO
	}
	return out, .None
}

@(private) try_borrow :: proc(s: ^Decode_Slot) -> bool {
	for {
		n := sync.atomic_load(&s.refs)
		if n <= 0 { return false }
		if _, ok := sync.atomic_compare_exchange_strong(&s.refs, n, n + 1); ok { return true }
	}
}

@(private) release_bytes :: proc(s: ^Decode_Slot) {
	if s != nil { sync.atomic_sub(&s.refs, 1) }
}

@(private) budget_limit :: proc(b: ^Cache_Budget) -> int { return b.limit if b.limit != 0 else DEFAULT_CACHE_BYTES }

// Only materialized slots are linked. All changes to the list and both
// counters use the same budget lock, including teardown of another mount.
@(private) link_slot :: proc(b: ^Cache_Budget, s: ^Decode_Slot) {
	if b.hand == nil {
		b.hand, s.prev, s.next = s, s, s
	} else {
		s.prev, s.next = b.hand.prev, b.hand
		s.prev.next, s.next.prev = s, s
	}
	b.count += 1
}

@(private) drop_slot :: proc(b: ^Cache_Budget, s: ^Decode_Slot) {
	if s.next == s {
		b.hand = nil
	} else {
		if b.hand == s { b.hand = s.next }
		s.prev.next, s.next.prev = s.next, s.prev
	}
	s.prev, s.next = nil, nil
	b.count -= 1
	charge := max(1, s.size)
	b.used -= charge
	s.cache.used -= charge
	delete(s.data)
	s.data = nil
}

@(private) cache_destroy :: proc(cache: ^Decode_Cache, allocator: runtime.Allocator) {
	b := cache.budget
	if len(cache.slots) > 0 {
		sync.lock(&b.mu)
		for &s in cache.slots {
			if s.next != nil { drop_slot(b, &s) }
		}
		sync.unlock(&b.mu)
		delete(cache.slots, allocator)
	}
	cache.slots, cache.budget = nil, nil
}

@(private) reserve_decode :: proc(cache: ^Decode_Cache, charge: int) -> bool {
	b := cache.budget
	// Meet the local cap first, so an overfull mount cannot evict its
	// neighbours in vain. Rescan once for leases released behind the hand.
	for local in ([2]bool{true, false}) {
		used := &cache.used if local else &b.used
		cap_limit := cache.limit if local else budget_limit(b)
		for pass in 0..<2 {
			for left := b.count; left > 0 && used^ > cap_limit-charge; left -= 1 {
				v := b.hand
				b.hand = v.next
				if local && v.cache != cache { continue }
				if _, idle := sync.atomic_compare_exchange_strong(&v.refs, 1, 0); idle {
					drop_slot(b, v)
				}
			}
			if used^ <= cap_limit-charge { break }
			if pass == 1 { return false }
		}
	}
	cache.used += charge
	b.used += charge
	return true
}

// Misses reserve space under the cache lock, then decode independently.
// Only readers of the same cold entry wait for its decoder.
@(private) entry_bytes :: proc(c: ^Container, r: ^Record) -> ([]byte, w.Error) {
	stored := c.backing[r.offset:r.offset+r.size]
	s := r.slot
	if s == nil { return stored, .None }
	if try_borrow(s) { return s.data[:], .None }

	cache := &c.cache
	sync.lock(&cache.budget.mu)
	for sync.atomic_load(&s.refs) == -1 { sync.cond_wait(&cache.ready, &cache.budget.mu) }
	if try_borrow(s) {
		sync.unlock(&cache.budget.mu)
		return s.data[:], .None
	}
	charge := max(1, s.size)
	if !reserve_decode(cache, charge) {
		local_used, local_limit := cache.used, cache.limit
		budget_used, budget_cap := cache.budget.used, budget_limit(cache.budget)
		sync.unlock(&cache.budget.mu)
		log.warnf("containerfs: decode cache exhausted (charge=%d local=%d/%d budget=%d/%d)",
			charge, local_used, local_limit, budget_used, budget_cap)
		return nil, .Capacity
	}
	sync.atomic_store(&s.refs, -1)
	sync.unlock(&cache.budget.mu)

	data, err := decode(s, stored, runtime.heap_allocator())
	sync.lock(&cache.budget.mu)
	if err == .None {
		s.data = data
		link_slot(cache.budget, s)
		sync.atomic_store(&s.refs, 2)
	} else {
		cache.used -= charge
		cache.budget.used -= charge
		sync.atomic_store(&s.refs, 0)
	}
	sync.cond_broadcast(&cache.ready)
	sync.unlock(&cache.budget.mu)
	return data[:], err
}
