package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

FS_ALIASES :: []string{
	"read_at", "write_at", "read_full_at", "read_file", "write_file",
	"read_ranges_at", "write_ranges_at", "handle_read", "handle_write",
	"async_read_at", "async_write_at",
}

// Checks that every subpackage alias row is `Name :: w.Target` for a root symbol.
aliases :: proc() -> int {
	symbols: map[string]bool
	for path in files_in(repo_root, suffix = ".odin") {
		if !strings.has_suffix(path, "_test.odin") {
			add_root_symbols(&symbols, read_text(path))
		}
	}

	errors: [dynamic]string
	packages := 0
	for entry in list_dir(repo_root) {
		path := repo(entry.name, "aliases.odin")
		if !os.is_file(path) {
			continue
		}
		packages += 1
		rows := check_alias_file(path, read_text(path), symbols, &errors)
		fmt.printfln("%s: %d alias rows", entry.name, len(rows))
		if entry.name == "files" {
			for name in FS_ALIASES {
				if !slice.contains(rows, name) {
					append(&errors, fmt.aprintf("%s: missing FS alias %s", path, name))
				}
			}
		}
	}
	if packages == 0 {
		append(&errors, fmt.aprintf("%s: no subpackage alias files found", repo_root))
	}
	for error in errors {
		fmt.eprintln(error)
	}
	return 1 if len(errors) > 0 else 0
}

// Adds every `name ::`, and the unindented variables `name :=` and `name: Type`.
add_root_symbols :: proc(symbols: ^map[string]bool, text: string) {
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		code := strings.trim_left(line, " \t")
		name, after := split_identifier(code)
		if name == "" {
			continue
		}
		indented := len(code) != len(line)
		if strings.has_prefix(after, "::") || (!indented && strings.has_prefix(after, ":")) {
			symbols[name] = true
		}
	}
}

check_alias_file :: proc(path, text: string, symbols: map[string]bool, errors: ^[dynamic]string) -> []string {
	rows: [dynamic]string
	first_line_of: map[string]int
	rest, number := text, 0
	for raw in strings.split_lines_iterator(&rest) {
		number += 1
		line := strings.trim_space(raw)
		if line == "" || line == `import w ".."` || strings.has_prefix(line, "//") || strings.has_prefix(line, "package ") {
			continue
		}
		alias, target, ok := parse_alias(line)
		if !ok {
			append(errors, fmt.aprintf("%s:%d: not a direct alias row: %s", path, number, line))
			continue
		}
		if first, seen := first_line_of[alias]; seen {
			append(errors, fmt.aprintf("%s:%d: duplicate alias %s (first at line %d)", path, number, alias, first))
		}
		first_line_of[alias] = number
		if target not_in symbols {
			append(errors, fmt.aprintf("%s:%d: root has no symbol %s", path, number, target))
		}
		append(&rows, alias)
	}
	return rows[:]
}

parse_alias :: proc(line: string) -> (alias, target: string, ok: bool) {
	after: string
	alias, after = split_identifier(line)
	if alias == "" || !strings.has_prefix(after, "::") {
		return
	}
	after = strings.trim_left_space(after[2:])
	if !strings.has_prefix(after, "w.") {
		return
	}
	target, after = split_identifier(after[2:])
	return alias, target, target != "" && after == ""
}

// Splits a leading identifier from the rest, without the blanks between them.
split_identifier :: proc(text: string) -> (name, rest: string) {
	end := 0
	for end < len(text) {
		switch text[end] {
		case 'A'..='Z', 'a'..='z', '_':
		case '0'..='9':
			if end == 0 {
				return "", text
			}
		case:
			return text[:end], strings.trim_left(text[end:], " \t")
		}
		end += 1
	}
	return text, ""
}
