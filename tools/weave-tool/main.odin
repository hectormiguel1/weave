// Local build, check and benchmark commands for Weave.
//
//	odin run tools/weave-tool -- <command> [args...]
//
// Exit status: 0 pass, 1 failed step, 2 setup or usage error.
package main

import "base:runtime"
import "core:flags"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:reflect"
import "core:strings"

Command :: enum {
	aliases,
	check,
	stress,
	check_arm64,
	check_darwin,
	check_windows,
	bench_vfs,
	bench_io,
	bench_random_io,
	bench_scaling,
	nasm,
	help,
}

Root_Args :: struct {
	command: Command `args:"pos=0,required" usage:"Command to run (pass '<command> --help' for command flags):
		aliases          subpackage alias rows against the root package
		check            pinned compiler, build, tests and examples
		stress           repeated test runs (STRESS_RUNS, STRESS_TIMEOUT)
		check-arm64      linux_arm64 assembly, build and qemu runs
		check-darwin     darwin_arm64 and darwin_amd64 build and link
		check-windows    windows_amd64: native on Windows, Wine elsewhere
		bench-vfs        benchmarks/vfs medians (default 7 samples)
		bench-io         compare two benchmarks/io builds (default 8 pairs)
		bench-random-io  benchmarks/random_io (PASSES, REPS, OPS, VARIANTS)
		bench-scaling    benchmarks/scaling (REPS, SAMPLES, JOBS, AFFINITY, OUT_DIR)
		nasm             install, locate, or run a command with NASM on PATH
		help             this text
		Env: WEAVE_ODIN, WEAVE_SKIP_EXAMPLES=1, T_* (see each command's source)."`,
}

main :: proc() {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		die("out of memory")
	}
	context.allocator = virtual.arena_allocator(&arena)

	repo_root = absolute(#directory + "/../..")
	catch_interrupts()

	cmd, name, args, err := parse_root_args(os.args[1:])
	if err != nil {
		if len(os.args) < 2 {
			flags.write_usage(os.to_stream(os.stderr), Root_Args, "weave-tool", .Unix)
			fmt.eprintln()
		}
		handle_flag_error(Root_Args, err)
	}
	command_name = name

	code: int
	switch cmd {
	case .nasm:            code = nasm(args)
	case .check_arm64:     code = check_arm64(args)
	case .check_windows:   code = check_windows(args)
	case .bench_vfs:       code = bench_vfs(args)
	case .bench_io:        code = bench_io(args)
	case .aliases:         no_args(args); code = aliases()
	case .check:           no_args(args); code = check()
	case .stress:          no_args(args); code = stress()
	case .check_darwin:    no_args(args); code = check_darwin()
	case .bench_random_io: no_args(args); code = bench_random_io()
	case .bench_scaling:   no_args(args); code = bench_scaling()
	case .help:            no_args(args); flags.write_usage(os.to_stream(os.stdout), Root_Args, "weave-tool", .Unix)
	}
	quit(code)
}

command_type_setter :: proc(
	data: rawptr,
	data_type: typeid,
	unparsed_value: string,
	args_tag: string,
) -> (
	error: string,
	handled: bool,
	alloc_error: runtime.Allocator_Error,
) {
	if data_type != Command {
		return
	}
	handled = true
	if !strings.contains_rune(unparsed_value, '_') {
		enum_name, _ := strings.replace_all(unparsed_value, "-", "_", context.temp_allocator)
		if cmd, ok := reflect.enum_from_name(Command, enum_name); ok {
			(^Command)(data)^ = cmd
			return
		}
	}
	error = "Unknown command. Pass --help for valid commands."
	return
}

parse_root_args :: proc(args: []string) -> (cmd: Command, name: string, rest: []string, err: flags.Error) {
	flags.register_type_setter(command_type_setter)
	defer flags.register_type_setter(nil)

	// shortcut: core:flags has no stop-after-positional mode, so parse argv[1] here and let subcommands parse argv[2:].
	root: Root_Args
	err = flags.parse(&root, args[:min(len(args), 1)], .Unix)
	if err != nil {
		return
	}
	cli_name, _ := strings.replace_all(fmt.tprint(root.command), "_", "-")
	return root.command, cli_name, args[1:], nil
}

No_Args :: struct {}

handle_flag_error :: proc($T: typeid, err: flags.Error) -> ! {
	program := fmt.tprintf("weave-tool %s", command_name) if command_name != "" else "weave-tool"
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
