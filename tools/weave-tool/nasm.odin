package main

// WEAVE_NASM_MIRROR: one mirror, base URL ending in /extra/os/x86_64.

import "core:flags"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"

_ :: posix // unused on Windows

KEYRING    :: "/usr/share/pacman/keyrings/archlinux.gpg"
MIRRORLIST :: "/etc/pacman.d/mirrorlist"

Nasm_Args :: struct {
	install:  bool            `usage:"Unpack a verified NASM into .tools/."`,
	which:    bool            `usage:"Print the NASM path that would be used."`,
	overflow: [dynamic]string `usage:"Command and arguments to run with NASM on PATH (prefix with -- when args contain flags)."`,
}

parse_nasm_args :: proc(args: []string) -> (opts: Nasm_Args, err: flags.Error) {
	// Bare `<command> [args...]` forwards child flags verbatim without requiring `--`.
	if len(args) > 0 && !strings.has_prefix(args[0], "-") {
		append(&opts.overflow, ..args)
		return
	}
	// shortcut: core:flags rejects empty string args (`""`) after `--`; bare commands above still allow them.
	err = flags.parse(&opts, args, .Unix)
	if err != nil {
		return
	}
	modes := int(opts.install) + int(opts.which) + int(len(opts.overflow) > 0)
	if modes != 1 {
		err = flags.Validation_Error{"Specify exactly one of --install, --which, or [--] <command> [args...]."}
	}
	return
}

nasm :: proc(args: []string) -> int {
	opts, err := parse_nasm_args(args)
	if err != nil {
		handle_flag_error(Nasm_Args, err)
	}
	switch {
	case opts.install:
		install_nasm()
		return 0
	case opts.which:
		fmt.println(require_nasm())
		return 0
	}
	use_nasm()
	return exec(opts.overflow[:])
}

// Replaces this process where the system allows it.
exec :: proc(cmd: []string) -> int {
	cleanup()
	when ODIN_OS == .Windows {
		process, err := os.process_start({command = cmd, stdin = os.stdin, stdout = os.stdout, stderr = os.stderr})
		if err != nil {
			fmt.eprintfln("cannot run %s: %v", cmd[0], err)
			return NOT_STARTED
		}
		state, _ := os.process_wait(process)
		return state.exit_code
	} else {
		argv := c_args(cmd)
		posix.execvp(argv[0], raw_data(argv))
		fmt.eprintfln("cannot run %s: %s", cmd[0], posix.strerror(posix.errno()))
		return NOT_STARTED
	}
}

// First line of `nasm -v`, or "" when the program is not NASM.
nasm_banner :: proc(path: string) -> string {
	out, _, code := capture({path, "-v"})
	banner := first_line(out)
	return banner if code == 0 && strings.has_prefix(banner, "NASM version ") else ""
}

// A system NASM wins over the project copy.
require_nasm :: proc() -> string {
	for name in ([]string{"nasm", repo(".tools", "bin", "nasm")}) {
		if path, ok := find_program(name); ok && nasm_banner(path) != "" {
			return path
		}
	}
	die("no usable nasm on PATH or in .tools/bin (run: odin run tools/weave-tool -- nasm --install)")
}

// The compiler runs `nasm` from PATH, so put the verified one first.
use_nasm :: proc() -> string {
	path := require_nasm()
	if current, _ := find_program("nasm"); current != path {
		os.set_env("PATH", fmt.tprintf("%s%c%s", os.dir(path), os.Path_List_Separator, env("PATH")))
	}
	return path
}

install_nasm :: proc() {
	packages := open_arch_repository(env("WEAVE_NASM_MIRROR"))
	root := scratch("root")
	package_file := install_arch_package(packages, "nasm", root)
	if nasm_banner(join(root, "usr/bin/nasm")) == "" {
		die("unpacked usr/bin/nasm does not report a NASM version")
	}

	tools := repo(".tools")
	make_dir(join(tools, "bin"))
	os.remove_all(join(tools, "root"))
	if err := os.rename(root, join(tools, "root")); err != nil {
		die("cannot move NASM into %s: %v", tools, err)
	}
	for name in ([]string{"nasm", "ndisasm"}) {
		link := join(tools, "bin", name)
		os.remove(link)
		if err := os.symlink(join("../root/usr/bin", name), link); err != nil {
			die("cannot link %s: %v", link, err)
		}
	}
	write_text(join(tools, "nasm.package"), fmt.tprintln(package_file))
	installed := join(tools, "bin", "nasm")
	fmt.printfln("installed: %s (%s)", installed, nasm_banner(installed))
}

// ---- verified Arch packages -------------------------------------------------

Arch_Repository :: struct {
	mirror: string,
	gpg:    []string, // command prefix using a private keyring
}

// Fetches the `extra` database from the first mirror that answers. Mirrors do not sign the
// database. The package signature is what makes an installed package trusted.
open_arch_repository :: proc(mirror: string) -> (r: Arch_Repository) {
	require_programs("curl", "gpg", "bsdtar")
	if !os.is_file(KEYRING) {
		die("missing Arch keyring: %s", KEYRING)
	}
	home := scratch("gpg")
	make_dir(home)
	os.chmod(home, {.Read_User, .Write_User, .Execute_User})
	r.gpg = slice.clone([]string{"gpg", "--homedir", home, "--batch", "--no-default-keyring", "--keyring", join(home, "arch.kbx")})
	must(slice.concatenate([][]string{r.gpg, {"--quiet", "--import", KEYRING}}), "cannot import the Arch keyring")

	mirrors := []string{strings.trim_right(mirror, "/")}
	if mirror == "" {
		if !os.is_file(MIRRORLIST) {
			die("no %s; set the mirror to <base URL>/extra/os/x86_64", MIRRORLIST)
		}
		mirrors = parse_mirrors(read_text(MIRRORLIST))
	}
	for candidate in mirrors {
		if !strings.has_prefix(candidate, "https://") {
			die("mirror must be an https URL: %s", candidate)
		}
		if fetch(fmt.tprintf("%s/extra.db.tar.gz", candidate), scratch("extra.db.tar.gz")) {
			r.mirror = candidate
			break
		}
		fmt.eprintfln("mirror unavailable: %s", candidate)
	}
	if r.mirror == "" {
		die("could not fetch extra.db.tar.gz from any mirror")
	}
	fmt.printfln("mirror:  %s", r.mirror)
	make_dir(scratch("db"))
	must({"bsdtar", "-xf", scratch("extra.db.tar.gz"), "-C", scratch("db")}, "cannot read the extra database")
	return
}

// Downloads one package, checks its SHA-256 and signature, and unpacks it into dest.
install_arch_package :: proc(r: Arch_Repository, name, dest: string) -> (file: string) {
	prefix := fmt.tprintf("%s-", name)
	description: string
	for entry in list_dir(scratch("db")) {
		version := strings.trim_prefix(entry.name, prefix)
		if version == entry.name || version == "" || version[0] < '0' || version[0] > '9' {
			continue
		}
		text := read_text(scratch("db", entry.name, "desc"))
		if database_field(text, "NAME") == name {
			description = text
		}
	}
	if description == "" {
		die("no %s entry in the extra database", name)
	}
	file = database_field(description, "FILENAME")
	sha := database_field(description, "SHA256SUM")
	if !is_package_file(file, prefix) {
		die("unexpected package name: %s", file)
	}

	path := scratch(file)
	signature := fmt.tprintf("%s.sig", path)
	if !fetch(fmt.tprintf("%s/%s", r.mirror, file), path) || !fetch(fmt.tprintf("%s/%s.sig", r.mirror, file), signature) {
		die("download failed: %s", file)
	}
	if sha256_file(path) != sha {
		die("sha256 mismatch for %s", file)
	}
	status, _, code := capture(slice.concatenate([][]string{r.gpg, {"--status-fd", "1", "--verify", signature, path}}))
	if code != 0 || !strings.contains(status, "[GNUPG:] GOODSIG ") {
		die("no good signature on %s", file)
	}
	fmt.printfln("verified: %s (sha256 and Arch packager signature)", file)

	make_dir(dest)
	must({"bsdtar", "-xf", path, "-C", dest, "--exclude", ".*"}, "unpack failed")
	return
}

fetch :: proc(url, path: string) -> bool {
	_, _, code := capture({"curl", "-fsSL", "--proto", "=https", "--tlsv1.2", "--connect-timeout", "20", "-o", path, url}, 600)
	return code == 0
}

must :: proc(cmd: []string, problem: string) {
	if _, err, code := capture(cmd, 300); code != 0 {
		die("%s: %s", problem, strings.trim_space(err))
	}
}

// https `Server = URL` lines of a pacman mirrorlist, for the extra repository.
parse_mirrors :: proc(text: string) -> []string {
	mirrors: [dynamic]string
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		key, _, value := strings.partition(line, "=")
		url := strings.trim_space(value)
		if strings.trim_space(key) != "Server" || !strings.has_prefix(url, "https://") {
			continue
		}
		url, _ = strings.replace_all(url, "$repo", "extra")
		url, _ = strings.replace_all(url, "$arch", "x86_64")
		append(&mirrors, strings.trim_right(url, "/"))
	}
	return mirrors[:]
}

// The line after %KEY% in a pacman database entry.
database_field :: proc(text, key: string) -> string {
	_, _, after := strings.partition(text, fmt.tprintf("%%%s%%\n", key))
	return first_line(after)
}

is_package_file :: proc(file, prefix: string) -> bool {
	for r in file {
		switch r {
		case 'A'..='Z', 'a'..='z', '0'..='9', '.', '_', '+', '~', '-':
		case: return false
		}
	}
	return strings.has_prefix(file, prefix) &&
	       (strings.has_suffix(file, "-x86_64.pkg.tar.zst") || strings.has_suffix(file, "-any.pkg.tar.zst"))
}
