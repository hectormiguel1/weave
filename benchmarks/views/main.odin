package main

import "core:compress/deflate"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import cf "../../containerfs"
import asset "../../../ff13-studio/sdk/asset"

SIZE :: 1 << 20
RANGE :: 4096
COUNT :: 100_000
REPS :: 7
Variant :: enum { Blob_Slice, View_Slice, Asset_View, Mapped, Decoded }

measure :: proc(kind: Variant, offsets: []int, c: ^cf.Container, blob: ^asset.Blob, held, packed: []byte) -> (u64, i64) {
	sum: u64
	start := time.tick_now()
	for offset in offsets {
		data: []byte
		child: ^asset.Asset
		v: cf.View
		switch kind {
		case .Blob_Slice: data = blob.data[offset:offset+RANGE]
		case .View_Slice: data = held[offset:offset+RANGE]
		case .Asset_View:
			result := asset.view({}, "file", blob, offset, RANGE)
			child = result.(^asset.Asset)
			data = child.data
			assert(&data[0] == &blob.data[offset])
		case .Mapped, .Decoded:
			compressed := kind == .Decoded
			view, err := cf.try_view(c, "pack" if compressed else "file", i64(offset), RANGE)
			assert(err == .None)
			v, data = view, view.bytes
			assert(&data[0] == (&packed[offset] if compressed else &held[offset]))
		}
		sum += u64(data[0]) + u64(data[RANGE-1])
		if child != nil { asset.destroy(child) }
		if v.owner != nil { cf.release_view(&v) }
	}
	return sum, i64(time.tick_diff(start, time.tick_now()))
}

main :: proc() {
	bytes := make([]byte, SIZE)
	defer delete(bytes)
	for &b, i in bytes { b = u8((i*127 + (i>>7)) & 255) }
	buf: [dynamic]byte
	defer delete(buf)
	assert(deflate.compress_zlib(&buf, bytes) == nil)
	f, err := os.create_temp_file("", "weave_views_*.bin")
	assert(err == nil)
	path := strings.clone(os.name(f))
	defer delete(path)
	defer os.remove(path)
	for block in ([2][]byte{bytes, buf[:]}) {
		n, e := os.write(f, block)
		assert(e == nil && n == len(block))
	}
	assert(os.close(f) == nil)
	blob, reason := asset.load_blob(path, .XIII)
	assert(reason == "" && blob != nil)
	defer asset.destroy(&blob.base)
	c: cf.Container
	assert(cf.mount(&c, path, {{"file", 0, SIZE}, {"pack", SIZE, i64(len(buf))}}, {compression = {{"pack", .Zlib, SIZE}}}) == .None)
	defer cf.unmount(&c)
	assert(cf.with_view(&c, "pack", nil, proc(_: rawptr, _: []byte) {}) == .None)
	mapped, me := cf.try_view(&c, "file")
	assert(me == .None)
	defer cf.release_view(&mapped)
	packed, pe := cf.try_view(&c, "pack")
	assert(pe == .None)
	defer cf.release_view(&packed)
	offsets := make([]int, COUNT)
	defer delete(offsets)
	state: u32 = 42
	expected: u64
	for &offset in offsets {
		state = state*1664525 + 1013904223
		offset = int(state) % (SIZE-RANGE+1)
		expected += u64(bytes[offset]) + u64(bytes[offset+RANGE-1])
	}
	times: [Variant][REPS]i64
	for pass in 0..=REPS {
		for i in 0..<len(times) {
			kind := Variant((i+pass)%len(times))
			sum, ns := measure(kind, offsets, &c, blob, mapped.bytes, packed.bytes)
			assert(sum == expected)
			if pass > 0 { times[kind][pass-1] = ns }
		}
	}
	fmt.println("checksum", expected)
	for &samples, kind in times {
		slice.sort(samples[:])
		fmt.printf("%v %.2f ns/range\n", kind, f64(samples[REPS/2])/COUNT)
	}
	queued(offsets, expected, &c, blob)
}
