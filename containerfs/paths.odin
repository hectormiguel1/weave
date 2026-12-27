package containerfs

import "base:runtime"
import "core:strings"

Path_Mode :: enum { Exact, Archive }

@(private) fold :: proc "contextless" (b: byte) -> byte {
	if b == '\\' { return '/' }
	if 'A' <= b && b <= 'Z' { return b + ('a'-'A') }
	return b
}

@(private) trim_prefix :: proc(path: string) -> string {
	i := 0
	for i < len(path) && fold(path[i]) == '/' { i += 1 }
	return path[i:]
}

@(private)
clone_key :: proc(path: string, mode: Path_Mode, allocator: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	if mode == .Exact { return strings.clone(path, allocator) }
	key := trim_prefix(path)
	bytes, err := make([]byte, len(key), allocator)
	if err != nil { return "", err }
	for i in 0..<len(key) { bytes[i] = fold(key[i]) }
	return string(bytes), nil
}

// Compare an owned canonical key against a borrowed path without allocating.
@(private) compare_key :: proc "contextless" (key, path: string) -> int {
	for i in 0..<min(len(key),len(path)) {
		d := int(key[i]) - int(fold(path[i]))
		if d != 0 { return d }
	}
	return len(key)-len(path)
}

// Both the immutable records and edited nodes are sorted by canonical path.
// Fold an archive query once, then use Odin's chunked string comparison.
// Longer paths stay allocation-free by folding as each byte is compared.
@(private) search_path :: proc(rows: []$Row, path: string, mode: Path_Mode) -> (int, bool) {
	if mode == .Exact { return path_index(rows, path, strings.compare) }
	key := trim_prefix(path)
	// Reject unrelated prefixes before folding a whole path for each catalog layer.
	if len(rows) == 0 { return 0, false }
	if len(key) > 0 {
		first, last := rows[0].path, rows[len(rows)-1].path
		b := fold(key[0])
		if len(first) > 0 && b < first[0] { return 0, false }
		if len(last) == 0 || b > last[0] { return len(rows), false }
	}
	scratch: [256]byte = ---
	if len(key) > len(scratch) { return path_index(rows, key, compare_key) }
	for i in 0..<len(key) { scratch[i] = fold(key[i]) }
	return path_index(rows, string(scratch[:len(key)]), strings.compare)
}

@(private)
path_index :: proc(rows: []$Row, key: string, $compare: proc "contextless" (string, string) -> int) -> (int, bool) {
	lo, hi := 0, len(rows)
	for lo < hi {
		mid := int(uint(lo+hi) >> 1)
		name := rows[mid].path
		d := compare(name, key)
		if d == 0 { return mid, true }
		if d < 0 { lo = mid+1 } else { hi = mid }
	}
	return lo, false
}
