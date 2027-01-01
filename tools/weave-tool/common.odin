package main

import "base:intrinsics"
import "core:c"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import win32 "core:sys/windows"
import "core:time"

_ :: posix // unused on Windows
_ :: win32 // unused elsewhere

TIMED_OUT    :: 124
NOT_STARTED  :: 127
KILL_GRACE   :: 10 * time.Second
POLL         :: 2 * time.Millisecond
TAIL_LINES   :: 40
EXE          :: ".exe" when ODIN_OS == .Windows else ""

repo_root:    string
command_name: string
work_dir:     string // created by scratch, removed by quit
keep_work:    bool
log_dir:      string // default: work_dir/logs
results:      [dynamic]string
failures:     int
interrupted:  c.int // signal number, set by the handler

// ---- exit -------------------------------------------------------------------

cleanup :: proc() {
	if work_dir == "" || keep_work {
		return
	}
	if err := os.remove_all(work_dir); err != nil {
		fmt.eprintfln("warning: could not remove %s: %v", work_dir, err)
	}
	work_dir = ""
}

// Every exit goes through here, because os.exit skips deferred cleanup.
quit :: proc(code: int) -> ! {
	cleanup()
	signal := int(intrinsics.atomic_load(&interrupted))
	os.exit(128 + signal if signal != 0 else code)
}

die :: proc(format: string, args: ..any, code := 2) -> ! {
	fmt.eprint("setup error: " if code == 2 else "error: ")
	fmt.eprintfln(format, ..args)
	quit(code)
}

catch_interrupts :: proc() {
	when ODIN_OS == .Windows {
		win32.SetConsoleCtrlHandler(proc "system" (_: win32.DWORD) -> win32.BOOL {
			intrinsics.atomic_store(&interrupted, 2)
			return true
		}, true)
	} else {
		handler :: proc "c" (signal: posix.Signal) {
			intrinsics.atomic_store(&interrupted, c.int(signal))
		}
		posix.signal(.SIGINT, handler)
		posix.signal(.SIGTERM, handler)
		posix.signal(.SIGHUP, handler)
	}
}

// ---- environment and paths --------------------------------------------------

// An empty variable counts as unset.
env :: proc(key: string, default := "") -> string {
	value := os.get_env(key, context.allocator)
	return value if value != "" else default
}

env_int :: proc(key: string, default: int) -> int {
	text := env(key)
	if text == "" {
		return default
	}
	value, ok := strconv.parse_int(text, 10)
	if !ok || value < 1 {
		die("%s must be a positive integer, got '%s'", key, text)
	}
	return value
}

join :: proc(parts: ..string) -> string {
	path, _ := os.join_path(parts, context.allocator)
	return path
}

repo :: proc(parts: ..string) -> string {
	return join(repo_root, join(..parts))
}

// Resolves symlinks. Returns "" when the path does not exist.
absolute :: proc(path: string) -> string {
	full, err := os.get_absolute_path(path, context.allocator)
	return full if err == nil else ""
}

make_dir :: proc(path: string) {
	if err := os.make_directory_all(path); err != nil && !os.is_directory(path) {
		die("cannot create %s: %v", path, err)
	}
}

read_text :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		die("cannot read %s: %v", path, err)
	}
	return string(data)
}

write_text :: proc(path, text: string) {
	if err := os.write_entire_file(path, text); err != nil {
		die("cannot write %s: %v", path, err)
	}
}

// Entries sorted by name; empty when the directory is missing.
list_dir :: proc(path: string) -> []os.File_Info {
	entries, err := os.read_all_directory_by_path(path, context.allocator)
	if err != nil && os.exists(path) {
		die("cannot list %s: %v", path, err)
	}
	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
	return entries
}

// Full paths of the files directly in dir that match.
files_in :: proc(dir: string, prefix := "", suffix := "") -> []string {
	found: [dynamic]string
	for entry in list_dir(dir) {
		if entry.type == .Regular && strings.has_prefix(entry.name, prefix) && strings.has_suffix(entry.name, suffix) {
			append(&found, join(dir, entry.name))
		}
	}
	return found[:]
}

example_names :: proc(root: string) -> []string {
	names: [dynamic]string
	for entry in list_dir(join(root, "examples")) {
		if entry.type == .Directory && len(files_in(join(root, "examples", entry.name), suffix = ".odin")) > 0 {
			append(&names, entry.name)
		}
	}
	return names[:]
}

is_executable :: proc(path: string) -> bool {
	info, err := os.stat(path, context.allocator)
	if err != nil || info.type != .Regular {
		return false
	}
	return ODIN_OS == .Windows || .Execute_User in info.mode || .Execute_Other in info.mode
}

// Like `command -v`: keeps symlinks, because clang and lld choose a driver by name.
find_program :: proc(name: string) -> (path: string, ok: bool) {
	if name == "" {
		return
	}
	if strings.contains_any(name, os.Path_Separator_Chars) {
		path = name
		if !os.is_absolute_path(path) {
			cwd, _ := os.get_working_directory(context.allocator)
			path = join(cwd, path)
		}
		return path, is_executable(path)
	}
	dirs, _ := os.split_path_list(env("PATH"), context.allocator)
	for dir in dirs {
		path = join(dir, name)
		if is_executable(path) {
			return path, true
		}
		when ODIN_OS == .Windows {
			path = strings.concatenate({path, EXE})
			if is_executable(path) {
				return path, true
			}
		}
	}
	return "", false
}

require_programs :: proc(names: ..string) {
	for name in names {
		if _, ok := find_program(name); !ok {
			die("missing required tool: %s", name)
		}
	}
}

// Private directory for this run, created on first use.
scratch :: proc(parts: ..string) -> string {
	if work_dir == "" {
		base := repo(".tools", "tmp")
		make_dir(base)
		dir, err := os.make_directory_temp(base, fmt.tprintf("%s-*", command_name), context.allocator)
		if err != nil {
			die("cannot create a directory in %s: %v", base, err)
		}
		work_dir = dir
	}
	return join(work_dir, join(..parts))
}

// ---- snapshots --------------------------------------------------------------

sha256_hex :: proc(data: string) -> string {
	return string(hex.encode(hash.hash_string(.SHA256, data)) or_else nil)
}

sha256_file :: proc(path: string) -> string {
	digest, err := hash.hash_file_by_name(.SHA256, path)
	if err != nil {
		die("cannot hash %s: %v", path, err)
	}
	return string(hex.encode(digest) or_else nil)
}

// Every file and symlink below root as a sorted '/' path, without the top-level .git and .tools.
tree_files :: proc(root: string) -> []string {
	if !os.is_directory(root) {
		return nil
	}
	base := absolute(root)
	w := os.walker_create(base)
	defer os.walker_destroy(&w)
	files: [dynamic]string
	for info in os.walker_walk(&w) {
		if path, err := os.walker_error(&w); err != nil {
			die("cannot walk %s: %v", path, err)
		}
		rel, _ := os.get_relative_path(base, info.fullpath, context.allocator)
		rel, _ = os.replace_path_separators(rel, '/', context.allocator)
		#partial switch info.type {
		case .Directory:
			if rel == ".git" || rel == ".tools" {
				os.walker_skip_dir(&w)
			}
		case .Regular, .Symlink:
			append(&files, rel)
		}
	}
	slice.sort(files[:])
	return files[:]
}

// Hash of every path and content, equal to `find -type f | sort | sha256sum | sha256sum`.
tree_hash :: proc(root: string) -> string {
	lines := strings.builder_make()
	for file in tree_files(root) {
		path := join(root, file)
		if info, err := os.lstat(path, context.allocator); err == nil && info.type == .Symlink {
			continue
		}
		fmt.sbprintf(&lines, "%s  ./%s\n", sha256_file(path), file)
	}
	return sha256_hex(strings.to_string(lines))
}

copy_tree :: proc(src, dst: string) {
	make_dir(dst)
	for file in tree_files(src) {
		from, to := join(src, file), join(dst, file)
		make_dir(os.dir(to))
		err: os.Error
		if target, link_err := os.read_link(from, context.allocator); link_err == nil {
			err = os.symlink(target, to)
		} else {
			err = os.copy_file(to, from)
		}
		if err != nil {
			die("snapshot copy failed: %s: %v", file, err)
		}
	}
}

// Copies the live tree to dst and returns the live hash taken just before.
snapshot :: proc(dst: string) -> (live: string) {
	live = tree_hash(repo_root)
	copy_tree(repo_root, dst)
	copied := tree_hash(dst)
	if ODIN_OS == .Windows && copied != live {
		die("the live tree changed while the snapshot was copied; rerun")
	}
	fmt.printfln("snapshot: %s (%s)", dst, copied)
	return
}

report_live_tree :: proc(before: string) {
	if tree_hash(repo_root) == before {
		fmt.println("live tree: unchanged during run")
	} else {
		fmt.println("live tree: changed during run; results describe the snapshot above")
	}
}

// ---- processes --------------------------------------------------------------

// Runs a command with a deadline and returns its exit code, 128+signal, TIMED_OUT or
// NOT_STARTED. The command gets its own process group so a timeout also ends the
// programs it started. Streams left nil go to the null device.
run :: proc(cmd: []string, seconds: int, dir := "", stdout: ^os.File = nil, stderr: ^os.File = nil) -> int {
	exe, found := find_program(cmd[0])
	if !found {
		return NOT_STARTED
	}
	start := time.tick_now()
	limit := time.Duration(seconds) * time.Second

	when ODIN_OS == .Windows {
		full := slice.clone(cmd)
		full[0] = exe
		process, err := os.process_start({command = full, working_dir = dir, stdout = stdout, stderr = stderr})
		if err != nil {
			return NOT_STARTED
		}
		for {
			state, wait_err := os.process_wait(process, 100 * time.Millisecond)
			if wait_err == nil {
				return state.exit_code
			}
			stop := intrinsics.atomic_load(&interrupted) != 0
			if wait_err == .Timeout && !stop && time.tick_since(start) < limit {
				continue
			}
			killer, kill_err := os.process_start({command = {"taskkill.exe", "/T", "/F", "/PID", fmt.tprint(process.pid)}})
			if kill_err == nil {
				_, _ = os.process_wait(killer, KILL_GRACE)
			}
			_ = os.process_kill(process)
			_, _ = os.process_wait(process, KILL_GRACE)
			if stop {
				quit(1)
			}
			return TIMED_OUT
		}
	} else {
		path := strings.clone_to_cstring(exe)
		cwd := strings.clone_to_cstring(dir if dir != "" else ".")
		argv := c_args(cmd)
		out := posix.FD(os.fd(stdout)) if stdout != nil else -1
		err := posix.FD(os.fd(stderr)) if stderr != nil else -1

		pid := posix.fork()
		switch pid {
		case -1:
			return NOT_STARTED
		case 0:
			// Only async-signal-safe calls between fork and exec.
			posix.setpgid(0, 0)
			null := posix.open("/dev/null", {.RDWR})
			posix.dup2(null, posix.STDIN_FILENO)
			posix.dup2(out if out >= 0 else null, posix.STDOUT_FILENO)
			posix.dup2(err if err >= 0 else null, posix.STDERR_FILENO)
			if posix.chdir(cwd) == .OK {
				posix.execve(path, raw_data(argv), posix.environ)
			}
			posix._exit(NOT_STARTED)
		}
		posix.setpgid(pid, pid) // also here, so a kill cannot race the child

		status: c.int
		for posix.waitpid(pid, &status, {.NOHANG}) != pid {
			stop := intrinsics.atomic_load(&interrupted) != 0
			if stop || time.tick_since(start) >= limit {
				stop_group(pid)
				if stop {
					quit(1)
				}
				return TIMED_OUT
			}
			time.sleep(POLL)
		}
		if posix.WIFEXITED(status) {
			return int(posix.WEXITSTATUS(status))
		}
		return 128 + int(posix.WTERMSIG(status))
	}
}

when ODIN_OS != .Windows {
	c_args :: proc(args: []string) -> []cstring {
		argv := make([]cstring, len(args) + 1)
		for arg, i in args {
			argv[i] = strings.clone_to_cstring(arg)
		}
		return argv
	}

	stop_group :: proc(pid: posix.pid_t) {
		posix.kill(-pid, .SIGTERM)
		start := time.tick_now()
		for time.tick_since(start) < KILL_GRACE {
			if posix.waitpid(pid, nil, {.NOHANG}) == pid {
				posix.kill(-pid, .SIGKILL) // members that ignored SIGTERM
				return
			}
			time.sleep(POLL)
		}
		posix.kill(-pid, .SIGKILL)
		posix.waitpid(pid, nil, {})
	}
}

// Runs a command and returns its separate output streams.
capture :: proc(cmd: []string, seconds := 60, dir := "") -> (stdout, stderr: string, code: int) {
	out_path, err_path := scratch("stdout"), scratch("stderr")
	out, out_err := os.create(out_path)
	err, err_err := os.create(err_path)
	if out_err != nil || err_err != nil {
		die("cannot create output files in %s", work_dir)
	}
	code = run(cmd, seconds, dir, out, err)
	os.close(out)
	os.close(err)
	return read_text(out_path), read_text(err_path), code
}

// ---- steps ------------------------------------------------------------------

Expect :: enum {
	Exit,           // exit code only
	Tests,          // a successful test summary
	Optional_Tests, // as Tests, but a package without tests is a skip
	Output,         // output contains the given text, or is not blank
}

pass :: proc(name: string) {
	append(&results, fmt.aprintf("PASS  %s", name))
}

skip :: proc(name, reason: string) {
	append(&results, fmt.aprintf("SKIP  %s (%s)", name, reason))
}

fail :: proc(name, reason: string) {
	failures += 1
	append(&results, fmt.aprintf("FAIL  %s (%s)", name, reason))
}

// Runs one bounded command, logs its output and records the result. Returns true on a pass.
step :: proc(name: string, seconds: int, dir: string, cmd: []string, expect := Expect.Exit, text := "") -> bool {
	logs := log_dir if log_dir != "" else scratch("logs")
	make_dir(logs)
	path := join(logs, log_name(name))
	log, err := os.create(path)
	if err != nil {
		die("cannot create %s: %v", path, err)
	}
	fmt.printfln("==> %s (timeout %ds)", name, seconds)
	code := run(cmd, seconds, dir, log, log)
	os.close(log)

	output := read_text(path)
	if expect == .Optional_Tests && strings.contains(output, "no procedures with @(test) attribute found") {
		skip(name, "no @(test) procedures yet")
		return false
	}
	reason := step_problem(code, seconds, output, expect, text)
	if reason == "" {
		pass(name)
		return true
	}
	fail(name, reason)
	fmt.println(tail(output, TAIL_LINES))
	return false
}

// Empty when the step passed.
step_problem :: proc(code, seconds: int, output: string, expect: Expect, text: string) -> string {
	switch {
	case code == TIMED_OUT:   return fmt.tprintf("timed out after %ds", seconds)
	case code == NOT_STARTED: return "could not start"
	case code != 0:           return fmt.tprintf("exit %d", code)
	}
	switch expect {
	case .Exit:
	case .Tests, .Optional_Tests:
		// A crashed or empty runner can still exit 0.
		if !tests_passed(output) {
			return "no successful test summary"
		}
	case .Output:
		if strings.trim_space(output) == "" || !strings.contains(output, text) {
			return fmt.tprintf("output lacks '%s'", text) if text != "" else "no output"
		}
	}
	return ""
}

// True for a line such as "Finished 12 tests in 3ms. All tests were successful."
tests_passed :: proc(output: string) -> bool {
	rest := output
	for line in strings.split_lines_iterator(&rest) {
		_, _, count := strings.partition(line, "Finished ")
		if count != "" && count[0] >= '1' && count[0] <= '9' &&
		   strings.contains(count, " test") && strings.contains(count, "successful") {
			return true
		}
	}
	return false
}

log_name :: proc(name: string) -> string {
	safe := strings.builder_make()
	for r in name {
		switch r {
		case 'A'..='Z', 'a'..='z', '0'..='9', '_', '.', '-': strings.write_rune(&safe, r)
		case: strings.write_byte(&safe, '_')
		}
	}
	strings.write_string(&safe, ".log")
	return strings.to_string(safe)
}

tail :: proc(text: string, count: int) -> string {
	lines := strings.split_lines(strings.trim_right_space(text))
	return strings.join(lines[max(0, len(lines) - count):], "\n")
}

// Prints every result and returns the exit code.
summarize :: proc(note := "") -> int {
	fmt.println("\n---- summary ----")
	for line in results {
		fmt.println(line)
	}
	if failures > 0 {
		fmt.printfln("RESULT: FAILED (%d step(s))", failures)
		return 1
	}
	fmt.printfln("RESULT: PASSED%s", note)
	return 0
}

// ---- compiler ---------------------------------------------------------------

compiler_path :: proc() -> string {
	name := env("WEAVE_ODIN")
	if name == "" {
		when ODIN_OS == .Windows {
			name = "odin"
		} else {
			name = join(env("HOME"), "Development/SDK/Odin/odin")
		}
	}
	path, ok := find_program(name)
	if !ok {
		die("compiler not executable: %s (set WEAVE_ODIN)", name)
	}
	return path
}

// "<argv0> version <version>" ends with the version.
parse_version :: proc(text: string) -> string {
	fields := strings.fields(text)
	return fields[len(fields) - 1] if len(fields) > 0 else ""
}

first_line :: proc(text: string) -> string {
	line, _, _ := strings.partition(text, "\n")
	return strings.trim_space(line)
}

// Keeps the compiler's odin-* directories and the tests' files in the work directory.
use_private_temp :: proc() {
	temp := scratch("tmp")
	make_dir(temp)
	for name in ([]string{"TEMP", "TMP"} if ODIN_OS == .Windows else []string{"TMPDIR"}) {
		os.set_env(name, temp)
	}
}

// Returns the compiler after matching its version and root with the repository pin.
verify_compiler :: proc() -> string {
	use_private_temp()
	odin := compiler_path()
	pinned := first_line(read_text(repo("odin-version.txt")))
	version, _, version_code := capture({odin, "version"})
	actual := parse_version(version)
	if version_code != 0 || pinned == "" || actual != pinned {
		die("version mismatch: compiler reports '%s', odin-version.txt pins '%s'", actual, pinned)
	}

	reported, _, root_code := capture({odin, "root"})
	root := absolute(strings.trim_space(reported))
	expected := absolute(os.dir(odin))
	same := strings.equal_fold(root, expected) if ODIN_OS == .Windows else root == expected
	if root_code != 0 || root == "" || !same {
		die("root mismatch: compiler root '%s' is not '%s'", strings.trim_space(reported), expected)
	}
	if !os.is_directory(join(root, "core")) || !os.is_directory(join(root, "base")) {
		die("compiler root lacks core/ or base/: %s", root)
	}
	fmt.printfln("compiler: %s\nversion:  %s (matches odin-version.txt)\nroot:     %s", odin, actual, root)
	return odin
}
