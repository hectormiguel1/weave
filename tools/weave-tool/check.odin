package main

// T_CHECK, T_BUILD, T_EXAMPLE (120), T_TEST_DEBUG, T_TEST_SPEED (300): seconds per step.

import "core:fmt"
import "core:os"
import "core:slice"

// Checks a private snapshot, so edits made during the run cannot mix into the results.
check :: proc() -> int {
	t_check, t_build, t_example := env_int("T_CHECK", 120), env_int("T_BUILD", 120), env_int("T_EXAMPLE", 120)
	odin := verify_compiler()
	print_nasm(use_nasm())

	src, out := scratch("src"), scratch("out")
	make_dir(out)
	live := snapshot(src)

	step("check .", t_check, src, {odin, "check", ".", "-no-entry-point"})
	// Object mode writes one weave-<package>-<file>.o per file next to -out.
	if step("build object", t_build, src, {odin, "build", ".", "-build-mode:obj", "-no-entry-point", out_flag(out, "weave.o")}) &&
	   len(files_in(out, "weave-", ".o")) == 0 {
		fail("build object output", fmt.tprintf("no weave-*.o in %s", out))
	}

	test_profiles(odin, src, out, "test", ".", .Optional_Tests)
	for pkg in ([]string{"tests/consumer", "tests/host_loop", "archivefs"}) {
		test_profiles(odin, src, out, fmt.tprintf("consumer %s", os.base(pkg)), pkg, .Tests)
	}
	test_profiles(odin, src, out, "containerfs", "containerfs", .Tests)
	test_profiles(odin, src, out, "abi test", "tests/abi", .Tests, "-define:ODIN_TEST_THREADS=1")

	if env("WEAVE_SKIP_EXAMPLES") == "1" {
		skip("examples", "WEAVE_SKIP_EXAMPLES=1")
	} else {
		names := example_names(src)
		if len(names) == 0 {
			skip("examples", "no subdirectories with .odin files")
		}
		for name in names {
			dir := join(src, "examples", name)
			step(fmt.tprintf("example check %s", name), t_example, dir, {odin, "check", "."})
			step(fmt.tprintf("example build %s", name), t_example, dir, {odin, "build", ".", out_flag(out, fmt.tprintf("example_%s", name))})
		}
	}

	report_live_tree(live)
	return summarize()
}

print_nasm :: proc(path: string) {
	fmt.printfln("nasm:     %s (%s)", path, nasm_banner(path))
}

out_flag :: proc(dir, name: string) -> string {
	return fmt.tprintf("-out:%s", join(dir, name))
}

// Runs one package's tests in debug and speed mode.
test_profiles :: proc(odin, src, out, label, pkg: string, expect: Expect, flags: ..string) {
	if !os.is_directory(join(src, pkg)) {
		die("required test package missing: %s", pkg)
	}
	for mode in ([]string{"debug", "speed"}) {
		name := fmt.tprintf("%s %s", label, mode)
		cmd := []string{odin, "test", pkg, "-debug" if mode == "debug" else "-o:speed", out_flag(out, fmt.tprintf("%s%s", name, EXE))}
		seconds := env_int("T_TEST_DEBUG" if mode == "debug" else "T_TEST_SPEED", 300)
		step(name, seconds, src, slice.concatenate([][]string{cmd, flags}), expect)
	}
}
