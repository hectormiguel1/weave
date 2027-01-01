package main

// Windows amd64 checks.
//
// On Windows: T_CHECK, T_BUILD, T_EXAMPLE (120), T_TEST_DEBUG, T_TEST_SPEED (300),
// T_EXAMPLE_RUN (60) and WEAVE_SKIP_EXAMPLES=1.
//
// Elsewhere: cross-builds with clang, LLD and a MinGW sysroot, and runs under Wine.
//
//	WEAVE_WINDOWS_CLANG           clang executable
//	WEAVE_WINDOWS_MINGW_USR       MinGW package usr root
//	WEAVE_WINDOWS_MINGW_SYSROOT   MinGW x86_64-w64-mingw32 directory
//	WEAVE_WINDOWS_GCC_LIB         MinGW GCC runtime library directory
//	WEAVE_WINDOWS_WINE            Wine executable
//	WEAVE_WINDOWS_WINEPREFIX      default .tools/windows/wineprefix
//	WEAVE_WINDOWS_T_CHECK (120), _T_BUILD (180), _T_TEST (300), _T_EXAMPLE (180)

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

WINDOWS_TARGET :: "-target:windows_amd64"
WINDOWS_TEST_PACKAGES :: []string{".", "containerfs", "archivefs", "tests/consumer", "tests/host_loop"}

WINDOWS_USAGE :: `Usage: check-windows [--strict-run | --build-only | --check-only]

  --strict-run   fail instead of skipping when Wine is missing
  --build-only   build and link, run nothing
  --check-only   type checks only; needs no MinGW

On Windows the command takes no options and runs every test and example.
`

check_windows :: proc(args: []string) -> int {
	strict, build_only, check_only: bool
	for arg in args {
		switch arg {
		case "--strict-run": strict = true
		case "--build-only": build_only = true
		case "--check-only": check_only = true
		case "-h", "--help":
			fmt.print(WINDOWS_USAGE)
			return 0
		case:
			die("unknown option: %s", arg)
		}
	}
	if check_only && build_only {
		die("--check-only and --build-only cannot be combined")
	}
	if ODIN_OS == .Windows {
		if len(args) > 0 {
			die("check-windows takes no options on Windows")
		}
		return check_windows_native()
	}
	return check_windows_cross(strict, build_only, check_only)
}

// ---- native -----------------------------------------------------------------

check_windows_native :: proc() -> int {
	arch := env("PROCESSOR_ARCHITEW6432", env("PROCESSOR_ARCHITECTURE"))
	if arch != "AMD64" {
		die("not amd64 (processor architecture '%s')", arch)
	}
	t_check, t_build := env_int("T_CHECK", 120), env_int("T_BUILD", 120)
	t_example, t_example_run := env_int("T_EXAMPLE", 120), env_int("T_EXAMPLE_RUN", 60)

	odin := verify_compiler()
	src, out := scratch("src"), scratch("out")
	make_dir(out)
	live := snapshot(src)

	step("check .", t_check, src, {odin, "check", ".", "-no-entry-point", WINDOWS_TARGET})
	if step("build object", t_build, src, {odin, "build", ".", "-build-mode:obj", "-no-entry-point", WINDOWS_TARGET, out_flag(out, "weave.obj")}) &&
	   len(files_in(out, "weave", ".obj")) == 0 && len(files_in(out, "weave", ".o")) == 0 {
		fail("build object output", fmt.tprintf("no weave*.obj in %s", out))
	}
	for pkg in WINDOWS_TEST_PACKAGES {
		test_profiles(odin, src, out, "test" if pkg == "." else os.base(pkg), pkg, .Tests, WINDOWS_TARGET)
	}

	if env("WEAVE_SKIP_EXAMPLES") == "1" {
		skip("examples", "WEAVE_SKIP_EXAMPLES=1")
	} else {
		for name in ([]string{"hello", "futures", "scopes", "service", "host_loop", "process", "virtual_files", "nested_pack", "compressed_pack"}) {
			dir := join(src, "examples", name)
			if !os.is_file(join(dir, "main.odin")) {
				fail(fmt.tprintf("example %s", name), "main.odin missing")
				continue
			}
			exe := join(out, fmt.tprintf("example_%s.exe", name))
			step(fmt.tprintf("example check %s", name), t_example, dir, {odin, "check", ".", WINDOWS_TARGET})
			if !step(fmt.tprintf("example build %s", name), t_example, dir, {odin, "build", ".", WINDOWS_TARGET, fmt.tprintf("-out:%s", exe)}) {
				continue
			}
			// The snapshot root is the working directory, because service reads README.md.
			text := "hello from argv" if name == "process" else ""
			step(fmt.tprintf("example run %s", name), t_example_run, src, {exe}, .Output, text)
			if name == "service" {
				step("example run service 2 workers", t_example_run, src, {exe, "2"}, .Output)
			}
		}
	}

	report_live_tree(live)
	return summarize()
}

// ---- cross build and Wine ---------------------------------------------------

Mingw :: struct {
	clang, sysroot, gcc_lib: string,
	support:                 string, // object with the symbols MSVC code expects
}

check_windows_cross :: proc(strict, build_only, check_only: bool) -> int {
	t_check, t_build := env_int("WEAVE_WINDOWS_T_CHECK", 120), env_int("WEAVE_WINDOWS_T_BUILD", 180)
	t_test, t_example := env_int("WEAVE_WINDOWS_T_TEST", 300), env_int("WEAVE_WINDOWS_T_EXAMPLE", 180)
	examples := []string{
		"hello", "futures", "scopes", "parallel", "host_loop", "ui_queue", "fan_in", "service",
		"process", "virtual_files", "nested_pack", "compressed_pack",
	}
	log_dir = repo(".tools/reports") // these logs outlive the run
	make_dir(log_dir)
	odin := verify_compiler()

	if !build_only {
		for pkg in WINDOWS_TEST_PACKAGES {
			step(fmt.tprintf("windows check %s", pkg), t_check, repo_root, {odin, "check", pkg, WINDOWS_TARGET, "-no-entry-point"})
		}
		for name in examples {
			pkg := fmt.tprintf("examples/%s", name)
			step(fmt.tprintf("windows check %s", pkg), t_check, repo_root, {odin, "check", pkg, WINDOWS_TARGET, "-no-entry-point"})
		}
	}
	if check_only {
		return summarize()
	}

	mingw := find_mingw()
	wine, has_wine := find_program(env("WEAVE_WINDOWS_WINE", "wine"))
	fmt.printfln("Wine:     %s", wine if has_wine else "unavailable")
	report := strings.builder_make()
	fmt.sbprintfln(&report, "Windows amd64 Wine validation %s\nCompiler: %s", utc_stamp(), odin)

	Program :: struct { label, action, pkg, mode: string }
	programs: [dynamic]Program
	for pkg in WINDOWS_TEST_PACKAGES {
		name := "root" if pkg == "." else strings.join(strings.split(pkg, "/"), "_")
		append(&programs, Program{fmt.tprintf("test-%s-debug", name), "test", pkg, "-debug"})
		append(&programs, Program{fmt.tprintf("test-%s-speed", name), "test", pkg, "-o:speed"})
	}
	for name in examples {
		append(&programs, Program{fmt.tprintf("example-%s", name), "build", fmt.tprintf("examples/%s", name), "-o:minimal"})
	}

	for p in programs {
		is_test := p.action == "test"
		dir := repo(".tools/windows/build/check", p.label)
		os.remove_all(dir)
		objects := join(dir, "obj")
		make_dir(objects)
		cmd := []string{
			odin, p.action, p.pkg, WINDOWS_TARGET, "-build-mode:obj", "-use-single-module", p.mode,
			out_flag(objects, fmt.tprintf("%s.obj", p.label)), "-define:ODIN_TEST_THREADS=1",
		}
		if !step(fmt.tprintf("windows build %s", p.label), t_build, repo_root, cmd if is_test else cmd[:len(cmd) - 1]) {
			continue
		}
		exe := join(dir, fmt.tprintf("%s.exe", p.label))
		if !mingw_link(mingw, p.label, files_in(objects, suffix = ".obj"), exe, t_build) {
			continue
		}

		name := fmt.tprintf("windows execute %s", p.label)
		switch {
		case build_only:
			skip(name, "--build-only")
		case !has_wine && strict:
			fail(name, "Wine unavailable; --strict-run")
		case !has_wine:
			skip(name, "Wine unavailable")
		case:
			overrides := "WINEDLLOVERRIDES=mscoree,mshtml="
			icu := join(os.dir(wine), "../lib/wine/icu/x86_64-windows")
			if p.pkg == "archivefs" && os.is_file(join(icu, "icuin68.dll")) {
				exe = forward_wine_icu(mingw.clang, icu, exe)
				overrides = "WINEDLLOVERRIDES=mscoree,mshtml=;icu=n"
			}
			prefix := env("WEAVE_WINDOWS_WINEPREFIX", repo(".tools/windows/wineprefix"))
			make_dir(prefix)
			step(name, t_test if is_test else t_example, repo_root,
				{"env", fmt.tprintf("WINEPREFIX=%s", prefix), "WINEDEBUG=-all", overrides, wine, exe},
				.Tests if is_test else .Exit)
			fmt.sbprintfln(&report, "\n===== %s =====\n%s\n%s", p.label, results[len(results) - 1], read_text(join(log_dir, log_name(name))))
		}
	}

	code := summarize()
	if build_only {
		fmt.println("Windows Wine report left unchanged.")
		return code
	}
	fmt.sbprintfln(&report, "\n===== summary =====\n%s", strings.join(results[:], "\n"))
	write_text(join(log_dir, "windows-wine.log"), strings.to_string(report))
	fmt.printfln("logs: %s", log_dir)
	return code
}

find_mingw :: proc() -> (m: Mingw) {
	usr := env("WEAVE_WINDOWS_MINGW_USR")
	if usr == "" {
		for candidate in ([]string{"/usr", "/usr/local"}) {
			if os.is_file(join(candidate, "x86_64-w64-mingw32/lib/libkernel32.a")) {
				usr = candidate
				break
			}
		}
	}
	if !os.is_directory(usr) {
		die("MinGW sysroot not found; set WEAVE_WINDOWS_MINGW_USR")
	}
	m.sysroot = env("WEAVE_WINDOWS_MINGW_SYSROOT", join(usr, "x86_64-w64-mingw32"))
	if !os.is_directory(join(m.sysroot, "lib")) {
		die("missing MinGW library directory: %s/lib", m.sysroot)
	}
	m.gcc_lib = env("WEAVE_WINDOWS_GCC_LIB")
	if m.gcc_lib == "" {
		// Debian installs -win32 and -posix variants. Prefer -win32, else take the first.
		for entry in list_dir(join(usr, "lib/gcc/x86_64-w64-mingw32")) {
			if entry.type == .Directory && (m.gcc_lib == "" || strings.has_suffix(entry.name, "-win32")) {
				m.gcc_lib = entry.fullpath
			}
		}
	}
	if !os.is_directory(m.gcc_lib) {
		die("missing MinGW GCC runtime library directory; set WEAVE_WINDOWS_GCC_LIB")
	}
	clang, ok := find_program(env("WEAVE_WINDOWS_CLANG", "clang"))
	if !ok {
		die("clang not found; set WEAVE_WINDOWS_CLANG")
	}
	m.clang = clang
	fmt.printfln("clang:    %s\nMinGW:    %s\nGCC libs: %s", m.clang, m.sysroot, m.gcc_lib)

	source := scratch("win-support.c")
	m.support = scratch("win-support.o")
	write_text(source, "int _fltused = 0;\n__asm__(\".text\\n.globl __chkstk\\n__chkstk:\\n jmp ___chkstk_ms\");\n")
	must({m.clang, "--target=x86_64-w64-windows-gnu", fmt.tprintf("--sysroot=%s", m.sysroot), "-O2", "-c", source, "-o", m.support},
		"failed to build the MinGW support object")
	return
}

mingw_link :: proc(m: Mingw, label: string, objects: []string, exe: string, seconds: int) -> bool {
	name := fmt.tprintf("windows link %s", label)
	if len(objects) == 0 {
		fail(name, "no COFF objects")
		return false
	}
	return step(name, seconds, repo_root, slice.concatenate([][]string{
		{m.clang, "--target=x86_64-w64-windows-gnu", fmt.tprintf("--sysroot=%s", m.sysroot), "-O2", "-fuse-ld=lld", fmt.tprintf("-L%s", m.gcc_lib), "-municode"},
		objects,
		{m.support, "-lbcrypt", "-lntdll", "-lsynchronization", "-lgdi32", "-lshell32", "-luser32", "-lws2_32", "-ldnsapi", "-lmswsock", "-licu", "-o", exe},
	}))
}

// Wine can ship ICU 68 next to a system icu.dll whose calendar exports abort. This puts an
// icu.dll that forwards the two timezone calls next to a copy of the program. The original
// program still imports the Windows system library. Returns the copy.
forward_wine_icu :: proc(clang, icu, exe: string) -> string {
	dir := join(os.dir(exe), "wine-icu")
	make_dir(dir)
	copied := join(dir, os.base(exe))
	err := os.copy_file(copied, exe)
	for name in ([]string{"icuin68.dll", "icuuc68.dll", "icudt68.dll"}) {
		if err == nil {
			err = os.copy_file(join(dir, name), join(icu, name))
		}
	}
	if err != nil {
		die("could not prepare Wine ICU: %v", err)
	}
	definitions, empty := join(dir, "icu.def"), join(dir, "empty.obj")
	write_text(definitions, `LIBRARY icu.dll
EXPORTS
ucal_getDefaultTimeZone=icuin68.ucal_getDefaultTimeZone_68
ucal_getWindowsTimeZoneID=icuin68.ucal_getWindowsTimeZoneID_68
`)
	must({clang, "--target=x86_64-w64-windows-gnu", "-x", "c", "-c", "/dev/null", "-o", empty}, "could not prepare Wine ICU")
	must({"lld-link", "/noentry", "/dll", "/machine:x64", fmt.tprintf("/def:%s", definitions), fmt.tprintf("/out:%s", join(dir, "icu.dll")), empty},
		"could not prepare Wine ICU")
	return copied
}
