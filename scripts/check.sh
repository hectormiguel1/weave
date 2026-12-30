#!/usr/bin/env bash
# Integration checks for the weave package.
#
# Clean-machine setup (no root, no system changes, nothing written outside this repo):
#   scripts/with-nasm.sh --install      # only needed when `nasm` is not already on PATH
#   scripts/check.sh
#
# Uses only the pinned SDK compiler (never a PATH `odin`). Verifies its version
# against odin-version.txt and its root against the SDK directory, then runs on a
# private snapshot of the package so concurrent edits cannot mix into results.
#
# NASM is resolved by scripts/with-nasm.sh: a system nasm is preferred, then
# .tools/bin/nasm. The compiler needs it to assemble the .asm foreign imports.
#
# Steps: check, build object, root, containerfs and external consumer debug/speed tests,
# tests/abi debug and speed
# (run as documented in tests/abi/fiber_abi_test.odin, single test thread), examples
# check/build. Temporary files live under .tools/tmp and are removed on exit.
#
# Environment overrides:
#   WEAVE_ODIN       compiler binary      (default: $HOME/Development/SDK/Odin/odin)
#   WEAVE_SKIP_EXAMPLES=1                 skip examples/
#   T_CHECK, T_BUILD, T_TEST_DEBUG, T_TEST_SPEED, T_EXAMPLE  seconds per step
#
# Exit status: 0 when every step passes, 1 when any step fails, 2 for setup errors.

set -uo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
readonly TOOLS_DIR="$REPO_ROOT/.tools"
readonly NASM_HELPER="$SCRIPT_DIR/with-nasm.sh"
readonly VERSION_FILE="$REPO_ROOT/odin-version.txt"
readonly T_CHECK="${T_CHECK:-120}"
readonly T_BUILD="${T_BUILD:-120}"
readonly T_TEST_DEBUG="${T_TEST_DEBUG:-300}"
readonly T_TEST_SPEED="${T_TEST_SPEED:-300}"
readonly T_EXAMPLE="${T_EXAMPLE:-120}"

WORK=""
STRICT_TESTS=0
declare -a RESULTS=()
FAILURES=0

die() {
	echo "setup error: $*" >&2
	exit 2
}

cleanup() {
	if [[ -n "$WORK" && -d "$WORK" ]]; then
		rm -rf -- "$WORK"
	fi
}
trap cleanup EXIT INT TERM

# Hash every file under a directory (path and content), excluding .git and .tools.
tree_hash() {
	(
		cd -- "$1" || exit 1
		find . \( -path ./.git -o -path ./.tools \) -prune -o -type f -print0 | LC_ALL=C sort -z |
			xargs -0 -r sha256sum | sha256sum | cut -d' ' -f1
	)
}

[[ -r "$SCRIPT_DIR/check-common.sh" ]] || die "missing compiler helper: $SCRIPT_DIR/check-common.sh"
source "$SCRIPT_DIR/check-common.sh"

# Put a verified nasm first on PATH for this run, unless it is already the one found.
verify_nasm() {
	local nasm_path current
	nasm_path="$("$NASM_HELPER" --which)" ||
		die "no usable nasm. Bootstrap with: scripts/with-nasm.sh --install"
	current="$(command -v nasm 2>/dev/null || true)"
	if [[ "$current" != "$nasm_path" ]]; then
		export PATH="$(dirname -- "$nasm_path"):$PATH"
	fi
	echo "nasm:     $nasm_path ($("$nasm_path" -v | head -n 1))"
}

# The two profiles share the same package, extra flags and output prefix.
test_profiles() {
	local label=$1 pkg=$2 prefix=$3
	shift 3
	odin_step "$label debug" "$T_TEST_DEBUG" "$src" test "$pkg" -debug "$@" "-out:$out/${prefix}_debug"
	odin_step "$label speed" "$T_TEST_SPEED" "$src" test "$pkg" -o:speed "$@" "-out:$out/${prefix}_speed"
}

main() {
	verify_compiler
	verify_nasm

	mkdir -p -- "$TOOLS_DIR/tmp"
	WORK="$(mktemp -d "$TOOLS_DIR/tmp/check.XXXXXX")" || die "mktemp failed"
	local src="$WORK/src" out="$WORK/out"
	mkdir -p -- "$src" "$out"
	# The compiler writes its own odin-* object directories under TMPDIR. Point it
	# into WORK so failed and timed-out runs leave nothing behind after cleanup.
	export TMPDIR="$WORK/tmp"
	mkdir -p -- "$TMPDIR"

	local live_before live_after snapshot
	live_before="$(tree_hash "$REPO_ROOT")"
	tar -C "$REPO_ROOT" --exclude=./.git --exclude=./.tools -cf - . | tar -C "$src" -xf - ||
		die "snapshot copy failed"
	snapshot="$(tree_hash "$src")"
	echo "snapshot: $src ($snapshot)"

	# Package checks run inside the snapshot so `.` is the snapshot package.
	odin_step "check ." "$T_CHECK" "$src" check . -no-entry-point

	# obj mode writes one object per package and file, named weave-<pkg>-<file>.o,
	# into the directory of -out. There is no single weave.o.
	run_step "build object" "$T_BUILD" \
		bash -c 'cd "$1" && "$2" build . -build-mode:obj -no-entry-point -out:"$3/weave.o" &&
			compgen -G "$3/weave-*.o" >/dev/null || { echo "no weave-*.o objects produced in $3" >&2; exit 1; }' \
		_ "$src" "$ODIN_BIN" "$out"

	test_profiles test . test

	# Empty or missing external and ABI suites must fail. ABI tests run serially.
	STRICT_TESTS=1
	local pkg name
	for pkg in tests/consumer tests/host_loop archivefs; do
		[[ -d "$src/$pkg" ]] || die "required external test package missing: $pkg"
		name="${pkg#tests/}"
		test_profiles "consumer $name" "$pkg" "consumer_$name"
	done
	[[ -d "$src/containerfs" ]] || die "required test package missing: containerfs"
	test_profiles containerfs containerfs containerfs
	test_profiles "abi test" tests/abi abi_test -define:ODIN_TEST_THREADS=1
	STRICT_TESTS=0

	# Examples: each subdirectory of examples/ holding .odin files.
	if [[ "${WEAVE_SKIP_EXAMPLES:-0}" != "1" && -d "$src/examples" ]]; then
		local dir found=0
		for dir in "$src"/examples/*/; do
			[[ -d "$dir" ]] || continue
			compgen -G "$dir*.odin" >/dev/null || continue
			found=1
			name="$(basename -- "$dir")"
			odin_step "example check $name" "$T_EXAMPLE" "$dir" check .
			odin_step "example build $name" "$T_EXAMPLE" "$dir" build . "-out:$out/example_$name"
		done
		(( found )) || RESULTS+=("SKIP  examples (no subdirectories with .odin files)")
	else
		RESULTS+=("SKIP  examples (none present or WEAVE_SKIP_EXAMPLES=1)")
	fi

	live_after="$(tree_hash "$REPO_ROOT")"

	echo
	echo "---- summary ----"
	printf '%s\n' "${RESULTS[@]}"
	if [[ "$live_before" == "$live_after" ]]; then
		echo "live tree: unchanged during run"
	else
		echo "live tree: changed during run; results describe the snapshot above"
	fi
	if (( FAILURES > 0 )); then
		echo "RESULT: FAILED ($FAILURES step(s))"
		return 1
	fi
	echo "RESULT: PASSED"
	return 0
}

main "$@"
