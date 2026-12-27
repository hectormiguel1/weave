#!/usr/bin/env bash
# Darwin validation for the weave package: darwin_arm64 and darwin_amd64.
#
#   scripts/check-darwin.sh
#
# Per target, from a private snapshot of the package (same snapshot rule as check.sh):
#   root         check, build object, test debug and speed (@(test) procedures)
#   tests/consumer, tests/host_loop   test debug and speed (external packages)
#   tests/abi_darwin   test debug and speed, required, ODIN_TEST_THREADS=1 (real
#                      fiber switches; a missing or empty package is a FAIL)
#   containerfs  test debug and speed, required
#   examples/*   check and build for every example with .odin files, except the
#                Linux-only bench and idle_clients
# Test and example programs are compiled to objects by the pinned compiler and then
# linked here into Mach-O executables. Odin cannot cross-link to Darwin, so the link
# step is done directly:
#   Linux host   ld64.lld with a libSystem.tbd from the local Zig install, as a
#                synthetic syslibroot under .tools/darwin-sysroot. No SDK is used.
#   Darwin host  clang with the macOS SDK from xcrun.
# A test executable is run only when the host is Darwin and matches the target.
# Otherwise it is linked and its Mach-O header verified, but not run.
#
# Foreign assembly: this script does not rely on how Odin assembles `.asm` foreign
# imports for Darwin. Probed with the pinned compiler: linux_amd64 runs nasm, and
# linux_arm64 runs clang; darwin_arm64 stops at the cross-link refusal before any
# assembly, so its native behaviour is unknown. Darwin arm64 has not been run on a
# Mac. So `*_darwin_arm64.asm` files in the root package or the package being linked
# are assembled here with clang (-x assembler), and `*_darwin_amd64.asm` with NASM
# (-f macho64). Their objects are linked next to the Odin objects. Odin's own
# assembly is never used for the Darwin lane.
#
# Requirements
#   Linux:  pinned odin (WEAVE_ODIN), ld64.lld, clang, and a libSystem.tbd, found via
#           WEAVE_LIBSYSTEM_TBD or `zig env` (lib_dir/libc/darwin/libSystem.tbd).
#           NASM only when a *_darwin_amd64.asm exists (scripts/with-nasm.sh).
#   Darwin: pinned odin (WEAVE_ODIN), clang and the Xcode command line tools.
#   No GNU coreutils or `timeout` is required; BSD and GNU tools both work.
#
# Environment overrides:
#   WEAVE_ODIN              compiler binary (default: $HOME/Development/SDK/Odin/odin)
#   WEAVE_DARWIN_TARGETS    space-separated subset of: darwin_arm64 darwin_amd64
#   WEAVE_LIBSYSTEM_TBD     path to a libSystem.tbd (Linux host only)
#   WEAVE_SKIP_EXAMPLES=1   skip examples/
#   T_CHECK, T_BUILD, T_TEST, T_RUN, T_EXAMPLE   seconds per step
#
# Exit status: 0 when every step passes, 1 when any step fails, 2 for setup errors.

set -uo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
readonly TOOLS_DIR="$REPO_ROOT/.tools"
readonly NASM_HELPER="$SCRIPT_DIR/with-nasm.sh"
readonly VERSION_FILE="$REPO_ROOT/odin-version.txt"
readonly ODIN_BIN="${WEAVE_ODIN:-$HOME/Development/SDK/Odin/odin}"
readonly MIN_OS="11.0"
readonly SYSROOT="$TOOLS_DIR/darwin-sysroot"
# Linux-only examples, omitted from the Darwin lane.
readonly EXAMPLE_SKIP=" bench idle_clients "
# Package test lanes, all required: a failing or missing test step is a FAIL, never a
# skip. Each is run with debug and speed. The abi package runs with one test thread.
readonly REQUIRED_TEST_PKGS="tests/consumer tests/host_loop tests/abi_darwin containerfs archivefs"
readonly SINGLE_THREAD_PKG="tests/abi_darwin"

readonly T_CHECK="${T_CHECK:-120}"
readonly T_BUILD="${T_BUILD:-300}"
readonly T_TEST="${T_TEST:-300}"
readonly T_RUN="${T_RUN:-300}"
readonly T_EXAMPLE="${T_EXAMPLE:-300}"

TARGETS="${WEAVE_DARWIN_TARGETS:-darwin_arm64 darwin_amd64}"
HOST_OS="$(uname -s)"
HOST_TARGET=""
WORK=""
SRC=""
SDK=""
PASSES=0
FAILURES=0
SKIPS=0

die() {
	echo "setup error: $*" >&2
	exit 2
}

cleanup() {
	if [[ -n "$WORK" && -d "$WORK" && "${WEAVE_DARWIN_KEEP:-0}" != "1" ]]; then
		rm -rf -- "$WORK"
	fi
}
trap cleanup EXIT INT TERM

# ---- target mapping ---------------------------------------------------------

arch_of() { # darwin_arm64 -> arm64, darwin_amd64 -> x86_64
	case "$1" in
	darwin_arm64) echo arm64 ;;
	darwin_amd64) echo x86_64 ;;
	*) return 1 ;;
	esac
}

triple_of() { # darwin_arm64 -> arm64-apple-macos11
	echo "$(arch_of "$1")-apple-macos${MIN_OS%%.*}"
}

# ---- helpers ----------------------------------------------------------------

sha256_stdin() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum | cut -d' ' -f1
	else
		shasum -a 256 | cut -d' ' -f1
	fi
}

canon() { # resolve symlinks, no trailing slash
	(cd -P -- "$1" 2>/dev/null && pwd -P)
}

# Hash every file (path and content) under a directory, excluding .git and .tools.
tree_hash() {
	(
		cd -P -- "$1" || exit 1
		find . \( -name .git -o -name .tools \) -prune -o -type f -print | LC_ALL=C sort |
			while IFS= read -r f; do
				printf '%s\n' "$f"
				cat -- "$f"
			done
	) | sha256_stdin
}

require_macho() { # arch file
	local desc
	desc="$(file -b -- "$2" 2>/dev/null)" || return 1
	case "$desc" in
	*"Mach-O 64-bit"*"$1"*) return 0 ;;
	*) echo "not a $1 Mach-O file: $2 ($desc)" >&2; return 1 ;;
	esac
}

verify_tools() {
	[[ -f "$ODIN_BIN" && -x "$ODIN_BIN" ]] || die "compiler not executable: $ODIN_BIN"
	[[ -f "$VERSION_FILE" ]] || die "missing $VERSION_FILE"

	local expected actual root_reported root_expected
	expected="$(head -n 1 "$VERSION_FILE")"
	actual="$("$ODIN_BIN" version 2>/dev/null | awk '{print $NF}')"
	[[ "$actual" == "$expected" ]] ||
		die "version mismatch: compiler reports '$actual', odin-version.txt pins '$expected'"

	root_reported="$("$ODIN_BIN" root 2>/dev/null)" || die "'odin root' failed"
	root_expected="$(canon "$(dirname -- "$ODIN_BIN")")"
	[[ "$(canon "$root_reported")" == "$root_expected" ]] ||
		die "root mismatch: compiler root '$root_reported' is not '$root_expected'"
	[[ -d "$root_expected/core" && -d "$root_expected/base" ]] ||
		die "compiler root lacks core/ or base/: $root_expected"

	command -v clang >/dev/null 2>&1 || die "clang not found"
	if [[ "$HOST_OS" == Darwin ]]; then
		case "$(uname -m)" in
		arm64 | aarch64) HOST_TARGET=darwin_arm64 ;;
		x86_64) HOST_TARGET=darwin_amd64 ;;
		*) HOST_TARGET="" ;;
		esac
		SDK="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null)" || die "xcrun cannot find the macOS SDK"
		[[ -d "$SDK" ]] || die "macOS SDK path is not a directory: $SDK"
	else
		command -v ld64.lld >/dev/null 2>&1 || die "ld64.lld not found (install LLVM lld)"
		local tbd="${WEAVE_LIBSYSTEM_TBD:-}" libdir=""
		if [[ -z "$tbd" ]] && command -v zig >/dev/null 2>&1; then
			libdir="$(zig env 2>/dev/null | sed -n 's/.*\.lib_dir = "\([^"]*\)".*/\1/p')"
			tbd="$libdir/libc/darwin/libSystem.tbd"
		fi
		[[ -n "$tbd" && -f "$tbd" ]] ||
			die "no libSystem.tbd; set WEAVE_LIBSYSTEM_TBD=<path to libSystem.tbd>"
		mkdir -p -- "$SYSROOT/usr/lib"
		cp -f -- "$tbd" "$SYSROOT/usr/lib/libSystem.tbd"
		echo "libSystem: $tbd (synthetic syslibroot: $SYSROOT)"
	fi

	echo "compiler: $ODIN_BIN ($actual)"
	echo "host:     $HOST_OS $(uname -m)"
}

# Assemble one .asm for the target into an object.
assemble_asm() { # target asm obj
	case "$1" in
	darwin_arm64) clang --target="$(triple_of "$1")" -c -x assembler "$2" -o "$3" ;;
	darwin_amd64) "$NASM_HELPER" nasm -f macho64 -o "$3" "$2" ;;
	*) return 1 ;;
	esac
}

# Link every Odin object in dir, plus assembled foreign .asm of the root package and
# of pkg, into the Mach-O executable exe. Verifies the result's architecture.
link_macho() { # target pkg dir exe
	local target="$1" pkg="$2" dir="$3" exe="$4" arch suffix asm obj f
	local -a objs=()
	arch="$(arch_of "$target")" || return 1
	suffix="${target#darwin_}"
	mkdir -p -- "$dir/asm"

	for asm in "$SRC"/*_darwin_"$suffix".asm; do
		[[ -f "$asm" ]] || continue
		obj="$dir/asm/$(basename -- "$asm").o"
		assemble_asm "$target" "$asm" "$obj" || return 1
		objs+=("$obj")
	done
	if [[ "$pkg" != . ]]; then
		for asm in "$SRC/$pkg"/*_darwin_"$suffix".asm; do
			[[ -f "$asm" ]] || continue
			obj="$dir/asm/$(basename -- "$asm").o"
			assemble_asm "$target" "$asm" "$obj" || return 1
			objs+=("$obj")
		done
	fi

	for f in "$dir"/*.o; do
		[[ -f "$f" ]] && objs+=("$f")
	done
	(( ${#objs[@]} > 0 )) || { echo "no objects to link in $dir" >&2; return 1; }

	if [[ "$HOST_OS" == Darwin ]]; then
		clang --target="$(triple_of "$target")" -isysroot "$SDK" -o "$exe" "${objs[@]}" || return 1
	else
		ld64.lld -arch "$arch" -platform_version macos "$MIN_OS" "$MIN_OS" \
			-syslibroot "$SYSROOT" -lSystem -o "$exe" "${objs[@]}" || return 1
	fi
	require_macho "$arch" "$exe"
}

# ---- steps (run inside run_timed, in their own process group) --------------

step_check() { # target pkg [odin check flags...]
	local target="$1" pkg="$2"
	shift 2
	cd -- "$SRC" && "$ODIN_BIN" check "$pkg" -target:"$target" "$@"
}

step_root_obj() { # target outdir
	local target="$1" out="$2"
	mkdir -p -- "$out"
	cd -- "$SRC" && "$ODIN_BIN" build . -build-mode:obj -no-entry-point -target:"$target" \
		-out:"$out/weave.o" || return 1
	local -a produced=("$out"/weave-*.o)
	[[ -f "${produced[0]}" ]] || { echo "no weave-*.o objects produced in $out" >&2; return 1; }
	require_macho "$(arch_of "$target")" "${produced[0]}"
}

# Test chain: compile test objects, link, and run natively on a matching Darwin host.
# single=1 adds -define:ODIN_TEST_THREADS=1 (Bash 3.2 has no empty-array expansion
# under set -u, so the optional flag is expanded with the ${x[@]+...} idiom).
step_test() { # target pkg outdir mode(debug|speed) [single]
	local target="$1" pkg="$2" out="$3" mode="$4" single="${5:-}" opt
	local -a threads=()
	if [[ "$mode" == debug ]]; then opt=-debug; else opt=-o:speed; fi
	if [[ "$single" == 1 ]]; then threads=(-define:ODIN_TEST_THREADS=1); fi
	mkdir -p -- "$out"
	cd -- "$SRC" && "$ODIN_BIN" test "$pkg" -build-mode:obj -target:"$target" "$opt" \
		${threads[@]+"${threads[@]}"} -out:"$out/t" || return 1
	link_macho "$target" "$pkg" "$out" "$out/test_exe" || return 1
	if [[ "$HOST_OS" == Darwin && "$target" == "$HOST_TARGET" ]]; then
		cd -- "$SRC" && "$out/test_exe"
	else
		echo "linked only (host $HOST_OS $(uname -m) does not run $target)" >&2
		return 0
	fi
}

# Example chain: check, build object, link.
step_example() { # target dir outdir
	local target="$1" dir="$2" out="$3"
	mkdir -p -- "$out"
	cd -- "$SRC" && "$ODIN_BIN" check "$dir" -target:"$target" || return 1
	cd -- "$SRC" && "$ODIN_BIN" build "$dir" -build-mode:obj -target:"$target" \
		-out:"$out/x" || return 1
	link_macho "$target" "$dir" "$out" "$out/example_exe"
}

# ---- runner -----------------------------------------------------------------

# Run a command in its own process group with a deadline, using no GNU timeout.
# On expiry the whole group gets SIGTERM, then SIGKILL 5s later. Returns 124 on timeout.
run_timed() { # seconds logname fn args...
	local secs="$1" name="$2" log rc=0 pid watcher
	shift 2
	log="$WORK/logs/${name//[^A-Za-z0-9_.-]/_}.log"
	mkdir -p -- "$WORK/logs"

	set -m
	( "$@" ) >"$log" 2>&1 </dev/null &
	pid=$!
	set +m

	(
		sleep "$secs"
		if kill -0 -- "-$pid" 2>/dev/null; then
			: >"$WORK/expired.$pid"
			kill -TERM -- "-$pid" 2>/dev/null
			sleep 5
			kill -KILL -- "-$pid" 2>/dev/null
		fi
	) </dev/null >/dev/null 2>&1 &
	watcher=$!

	wait "$pid" || rc=$?
	kill "$watcher" 2>/dev/null
	wait "$watcher" 2>/dev/null
	if [[ -f "$WORK/expired.$pid" ]]; then
		rc=124
	fi
	return "$rc"
}

# run_step NAME SECS ALLOW_SKIP FN args...
run_step() {
	local name="$1" secs="$2" allow_skip="$3" log rc=0
	shift 3
	run_timed "$secs" "$name" "$@" || rc=$?
	log="$WORK/logs/${name//[^A-Za-z0-9_.-]/_}.log"

	if (( rc == 0 )); then
		PASSES=$((PASSES + 1))
	elif (( allow_skip )) && grep -q 'no procedures with @(test) attribute found' "$log" 2>/dev/null; then
		SKIPS=$((SKIPS + 1))
		echo "SKIP  $name (no @(test) procedures yet)"
	else
		FAILURES=$((FAILURES + 1))
		if (( rc == 124 )); then
			echo "FAIL  $name (timed out after ${secs}s)"
		else
			echo "FAIL  $name (exit $rc)"
		fi
		tail -n 20 -- "$log" 2>/dev/null | sed 's/^/        /'
	fi
}

run_target() { # target
	local target="$1" out="$WORK/out/$1" dir name pkg single
	local -a found=()

	run_step "$target root check" "$T_CHECK" 0 step_check "$target" . -no-entry-point
	run_step "$target root build object" "$T_BUILD" 0 step_root_obj "$target" "$out/root_obj"
	run_step "$target root test debug" "$T_TEST" 1 step_test "$target" . "$out/root_debug" debug
	run_step "$target root test speed" "$T_TEST" 1 step_test "$target" . "$out/root_speed" speed

	for pkg in $REQUIRED_TEST_PKGS; do
		name="$(basename -- "$pkg")"
		single=0
		[[ "$pkg" == "$SINGLE_THREAD_PKG" ]] && single=1
		# Required: an empty package is a FAIL, so there is no allow-skip here.
		found=("$SRC/$pkg"/*.odin)
		if [[ ! -f "${found[0]}" ]]; then
			run_step "$target $name test debug" "$T_TEST" 0 false_missing "$pkg"
			continue
		fi
		run_step "$target $name test debug" "$T_TEST" 0 step_test "$target" "$pkg" "$out/${name}_debug" debug "$single"
		run_step "$target $name test speed" "$T_TEST" 0 step_test "$target" "$pkg" "$out/${name}_speed" speed "$single"
	done

	if [[ "${WEAVE_SKIP_EXAMPLES:-0}" != "1" && -d "$SRC/examples" ]]; then
		for dir in "$SRC"/examples/*/; do
			[[ -d "$dir" ]] || continue
			found=("$dir"*.odin)
			[[ -f "${found[0]}" ]] || continue
			name="$(basename -- "$dir")"
			[[ "$EXAMPLE_SKIP" == *" $name "* ]] && continue
			run_step "$target example $name" "$T_EXAMPLE" 0 step_example "$target" "examples/$name" "$out/example_$name"
		done
	fi
}

# A required package that is absent or has no .odin files: fail without running odin.
false_missing() { # pkg
	echo "required package has no .odin files: $1" >&2
	return 1
}

main() {
	verify_tools
	local t
	for t in $TARGETS; do
		arch_of "$t" >/dev/null || die "unknown target in WEAVE_DARWIN_TARGETS: $t"
	done
	[[ -d "$REPO_ROOT/tests/consumer" && -d "$REPO_ROOT/tests/host_loop" ]] ||
		die "tests/consumer or tests/host_loop missing"

	mkdir -p -- "$TOOLS_DIR/tmp"
	WORK="$(mktemp -d "$TOOLS_DIR/tmp/darwin.XXXXXX")" || die "mktemp failed"
	SRC="$WORK/src"
	mkdir -p -- "$SRC" "$WORK/tmp"
	# The compiler writes its odin-* directories under TMPDIR; keep them in WORK.
	export TMPDIR="$WORK/tmp"

	local live_before live_after
	live_before="$(tree_hash "$REPO_ROOT")"
	(cd -- "$REPO_ROOT" && find . -mindepth 1 -maxdepth 1 ! -name .git ! -name .tools -print0) |
		tar -C "$REPO_ROOT" --null -T - -cf - | tar -C "$SRC" -xf - || die "snapshot copy failed"
	echo "snapshot: $(tree_hash "$SRC")"
	[[ "${WEAVE_DARWIN_KEEP:-0}" == "1" ]] && echo "kept work dir: $WORK"

	for t in $TARGETS; do
		run_target "$t"
	done

	live_after="$(tree_hash "$REPO_ROOT")"
	echo
	echo "PASS $PASSES  FAIL $FAILURES  SKIP $SKIPS"
	if [[ "$HOST_OS" == Darwin ]]; then
		echo "test executables run natively for ${HOST_TARGET:-no matching target}"
	else
		echo "test and example executables linked for Darwin, not run (host is $HOST_OS)"
	fi
	if [[ "$live_before" == "$live_after" ]]; then
		echo "live tree: unchanged during run"
	else
		echo "live tree: changed during run; results describe the snapshot"
	fi
	if (( FAILURES > 0 )); then
		echo "RESULT: FAILED ($FAILURES step(s))"
		return 1
	fi
	echo "RESULT: PASSED"
	return 0
}

main "$@"
