// Local build, check and benchmark commands for Weave.
//
//	odin run tools/weave-tool -- <command> [args...]
//
// Exit status: 0 pass, 1 failed step, 2 setup or usage error.
package main

import "core:flags"
import "core:fmt"
import "core:mem/virtual"
import "core:os"

USAGE :: `Usage: odin run tools/weave-tool -- <command> [args...]

Checks:
  aliases                            subpackage alias rows against the root package
  check                              pinned compiler, build, tests and examples
  stress                             repeated test runs (STRESS_RUNS, STRESS_TIMEOUT)
  check-arm64 [--install-emulator]   linux_arm64 assembly, build and qemu runs
  check-darwin                       darwin_arm64 and darwin_amd64 build and link
  check-windows [--strict-run | --build-only | --check-only]
                                     windows_amd64: native on Windows, Wine elsewhere

Benchmarks:
  bench-vfs [samples]                benchmarks/vfs medians (default 7 samples)
  bench-io <before> <after> [--pairs N]
                                     compare two benchmarks/io builds (default 8 pairs)
  bench-random-io                    benchmarks/random_io (PASSES, REPS, OPS, VARIANTS)
  bench-scaling                      benchmarks/scaling (REPS, SAMPLES, JOBS, AFFINITY, OUT_DIR)

Tools:
  nasm --install                     unpack a verified NASM into .tools/
  nasm --which                       print the NASM that would be used
  nasm [--] <command> [args...]      run a command with NASM on PATH
  help                               this text

Environment:
  WEAVE_ODIN              pinned compiler (default $HOME/Development/SDK/Odin/odin; PATH on Windows)
  WEAVE_SKIP_EXAMPLES=1   skip examples/
  T_*                     seconds per step, listed at the top of each command's source file
`

main :: proc() {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		die("out of memory")
	}
	context.allocator = virtual.arena_allocator(&arena)

	repo_root = absolute(#directory + "/../..")
	catch_interrupts()

	if len(os.args) < 2 {
		fmt.eprint(USAGE)
		quit(2)
	}
	command_name = os.args[1]
	args := os.args[2:]

	code: int
	switch command_name {
	case "nasm":          code = nasm(args)
	case "check-arm64":   code = check_arm64(args)
	case "check-windows": code = check_windows(args)
	case "bench-vfs":     code = bench_vfs(args)
	case "bench-io":      code = bench_io(args)
	case "aliases":         no_args(args); code = aliases()
	case "check":           no_args(args); code = check()
	case "stress":          no_args(args); code = stress()
	case "check-darwin":    no_args(args); code = check_darwin()
	case "bench-random-io": no_args(args); code = bench_random_io()
	case "bench-scaling":   no_args(args); code = bench_scaling()
	case "help", "-h", "--help":
		fmt.print(USAGE)
	case:
		die("unknown command: %s (see: help)", command_name)
	}
	quit(code)
}

No_Args :: struct {}

handle_flag_error :: proc($T: typeid, err: flags.Error) -> ! {
	program := fmt.tprintf("weave-tool %s", command_name)
	flags.print_errors(T, err, program, .Unix)
	_, is_help := err.(flags.Help_Request)
	quit(0 if is_help else 2)
}

parse_flags :: proc(opts: ^$T, args: []string) {
	if err := flags.parse(opts, args, .Unix); err != nil {
		handle_flag_error(T, err)
	}
}

no_args :: proc(args: []string) {
	opts: No_Args
	parse_flags(&opts, args)
}
