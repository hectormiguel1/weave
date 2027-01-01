package main

// Linux arm64 checks: assembly, type checks, builds, and runs under qemu-aarch64.
//
//	WEAVE_CLANG, WEAVE_OBJDUMP    clang and llvm-objdump
//	WEAVE_QEMU_AARCH64            default .tools/arm64/qemu/usr/bin/qemu-aarch64, then PATH
//	WEAVE_ARM64_SYSROOT           default .tools/arm64/sysroot/usr/aarch64-linux-gnu
//	WEAVE_ARM64_REQUIRE_RUN=1     a missing emulator or sysroot is a failure, not a skip
//	WEAVE_ARM64_ROOT_THREADS      test threads for the root package (4), see docs/ARM64.md
//	WEAVE_ARCH_MIRROR             one mirror for --install-emulator
//	T_CHECK, T_BUILD (120), T_TEST_BUILD, T_TEST_RUN, T_EXAMPLE, T_EXAMPLE_RUN (300)

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

ARM64_TARGET       :: "-target:linux_arm64"
ARM64_CLANG_TARGET :: "--target=aarch64-linux-gnu"
ARM64_QEMU         :: ".tools/arm64/qemu/usr/bin/qemu-aarch64"
ARM64_SYSROOT      :: ".tools/arm64/sysroot/usr/aarch64-linux-gnu"

// Instructions the fiber switch must contain, as words found in order on one line.
ARM64_INSTRUCTIONS :: [][]string{
	{"msr", "fpcr"}, {"msr", "fpsr"}, {"mrs", "fpcr"},
	{"stp", "x19, x20"}, {"ldp", "x19, x20"}, {"stp", "x29, x30"}, {"stp", "d8, d9"}, {"ldp", "d14, d15"},
	{"add", "sp, sp, #0xb0"}, {"blr", "x19"}, {"brk"}, {"adr", "x0"}, {"ret"},
}

Arm64_Args :: struct {
	install_emulator: bool `usage:"Install verified qemu-aarch64 and aarch64 sysroot into .tools/arm64."`,
}

check_arm64 :: proc(args: []string) -> int {
	opts: Arm64_Args
	parse_flags(&opts, args)
	if opts.install_emulator {
		install_arm64_emulator()
		return 0
	}
	t_check, t_build := env_int("T_CHECK", 120), env_int("T_BUILD", 120)
	t_test_build, t_test_run := env_int("T_TEST_BUILD", 300), env_int("T_TEST_RUN", 300)
	t_example, t_example_run := env_int("T_EXAMPLE", 300), env_int("T_EXAMPLE_RUN", 300)
	threads := env_int("WEAVE_ARM64_ROOT_THREADS", 4)

	odin := verify_compiler()
	qemu, has_qemu := find_program(env("WEAVE_QEMU_AARCH64", repo(ARM64_QEMU)))
	if !has_qemu && env("WEAVE_QEMU_AARCH64") == "" {
		qemu, has_qemu = find_program("qemu-aarch64")
	}
	sysroot := env("WEAVE_ARM64_SYSROOT", repo(ARM64_SYSROOT))
	has_sysroot := os.is_file(join(sysroot, "lib/libc.so.6"))
	fmt.printfln("emulator: %s\nsysroot:  %s", qemu if has_qemu else "none", sysroot if has_sysroot else "none")

	if problem := check_arm64_assembly(); problem == "" {
		pass("assembly (clang, disassembly, no relocations)")
	} else {
		fail("assembly", problem)
	}

	// The backend files alone, so unrelated edits cannot break these checks.
	subset, out, full := scratch("subset"), scratch("out"), scratch("src")
	make_dir(out)
	make_dir(subset)
	for file in ([]string{"fiber_posix.odin", "fiber_stack_posix.odin", "fiber_stack_linux.odin", "fiber_linux_arm64.asm"}) {
		if err := os.copy_file(join(subset, file), repo(file)); err != nil {
			die("subset copy failed: %s: %v", file, err)
		}
	}
	copy_tree(repo("tests/abi_arm64"), join(subset, "tests/abi_arm64"))
	step("arm64 check subset", t_check, subset, {odin, "check", ".", "-no-entry-point", ARM64_TARGET})
	step("arm64 build subset obj", t_build, subset,
		{odin, "build", ".", "-build-mode:obj", "-no-entry-point", ARM64_TARGET, out_flag(out, "fiber.o")})
	step("arm64 check tests/abi_arm64", t_check, subset, {odin, "check", "tests/abi_arm64", "-no-entry-point", ARM64_TARGET})

	snapshot(full)
	for pkg in ([]string{".", "containerfs", "archivefs"}) {
		step(fmt.tprintf("arm64 check %s", pkg), t_check, full, {odin, "check", pkg, "-no-entry-point", ARM64_TARGET})
	}
	examples := example_names(full)
	if len(examples) == 0 {
		skip("arm64 examples", "no subdirectories with .odin files")
	}
	for name in examples {
		step(fmt.tprintf("arm64 example check %s", name), t_example, join(full, "examples", name), {odin, "check", ".", ARM64_TARGET})
	}

	if !has_sysroot {
		skip_arm64_run("arm64 test and example builds", "needs the aarch64 sysroot; run --install-emulator")
		skip_arm64_run("arm64 test and example runs", "needs the aarch64 sysroot and qemu-aarch64; run --install-emulator")
		return summarize(" (run steps skipped; see SKIP lines)")
	}

	// -nodefaultlibs keeps clang from adding libgcc, which this sysroot lacks.
	lib := join(sysroot, "lib")
	link := []string{"-linker:lld", fmt.tprintf(
		"-extra-linker-flags:%s --sysroot=%s -nodefaultlibs -nostartfiles -L%s %s/Scrt1.o %s/crti.o %s/crtn.o",
		ARM64_CLANG_TARGET, sysroot, lib, lib, lib, lib,
	)}

	Suite :: struct { name, root, pkg, flag: string }
	suites := []Suite{
		{"abi", subset, "tests/abi_arm64", "-define:ODIN_TEST_THREADS=1"},
		{"root", full, ".", fmt.tprintf("-define:ODIN_TEST_THREADS=%d", threads)},
		{"containerfs", full, "containerfs", ""},
		{"archivefs", full, "archivefs", ""},
	}
	tests, programs: [dynamic]string
	for suite in suites {
		for mode in ([]string{"debug", "speed"}) {
			binary := fmt.tprintf("%s_test_%s", suite.name, mode)
			cmd := slice.concatenate([][]string{
				{odin, "build", suite.pkg, "-build-mode:test", ARM64_TARGET, "-debug" if mode == "debug" else "-o:speed", out_flag(out, binary)},
				link, {suite.flag} if suite.flag != "" else {},
			})
			if step(fmt.tprintf("arm64 %s test build %s", suite.name, mode), t_test_build, suite.root, cmd) {
				append(&tests, binary)
			}
		}
	}
	for name in examples {
		binary := fmt.tprintf("example_%s", name)
		cmd := slice.concatenate([][]string{{odin, "build", ".", ARM64_TARGET, out_flag(out, binary)}, link})
		if step(fmt.tprintf("arm64 example build %s", name), t_example, join(full, "examples", name), cmd) {
			append(&programs, binary)
		}
	}

	if !has_qemu {
		skip_arm64_run("arm64 test and example runs", "no qemu-aarch64; run --install-emulator or set WEAVE_QEMU_AARCH64")
		return summarize(" (run steps skipped; see SKIP lines)")
	}
	// capstone, which qemu loads, is next to it. env limits the variable to this process.
	library_path := fmt.tprintf("LD_LIBRARY_PATH=%s", join(os.dir(qemu), "../lib"))
	for binary in tests {
		step(fmt.tprintf("arm64 run %s (qemu)", binary), t_test_run, out,
			{"env", library_path, qemu, "-L", sysroot, join(out, binary)}, .Tests)
	}
	// read_pair opens these two files from its working directory.
	for file in ([]string{"odin-version.txt", "LICENSE"}) {
		if err := os.copy_file(join(out, file), join(full, file)); err != nil {
			die("cannot stage read_pair input %s: %v", file, err)
		}
	}
	for binary in programs {
		step(fmt.tprintf("arm64 run %s (qemu)", binary), t_example_run, out, {"env", library_path, qemu, "-L", sysroot, join(out, binary)})
	}
	return summarize()
}

skip_arm64_run :: proc(name, reason: string) {
	if env("WEAVE_ARM64_REQUIRE_RUN") == "1" {
		fail(name, reason)
	} else {
		skip(name, reason)
	}
}

// Assembles the switch and its test helpers. Returns "" or the problem found.
check_arm64_assembly :: proc() -> string {
	clang, objdump := env("WEAVE_CLANG", "clang"), env("WEAVE_OBJDUMP", "llvm-objdump")
	object := scratch("fiber_linux_arm64.o")
	sources := [][2]string{
		{repo("fiber_linux_arm64.asm"), object},
		{repo("tests/abi_arm64/abi_helpers_linux_arm64.asm"), scratch("abi_helpers_linux_arm64.o")},
	}
	for source in sources {
		if _, err, code := capture({clang, ARM64_CLANG_TARGET, "-c", source[0], "-o", source[1]}); code != 0 {
			return fmt.tprintf("clang exit %d: %s", code, tail(err, TAIL_LINES))
		}
	}
	disassembly, _, dis_code := capture({objdump, "-d", "--no-show-raw-insn", object})
	relocations, _, reloc_code := capture({objdump, "-r", object})
	if dis_code != 0 || reloc_code != 0 {
		return "llvm-objdump failed"
	}
	if !strings.contains(read_text(repo("fiber_posix.odin")), "FIBER_BOOTSTRAP_FRAME_SIZE :: 176") {
		return "fiber_posix.odin does not set a 176-byte bootstrap frame"
	}
	return arm64_disassembly_problem(disassembly, relocations)
}

arm64_disassembly_problem :: proc(disassembly, relocations: string) -> string {
	lines: [dynamic]string
	rest := strings.to_lower(disassembly)
	for line in strings.split_lines_iterator(&rest) {
		append(&lines, strings.join(strings.fields(line), " "))
	}
	has_frame := false
	for line in lines {
		has_frame ||= strings.has_suffix(line, "sub sp, sp, #0xb0")
	}
	if !has_frame {
		return "frame size instruction not found"
	}
	next: for words in ARM64_INSTRUCTIONS {
		for line in lines {
			if has_in_order(line, words) {
				continue next
			}
		}
		return fmt.tprintf("missing instruction: %s", strings.join(words, " "))
	}
	// A relocation means the switch depends on a symbol that was not resolved here.
	if strings.contains(relocations, "R_AARCH64") {
		return fmt.tprintf("unexpected relocation: %s", relocations)
	}
	return ""
}

has_in_order :: proc(line: string, words: []string) -> bool {
	rest := line
	for word in words {
		at := strings.index(rest, word)
		if at < 0 {
			return false
		}
		rest = rest[at + len(word):]
	}
	return true
}

install_arm64_emulator :: proc() {
	packages := open_arch_repository(env("WEAVE_ARCH_MIRROR"))
	install_arch_package(packages, "qemu-user", repo(".tools/arm64/qemu"))
	install_arch_package(packages, "capstone", repo(".tools/arm64/qemu")) // library used by qemu
	install_arch_package(packages, "aarch64-linux-gnu-glibc", repo(".tools/arm64/sysroot"))

	qemu := repo(ARM64_QEMU)
	library_path := fmt.tprintf("LD_LIBRARY_PATH=%s", repo(".tools/arm64/qemu/usr/lib"))
	version, _, code := capture({"env", library_path, qemu, "-version"})
	if code != 0 {
		die("qemu-aarch64 does not run after install: %s", qemu)
	}
	if !os.is_file(join(repo(ARM64_SYSROOT), "lib/libc.so.6")) {
		die("aarch64 libc missing after install")
	}
	fmt.printfln("installed: %s (%s)\nsysroot:   %s", qemu, first_line(version), repo(ARM64_SYSROOT))
}
