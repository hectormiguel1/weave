package main

import "core:fmt"
import "core:os"
import w "../.."

// Each platform runs a program it always has: printf on POSIX, cmd.exe on Windows.
// Windows output ends in CRLF, and cmd.exe runs the argument string as its command.
// The child's stdout and stderr are forwarded to ours. A failed launch or a child
// that exits non-zero makes the program exit with status 1.
app :: proc() -> w.Error {
	argv: []string
	when ODIN_OS == .Windows {
		argv = []string{"cmd.exe", "/d", "/s", "/c", "echo hello from argv"}
	} else {
		argv = []string{"/usr/bin/printf", "hello from argv\n"}
	}
	result, err := w.process_run(argv)
	if err != .None { return err }
	defer delete(result.stdout); defer delete(result.stderr)
	fmt.print(string(result.stdout[:]))
	fmt.eprint(string(result.stderr[:]))
	if !result.state.success {
		fmt.eprintfln("child exited with status %d", result.state.exit_code)
		return .Invalid
	}
	return .None
}

main :: proc() {
	if err := w.run(app); err != .None {
		fmt.eprintln("weave process error:", err)
		os.exit(1)
	}
}
