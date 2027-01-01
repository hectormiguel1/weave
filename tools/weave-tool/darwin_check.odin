package main

// Darwin checks. Odin cannot cross-link to Darwin, so it only writes objects here and this
// command assembles the .asm files and links. A Linux host links with ld64.lld against a
// libSystem.tbd. A Darwin host links with clang and the macOS SDK, and runs matching tests.
//
//	WEAVE_DARWIN_TARGETS    subset of "darwin_arm64 darwin_amd64"
//	WEAVE_LIBSYSTEM_TBD     libSystem.tbd on Linux (default: from `zig env`)
//	WEAVE_SKIP_EXAMPLES=1   skip examples/
//	WEAVE_DARWIN_KEEP=1     keep the work directory
//	T_CHECK (120), T_BUILD, T_TEST, T_RUN, T_EXAMPLE (300)

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

DARWIN_MIN_OS      :: "11.0"
DARWIN_HOST_TARGET :: "darwin_arm64" when ODIN_ARCH == .arm64 else "darwin_amd64"
LINUX_EXAMPLES     :: []string{"bench", "idle_clients"}

Darwin :: struct {
	odin, src:    string,
	target, arch: string, // darwin_arm64, arm64
	sysroot:      string, // macOS SDK, or a directory holding only libSystem.tbd
	root_objects: []string, // assembled root package .asm files
}

check_darwin :: proc() -> int {
	if ODIN_OS == .Windows {
		die("check-darwin needs a Linux or Darwin host")
	}
	t_check, t_build := env_int("T_CHECK", 120), env_int("T_BUILD", 300)
	t_test, t_example := env_int("T_TEST", 300), env_int("T_EXAMPLE", 300)
	targets := strings.fields(env("WEAVE_DARWIN_TARGETS", "darwin_arm64 darwin_amd64"))
	for target in targets {
		if darwin_arch(target) == "" {
			die("unknown target in WEAVE_DARWIN_TARGETS: %s", target)
		}
	}
	keep_work = env("WEAVE_DARWIN_KEEP") == "1"

	d: Darwin
	d.odin = verify_compiler()
	require_programs("clang")
	d.sysroot = darwin_sysroot()
	if slice.contains(targets, "darwin_amd64") {
		print_nasm(use_nasm())
	}
	d.src = scratch("src")
	live := snapshot(d.src)
	if keep_work {
		fmt.printfln("kept work dir: %s", work_dir)
	}

	for target in targets {
		d.target, d.arch = target, darwin_arch(target)
		flag := fmt.tprintf("-target:%s", target)
		out := scratch("out", target)
		root := join(out, "root_obj")
		make_dir(root)

		step(fmt.tprintf("%s root check", target), t_check, d.src, {d.odin, "check", ".", "-no-entry-point", flag})
		if step(fmt.tprintf("%s root build object", target), t_build, d.src,
			{d.odin, "build", ".", "-build-mode:obj", "-no-entry-point", flag, out_flag(root, "weave.o")}) {
			objects := files_in(root, "weave-", ".o")
			if len(objects) == 0 || !is_macho(objects[0], d.arch) {
				fail(fmt.tprintf("%s root object output", target), fmt.tprintf("no %s Mach-O weave-*.o", d.arch))
			}
		}
		d.root_objects = darwin_assemble(d, ".", join(out, "root_asm"))

		for pkg in ([]string{".", "tests/consumer", "tests/host_loop", "tests/abi_darwin", "containerfs", "archivefs"}) {
			name := "root" if pkg == "." else os.base(pkg)
			if len(files_in(join(d.src, pkg), suffix = ".odin")) == 0 {
				fail(fmt.tprintf("%s %s test", target, name), "required package has no .odin files")
				continue
			}
			for mode in ([]string{"debug", "speed"}) {
				label := fmt.tprintf("%s %s test %s", target, name, mode)
				dir := join(out, fmt.tprintf("%s_%s", name, mode))
				make_dir(dir)
				cmd := [dynamic; 8]string{d.odin, "test", pkg, "-build-mode:obj", flag, "-debug" if mode == "debug" else "-o:speed", out_flag(dir, "t")}
				if pkg == "tests/abi_darwin" {
					append(&cmd, "-define:ODIN_TEST_THREADS=1")
				}
				if !step(fmt.tprintf("%s compile", label), t_test, d.src, cmd[:]) {
					continue
				}
				exe := join(dir, "test_exe")
				if darwin_link(d, label, pkg, dir, exe, t_test) && ODIN_OS == .Darwin && target == DARWIN_HOST_TARGET {
					step(fmt.tprintf("%s run", label), env_int("T_RUN", 300), d.src, {exe}, .Tests)
				}
			}
		}

		if env("WEAVE_SKIP_EXAMPLES") == "1" {
			skip(fmt.tprintf("%s examples", target), "WEAVE_SKIP_EXAMPLES=1")
			continue
		}
		for name in example_names(d.src) {
			if slice.contains(LINUX_EXAMPLES, name) {
				continue
			}
			label, pkg := fmt.tprintf("%s example %s", target, name), fmt.tprintf("examples/%s", name)
			dir := join(out, fmt.tprintf("example_%s", name))
			make_dir(dir)
			if step(fmt.tprintf("%s check", label), t_example, d.src, {d.odin, "check", pkg, flag}) &&
			   step(fmt.tprintf("%s compile", label), t_example, d.src, {d.odin, "build", pkg, "-build-mode:obj", flag, out_flag(dir, "x")}) {
				darwin_link(d, label, pkg, dir, join(dir, "example_exe"), t_example)
			}
		}
	}

	note := "" if ODIN_OS == .Darwin else " (linked for Darwin, not run on this host)"
	report_live_tree(live)
	return summarize(note)
}

// Name used by ld64 and the clang triple; "" for an unknown target.
darwin_arch :: proc(target: string) -> string {
	switch target {
	case "darwin_arm64": return "arm64"
	case "darwin_amd64": return "x86_64"
	}
	return ""
}

darwin_sysroot :: proc() -> string {
	if ODIN_OS == .Darwin {
		out, _, code := capture({"xcrun", "--sdk", "macosx", "--show-sdk-path"})
		sdk := strings.trim_space(out)
		if code != 0 || !os.is_directory(sdk) {
			die("xcrun cannot find the macOS SDK")
		}
		return sdk
	}
	require_programs("ld64.lld")
	tbd := env("WEAVE_LIBSYSTEM_TBD")
	if tbd == "" {
		out, _, _ := capture({"zig", "env"})
		tbd = join(zig_lib_dir(out), "libc/darwin/libSystem.tbd")
	}
	if !os.is_file(tbd) {
		die("no libSystem.tbd; set WEAVE_LIBSYSTEM_TBD=<path to libSystem.tbd>")
	}
	sysroot := repo(".tools/darwin-sysroot")
	make_dir(join(sysroot, "usr/lib"))
	if err := os.copy_file(join(sysroot, "usr/lib/libSystem.tbd"), tbd); err != nil {
		die("cannot copy %s: %v", tbd, err)
	}
	fmt.printfln("libSystem: %s (synthetic syslibroot: %s)", tbd, sysroot)
	return sysroot
}

// Reads `.lib_dir = "..."` from `zig env`.
zig_lib_dir :: proc(text: string) -> string {
	_, _, after := strings.partition(text, `.lib_dir = "`)
	path, _, _ := strings.partition(after, `"`)
	return path
}

clang_triple :: proc(arch: string) -> string {
	return fmt.tprintf("--target=%s-apple-macos%s", arch, strings.trim_suffix(DARWIN_MIN_OS, ".0"))
}

// Assembles the package's .asm files for the target. A failure is recorded as a step.
darwin_assemble :: proc(d: Darwin, pkg, out: string) -> []string {
	objects: [dynamic]string
	make_dir(out)
	suffix := fmt.tprintf("_%s.asm", d.target)
	for source in files_in(join(d.src, pkg), suffix = suffix) {
		object := join(out, fmt.tprintf("%s.o", os.base(source)))
		cmd := []string{"nasm", "-f", "macho64", "-o", object, source}
		if d.target == "darwin_arm64" {
			cmd = {"clang", clang_triple(d.arch), "-c", "-x", "assembler", source, "-o", object}
		}
		step(fmt.tprintf("%s assemble %s", d.target, os.base(source)), 60, d.src, cmd)
		append(&objects, object)
	}
	return objects[:]
}

// Links the objects in dir with the assembled root and package files, then checks the header.
darwin_link :: proc(d: Darwin, label, pkg, dir, exe: string, seconds: int) -> bool {
	objects := files_in(dir, suffix = ".o")
	if len(objects) == 0 {
		fail(label, fmt.tprintf("no objects to link in %s", dir))
		return false
	}
	package_objects := darwin_assemble(d, pkg, join(dir, "asm")) if pkg != "." else nil
	linker := []string{"ld64.lld", "-arch", d.arch, "-platform_version", "macos", DARWIN_MIN_OS, DARWIN_MIN_OS, "-syslibroot", d.sysroot, "-lSystem", "-o", exe}
	if ODIN_OS == .Darwin {
		linker = {"clang", clang_triple(d.arch), "-isysroot", d.sysroot, "-o", exe}
	}
	if !step(fmt.tprintf("%s link", label), seconds, d.src, slice.concatenate([][]string{linker, d.root_objects, package_objects, objects})) {
		return false
	}
	if !is_macho(exe, d.arch) {
		fail(label, fmt.tprintf("not a %s Mach-O file: %s", d.arch, exe))
		return false
	}
	return true
}

is_macho :: proc(path, arch: string) -> bool {
	file, err := os.open(path)
	if err != nil {
		return false
	}
	defer os.close(file)
	header: [8]byte
	if _, read_err := os.read_full(file, header[:]); read_err != nil {
		return false
	}
	return macho_arch(header) == arch
}

// Architecture of a little-endian 64-bit Mach-O header, or "".
macho_arch :: proc(header: [8]byte) -> string {
	header := header
	magic, _ := endian.get_u32(header[:4], .Little)
	cpu, _ := endian.get_u32(header[4:], .Little)
	if magic == 0xfeedfacf {
		switch cpu {
		case 0x0100000c: return "arm64"
		case 0x01000007: return "x86_64"
		}
	}
	return ""
}
