#+test
package containerfs

import "core:testing"

@(test)
path_search_at_scratch_boundary :: proc(t: ^testing.T) {
	for n in ([4]int{255, 256, 257, 1024}) {
		key: [1024]byte
		query: [1026]byte
		query[0], query[1] = '/', '\\'
		for i in 0..<n { key[i], query[i+2] = 'm', 'M' }
		key[12], query[14] = '/', '\\'
		name := string(key[:n])
		raw := string(query[:n+2])
		rows := [3]Record{{path = "a"}, {path = name}, {path = "z"}}
		nodes := [3]Node{{path = "a"}, {path = name}, {path = "z"}}
		i, hit := search_path(rows[:], raw, .Archive)
		testing.expect(t, hit && i == 1)
		j, edited := search_path(nodes[:], raw, .Archive)
		testing.expect(t, edited && j == 1)
		k, exact := search_path(rows[:], raw, .Exact)
		testing.expect(t, !exact && k == 0)
		// A final-byte difference must change the insertion point even in the fallback.
		query[n+1] = 'N'
		pos, found := search_path(nodes[:], raw, .Archive)
		testing.expect(t, !found && pos == 2)
	}
}

@(test)
archive_prefix_misses_preserve_insertion_order :: proc(t: ^testing.T) {
	rows := [2]Node{{path = "middle"}, {path = "next"}}
	for path, expected in ([3]string{"/A", "MOUSE", "\\Z"}) {
		pos, found := search_path(rows[:], path, .Archive)
		testing.expect(t, !found && pos == expected)
	}
	empty, found := search_path(rows[:0], "abc", .Archive)
	testing.expect(t, !found && empty == 0)
}
