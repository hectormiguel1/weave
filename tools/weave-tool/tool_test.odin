#+test
package main

import "core:flags"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

_ :: posix // unused on Windows
_ :: time

@(private = "file")
test_dir :: proc(t: ^testing.T) -> string {
	dir, err := os.make_directory_temp("", "weave-tool-test-*", context.allocator)
	testing.expect_value(t, err, nil)
	return dir
}

@(test)
alias_rows :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	good := [][3]string{
		{"read_at :: w.read_at", "read_at", "read_at"},
		{"File\t::  w.Async_File", "File", "Async_File"},
		{"x1::w.y_2", "x1", "y_2"},
	}
	for row in good {
		alias, target, ok := parse_alias(row[0])
		testing.expectf(t, ok && alias == row[1] && target == row[2], "%s -> %s %s %v", row[0], alias, target, ok)
	}
	for row in ([]string{"", "a :: b", "a := w.b", "a :: w.b()", "a :: w.b // note", "1a :: w.b", "a :: w.", "a b :: w.c", "a :: proc() {}"}) {
		_, _, ok := parse_alias(row)
		testing.expectf(t, !ok, "accepted: %s", row)
	}
}

@(test)
alias_symbols_and_errors :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	symbols: map[string]bool
	add_root_symbols(&symbols, "Error :: enum {\n\tNone,\n}\ntable: [4]int\ncount := 1\nwhen X {\n\tnested :: 1\n\tlocal := 2\n\tfield: int\n}\n")
	for name in ([]string{"Error", "table", "count", "nested"}) {
		testing.expectf(t, name in symbols, "missing %s", name)
	}
	for name in ([]string{"None", "local", "field", "when"}) {
		testing.expectf(t, name not_in symbols, "unexpected %s", name)
	}

	errors: [dynamic]string
	text := "package files\n\nimport w \"..\"\n// note\nA :: w.Error\nA :: w.count\nB :: w.gone\nC :: 3\r\n"
	rows := check_alias_file("p", text, symbols, &errors)
	testing.expect_value(t, len(rows), 3)
	testing.expect_value(t, strings.join(errors[:], "|"),
		"p:6: duplicate alias A (first at line 5)|p:7: root has no symbol gone|p:8: not a direct alias row: C :: 3")
}

@(test)
tree_hash_and_copy :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir := test_dir(t)
	defer os.remove_all(dir)
	src, dst := join(dir, "src"), join(dir, "dst")
	for path in ([]string{"a.txt", "b/c.txt", "b/.tools/kept", ".git/skipped", ".tools/skipped"}) {
		make_dir(os.dir(join(src, path)))
		write_text(join(src, path), path)
	}
	testing.expect_value(t, strings.join(tree_files(src), " "), "a.txt b/.tools/kept b/c.txt")

	// Same digest as: find . -type f ... | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum
	lines := strings.builder_make()
	for path in ([]string{"a.txt", "b/.tools/kept", "b/c.txt"}) {
		fmt.sbprintf(&lines, "%s  ./%s\n", sha256_hex(path), path)
	}
	before := tree_hash(src)
	testing.expect_value(t, before, sha256_hex(strings.to_string(lines)))

	copy_tree(src, dst)
	testing.expect_value(t, tree_hash(dst), before)
	testing.expect(t, !os.exists(join(dst, ".git")) && !os.exists(join(dst, ".tools")))
	when ODIN_OS != .Windows {
		testing.expect_value(t, os.symlink("b", join(src, "b_link")), nil)
		testing.expect_value(t, tree_hash(src), before)
		dst2 := join(dir, "dst2")
		copy_tree(src, dst2)
		target, link_err := os.read_link(join(dst2, "b_link"), context.allocator)
		testing.expect(t, link_err == nil && target == "b")
	}
	write_text(join(dst, "a.txt"), "changed")
	testing.expect(t, tree_hash(dst) != before)
	testing.expect_value(t, sha256_hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
}

@(test)
statistics_and_formatting :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	testing.expect_value(t, median({3, 1, 2}), 2)
	testing.expect_value(t, median({4, 1, 3, 2}), 2.5)
	testing.expect(t, math.is_nan(median({})))
	// Values from Python's statistics.quantiles(data, n=4).
	q1, q3 := quartiles({1, 2, 3, 4, 5, 6, 7})
	testing.expect(t, q1 == 2 && q3 == 6)
	q1, q3 = quartiles({1, 2})
	testing.expect(t, q1 == 0.75 && q3 == 2.25)
	testing.expect_value(t, commas(1234567.8), "1,234,568")
	testing.expect_value(t, commas(999), "999")

	rows := records("SETUP,x=1\nRESULT,rep=0,ns=12\nRESULTS,ns=9\nRESULT,rep=1,ns=15\n", "RESULT")
	testing.expect_value(t, len(rows), 2)
	testing.expect_value(t, rows[1]["ns"], "15")
	testing.expect_value(t, strings.join(pass_order({"a", "b", "c"}, 0), ""), "abc")
	testing.expect_value(t, strings.join(pass_order({"a", "b", "c"}, 1), ""), "acb")
	testing.expect_value(t, strings.join(pass_order({"a", "b", "c"}, 2), ""), "cab")
}

@(test)
cli_arguments :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator

	// root command dispatch
	cmd, name, rest, rerr := parse_root_args({"check-windows", "--strict-run"})
	testing.expect(t, rerr == nil && cmd == .check_windows && name == "check-windows" && len(rest) == 1 && rest[0] == "--strict-run")
	cmd, name, rest, rerr = parse_root_args({"--command=bench-io", "a", "b"})
	testing.expect(t, rerr == nil && cmd == .bench_io && name == "bench-io" && len(rest) == 2)
	cmd, name, rest, rerr = parse_root_args({"help"})
	testing.expect(t, rerr == nil && cmd == .help && name == "help" && len(rest) == 0)
	_, _, _, rerr = parse_root_args({"--help"})
	_, is_help := rerr.(flags.Help_Request)
	testing.expect(t, is_help)
	_, _, _, rerr = parse_root_args({"-h"})
	_, is_help = rerr.(flags.Help_Request)
	testing.expect(t, is_help)
	for bad in ([][]string{{}, {"bogus"}, {"check_windows"}, {"--unknown"}}) {
		_, _, _, rerr = parse_root_args(bad)
		testing.expectf(t, rerr != nil, "root accepted: %v", bad)
	}

	// bench-io
	io_args, err := parse_io_args({"old", "new"})
	testing.expect(t, err == nil && io_args == {"old", "new", 8})
	io_args, err = parse_io_args({"--pairs", "12", "old", "new"})
	testing.expect(t, err == nil && io_args == {"old", "new", 12})
	io_args, err = parse_io_args({"old", "new", "--pairs=3"})
	testing.expect(t, err == nil && io_args.pairs == 3)
	_, err = parse_io_args({"--help"})
	_, is_help = err.(flags.Help_Request)
	testing.expect(t, is_help)
	for bad in ([][]string{{}, {"old"}, {"a", "b", "c"}, {"a", "b", "--pairs"}, {"a", "b", "--pairs", "0"}, {"a", "b", "--pairs=x"}, {"a", "b", "--other"}}) {
		_, err = parse_io_args(bad)
		testing.expectf(t, err != nil, "bench-io accepted: %v", bad)
	}

	// bench-vfs
	vfs_args, vfs_err := parse_vfs_args({})
	testing.expect(t, vfs_err == nil && vfs_args.samples == 7)
	vfs_args, vfs_err = parse_vfs_args({"5"})
	testing.expect(t, vfs_err == nil && vfs_args.samples == 5)
	_, vfs_err = parse_vfs_args({"-h"})
	_, is_help = vfs_err.(flags.Help_Request)
	testing.expect(t, is_help)
	for bad in ([][]string{{"0"}, {"-1"}, {"x"}, {"1", "2"}, {"--bad"}}) {
		_, vfs_err = parse_vfs_args(bad)
		testing.expectf(t, vfs_err != nil, "bench-vfs accepted: %v", bad)
	}

	// check-windows
	win_args, win_err := parse_windows_args({})
	testing.expect(t, win_err == nil && win_args == {})
	win_args, win_err = parse_windows_args({"--strict-run", "--build-only"})
	testing.expect(t, win_err == nil && win_args.strict_run && win_args.build_only && !win_args.check_only)
	_, win_err = parse_windows_args({"--help"})
	_, is_help = win_err.(flags.Help_Request)
	testing.expect(t, is_help)
	for bad in ([][]string{{"--build-only", "--check-only"}, {"--unknown"}, {"extra"}}) {
		_, win_err = parse_windows_args(bad)
		testing.expectf(t, win_err != nil, "check-windows accepted: %v", bad)
	}

	// check-arm64 & No_Args
	arm: Arm64_Args
	testing.expect(t, flags.parse(&arm, {"--install-emulator"}, .Unix) == nil && arm.install_emulator)
	_, is_help = flags.parse(&arm, {"--help"}, .Unix).(flags.Help_Request)
	testing.expect(t, is_help)
	testing.expect(t, flags.parse(&arm, {"--bad"}, .Unix) != nil)
	no: No_Args
	testing.expect(t, flags.parse(&no, {}, .Unix) == nil)
	_, is_help = flags.parse(&no, {"--help"}, .Unix).(flags.Help_Request)
	testing.expect(t, is_help)
	testing.expect(t, flags.parse(&no, {"extra"}, .Unix) != nil)

	// nasm
	n, nerr := parse_nasm_args({"--install"})
	testing.expect(t, nerr == nil && n.install && !n.which && len(n.overflow) == 0)
	n, nerr = parse_nasm_args({"--which"})
	testing.expect(t, nerr == nil && !n.install && n.which && len(n.overflow) == 0)
	n, nerr = parse_nasm_args({"--", "odin", "build", "-o:speed"})
	testing.expect(t, nerr == nil && strings.join(n.overflow[:], " ") == "odin build -o:speed")
	n, nerr = parse_nasm_args({"--", "odin", "--help"})
	testing.expect(t, nerr == nil && strings.join(n.overflow[:], " ") == "odin --help")
	n, nerr = parse_nasm_args({"odin", "build", "-o:speed"})
	testing.expect(t, nerr == nil && strings.join(n.overflow[:], " ") == "odin build -o:speed")
	n, nerr = parse_nasm_args({"odin", "--help"})
	testing.expect(t, nerr == nil && strings.join(n.overflow[:], " ") == "odin --help")
	_, nerr = parse_nasm_args({"--help"})
	_, is_help = nerr.(flags.Help_Request)
	testing.expect(t, is_help)
	for bad in ([][]string{{}, {"--"}, {"--install", "--which"}, {"--install", "--", "echo", "hi"}, {"--unknown"}}) {
		_, nerr = parse_nasm_args(bad)
		testing.expectf(t, nerr != nil, "nasm accepted: %v", bad)
	}
}

@(test)
step_results :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	good := "Finished 12 tests in 3ms. All tests were successful.\n"
	testing.expect(t, tests_passed(good))
	testing.expect(t, tests_passed("Finished 1 test in 3ms. The test was successful."))
	testing.expect(t, !tests_passed("Finished 0 tests in 3ms. All tests were successful."))
	testing.expect(t, !tests_passed("Finished 2 tests in 3ms. 1 test failed."))

	testing.expect_value(t, step_problem(0, 5, "", .Exit, ""), "")
	testing.expect_value(t, step_problem(3, 5, good, .Tests, ""), "exit 3")
	testing.expect_value(t, step_problem(TIMED_OUT, 5, good, .Tests, ""), "timed out after 5s")
	testing.expect_value(t, step_problem(0, 5, "crashed", .Tests, ""), "no successful test summary")
	testing.expect_value(t, step_problem(0, 5, good, .Tests, ""), "")
	testing.expect_value(t, step_problem(0, 5, " \n", .Output, ""), "no output")
	testing.expect_value(t, step_problem(0, 5, "hi", .Output, "hello"), "output lacks 'hello'")
	testing.expect_value(t, tail("1\n2\n3\n", 2), "2\n3")
	testing.expect_value(t, log_name("arm64 run a/b (qemu)"), "arm64_run_a_b__qemu_.log")
	testing.expect_value(t, parse_version("./odin version dev-2026-12-nightly:709b1cf\n"), "dev-2026-12-nightly:709b1cf")
}

@(test)
tool_output_parsing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	mirrors := parse_mirrors("# Server = https://no\nServer = https://a/$repo/os/$arch/\nServer = http://plain/$repo\n Server=https://b\n")
	testing.expect_value(t, strings.join(mirrors, " "), "https://a/extra/os/x86_64 https://b")
	entry := "%FILENAME%\nnasm-3.01-1-x86_64.pkg.tar.zst\n\n%NAME%\nnasm\n"
	testing.expect_value(t, database_field(entry, "NAME"), "nasm")
	testing.expect_value(t, database_field(entry, "SHA256SUM"), "")
	testing.expect(t, is_package_file(database_field(entry, "FILENAME"), "nasm-"))
	testing.expect(t, !is_package_file("nasm-../x-x86_64.pkg.tar.zst", "nasm-"))
	testing.expect(t, !is_package_file("other-1-x86_64.pkg.tar.zst", "nasm-"))

	testing.expect_value(t, zig_lib_dir(".{\n    .zig_exe = \"/z\",\n    .lib_dir = \"/usr/lib/zig\",\n}"), "/usr/lib/zig")
	testing.expect_value(t, macho_arch({0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1}), "arm64")
	testing.expect_value(t, macho_arch({0xcf, 0xfa, 0xed, 0xfe, 0x07, 0, 0, 1}), "x86_64")
	testing.expect_value(t, macho_arch({0x7f, 'E', 'L', 'F', 2, 1, 1, 0}), "")
	testing.expect(t, has_in_order("msr fpcr, x1", {"msr", "fpcr"}) && !has_in_order("fpcr msr", {"msr", "fpcr"}))
}

when ODIN_OS == .Windows {
	@(test)
	run_exit_codes_and_timeout :: proc(t: ^testing.T) {
		context.allocator = context.temp_allocator
		testing.expect_value(t, run({"cmd.exe", "/c", "exit 7"}, 10), 7)
		testing.expect_value(t, run({"weave-tool-no-such-program"}, 10), NOT_STARTED)
		start := time.tick_now()
		testing.expect_value(t, run({"cmd.exe", "/c", "ping -n 60 127.0.0.1"}, 1), TIMED_OUT)
		testing.expect(t, time.tick_since(start) < 20 * time.Second)
	}
} else {
	@(test)
	run_reports_exit_codes :: proc(t: ^testing.T) {
		context.allocator = context.temp_allocator
		testing.expect_value(t, run({"sh", "-c", "exit 7"}, 10), 7)
		testing.expect_value(t, run({"sh", "-c", "kill -9 $$"}, 10), 137)
		testing.expect_value(t, run({"weave-tool-no-such-program"}, 10), NOT_STARTED)
		testing.expect_value(t, run({"sh", "-c", "test \"$(pwd -P)\" = /"}, 10, "/"), 0)
	}

	@(test)
	run_timeout_kills_descendants :: proc(t: ^testing.T) {
		context.allocator = context.temp_allocator
		dir := test_dir(t)
		defer os.remove_all(dir)
		path := join(dir, "pid")
		start := time.tick_now()
		testing.expect_value(t, run({"sh", "-c", "sleep 60 & echo $! > \"$1\"; wait", "sh", path}, 1), TIMED_OUT)
		testing.expect(t, time.tick_since(start) < 8 * time.Second)

		child := posix.pid_t(number(first_line(read_text(path))))
		alive := true
		for _ in 0..<200 {
			alive = posix.kill(child, .NONE) == .OK
			if !alive {
				break
			}
			time.sleep(10 * time.Millisecond)
		}
		testing.expect(t, !alive, "a descendant outlived the timeout")
	}
}
