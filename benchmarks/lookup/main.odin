package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import cf "../../containerfs"

// Time acquisition and release against hot, unedited mounts. Every lookup
// checks the address, including indexes larger than the number of byte values.
measure :: proc(path: string, count: int, mode: cf.Path_Mode, miss := false) {
	entries := make([]cf.Entry, count)
	defer delete(entries)
	keys := make([]string, count)
	defer delete(keys)
	for &entry, i in entries {
		entry = {fmt.aprintf("shared/assets/textures/pack_%05d.dat", i), i64(i), 1}
		keys[i] = fmt.aprintf("\\%s\\Assets\\Textures\\Pack_%05d.DAT", "ABSENT" if miss else "SHARED", i)
	}
	defer for i in 0..<count {
		delete(entries[i].path)
		delete(keys[i])
	}
	c: cf.Container
	if cf.mount(&c, path, entries, {paths = mode}) != .None { panic("mount failed") }
	defer {
		if cf.unmount(&c) != .None { panic("mount still pinned") }
	}
	label := "Miss" if miss else ("Archive" if mode == .Archive else "Exact")
	base, e := cf.try_view(&c, entries[0].path)
	assert(e == .None)
	defer cf.release_view(&base)
	N :: 100_000
	for pass in 0..<4 {
		state := u32(17)
		start := time.tick_now()
		for _ in 0..<N {
			state = state * 1664525 + 1013904223
			idx := int((u64(state) * u64(count)) >> 32)
			key := keys[idx] if mode == .Archive else entries[idx].path
			v, err := cf.try_view(&c, key)
			if miss {
				assert(err == .Invalid && len(v.bytes) == 0)
				continue
			}
			assert(err == .None && len(v.bytes) == 1)
			assert(uintptr(raw_data(v.bytes)) == uintptr(raw_data(base.bytes)) + uintptr(idx))
			cf.release_view(&v)
		}
		elapsed := time.tick_since(start)
		if pass > 0 { fmt.printf("%v %d %.2f\n", label, count, f64(elapsed)/N) }
	}
}

main :: proc() {
	f, err := os.create_temp_file("", "weave-lookup-*")
	assert(err == nil)
	path := strings.clone(os.name(f))
	defer delete(path)
	defer os.remove(path)
	data: [16384]byte
	n, we := os.write(f, data[:])
	ce := os.close(f)
	assert(n == len(data) && we == nil && ce == nil)
	for count in ([3]int{2, 128, 16384}) {
		measure(path, count, .Exact)
		measure(path, count, .Archive)
		measure(path, count, .Archive, miss = true)
	}
}
