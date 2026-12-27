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

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
readonly TOOLS_DIR="$REPO_ROOT/.tools"
readonly NASM_HELPER="$SCRIPT_DIR/with-nasm.sh"
readonly VERSION_FILE="$REPO_ROOT/odin-version.txt"
readonly ODIN_BIN="${WEAVE_ODIN:-$HOME/Development/SDK/Odin/odin}"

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

# Normalise a path for comparison: resolve symlinks, drop trailing slash.
canon() {
	local p
	p="$(realpath -m -- "$1")" || return 1
	printf '%s\n' "${p%/}"
}

verify_compiler() {
	[[ -f "$ODIN_BIN" && -x "$ODIN_BIN" ]] || die "compiler not executable: $ODIN_BIN"
	[[ -f "$VERSION_FILE" ]] || die "missing $VERSION_FILE"

	local expected actual root_reported root_expected
	expected="$(head -n 1 "$VERSION_FILE")"

	# `odin version` prints "<argv0> version <version>"; the version is the last field.
	actual="$("$ODIN_BIN" version 2>/dev/null | awk '{print $NF}')"
	[[ "$actual" == "$expected" ]] ||
		die "version mismatch: compiler reports '$actual', odin-version.txt pins '$expected'"

	root_reported="$("$ODIN_BIN" root 2>/dev/null)" || die "'odin root' failed"
	root_expected="$(canon "$(dirname -- "$ODIN_BIN")")"
	[[ "$(canon "$root_reported")" == "$root_expected" ]] ||
		die "root mismatch: compiler root '$root_reported' is not '$root_expected'"
	[[ -d "$root_expected/core" && -d "$root_expected/base" ]] ||
		die "compiler root lacks core/ or base/: $root_expected"

	echo "compiler: $ODIN_BIN"
	echo "version:  $actual (matches odin-version.txt)"
	echo "root:     $root_expected"
}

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

# Run one step with a timeout. Output goes to a log that is shown only on failure.
# An empty test package is a SKIP, except while STRICT_TESTS=1 (tests/abi).
run_step() {
	local name="$1" secs="$2"
	shift 2
	local log="$WORK/logs/${name//[^A-Za-z0-9_.-]/_}.log" rc=0
	mkdir -p -- "$WORK/logs"

	echo "==> $name (timeout ${secs}s)"
	timeout --kill-after=10 "$secs" "$@" >"$log" 2>&1 || rc=$?

	if (( rc == 0 )); then
		RESULTS+=("PASS  $name")
	elif (( STRICT_TESTS == 0 )) && grep -q 'no procedures with @(test) attribute found' "$log"; then
		RESULTS+=("SKIP  $name (no @(test) procedures yet)")
	elif (( rc == 124 || rc == 137 )); then
		RESULTS+=("FAIL  $name (timed out after ${secs}s)")
		FAILURES=$((FAILURES + 1))
		tail -n 40 "$log"
	else
		RESULTS+=("FAIL  $name (exit $rc)")
		FAILURES=$((FAILURES + 1))
		tail -n 40 "$log"
	fi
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
	run_step "check ." "$T_CHECK" \
		bash -c 'cd "$1" && exec "$2" check . -no-entry-point' _ "$src" "$ODIN_BIN"

	# obj mode writes one object per package and file, named weave-<pkg>-<file>.o,
	# into the directory of -out. There is no single weave.o.
	run_step "build object" "$T_BUILD" \
		bash -c 'cd "$1" && "$2" build . -build-mode:obj -no-entry-point -out:"$3/weave.o" &&
			compgen -G "$3/weave-*.o" >/dev/null || { echo "no weave-*.o objects produced in $3" >&2; exit 1; }' \
		_ "$src" "$ODIN_BIN" "$out"

	run_step "test debug" "$T_TEST_DEBUG" \
		bash -c 'cd "$1" && exec "$2" test . -debug -out:"$3/test_debug"' _ "$src" "$ODIN_BIN" "$out"

	run_step "test speed" "$T_TEST_SPEED" \
		bash -c 'cd "$1" && exec "$2" test . -o:speed -out:"$3/test_speed"' _ "$src" "$ODIN_BIN" "$out"

	# Public API tests compile from a separate package importing the source tree.
	# host_loop is another external package when its lane is present.
	for consumer_pkg in tests/consumer tests/host_loop archivefs; do
		[[ -d "$src/$consumer_pkg" ]] || die "required external test package missing: $consumer_pkg"
		STRICT_TESTS=1
		consumer_name="${consumer_pkg#tests/}"
		run_step "consumer $consumer_name debug" "$T_TEST_DEBUG" \
			bash -c 'cd "$1" && exec "$2" test "$3" -debug -out:"$4/consumer_'"$consumer_name"'_debug"' \
			_ "$src" "$ODIN_BIN" "$consumer_pkg" "$out"
		run_step "consumer $consumer_name speed" "$T_TEST_SPEED" \
			bash -c 'cd "$1" && exec "$2" test "$3" -o:speed -out:"$4/consumer_'"$consumer_name"'_speed"' \
			_ "$src" "$ODIN_BIN" "$consumer_pkg" "$out"
		STRICT_TESTS=0
	done

	# containerfs is a gating test package, debug and speed, with the same strict
	# rules as the consumer packages. A missing directory is a setup error.
	[[ -d "$src/containerfs" ]] || die "required test package missing: containerfs"
	STRICT_TESTS=1
	run_step "containerfs debug" "$T_TEST_DEBUG" \
		bash -c 'cd "$1" && exec "$2" test containerfs -debug -out:"$3/containerfs_debug"' \
		_ "$src" "$ODIN_BIN" "$out"
	run_step "containerfs speed" "$T_TEST_SPEED" \
		bash -c 'cd "$1" && exec "$2" test containerfs -o:speed -out:"$3/containerfs_speed"' \
		_ "$src" "$ODIN_BIN" "$out"
	STRICT_TESTS=0

	# tests/abi is a separate package with the real fiber switch tests. It is run
	# as documented in tests/abi/fiber_abi_test.odin, with one runner thread. Missing
	# or empty tests are failures here, not skips.
	STRICT_TESTS=1
	run_step "abi test debug" "$T_TEST_DEBUG" \
		bash -c 'cd "$1" && exec "$2" test tests/abi -debug -define:ODIN_TEST_THREADS=1 -out:"$3/abi_test_debug"' \
		_ "$src" "$ODIN_BIN" "$out"
	run_step "abi test speed" "$T_TEST_SPEED" \
		bash -c 'cd "$1" && exec "$2" test tests/abi -o:speed -define:ODIN_TEST_THREADS=1 -out:"$3/abi_test_speed"' \
		_ "$src" "$ODIN_BIN" "$out"
	STRICT_TESTS=0

	# Examples: each subdirectory of examples/ holding .odin files.
	if [[ "${WEAVE_SKIP_EXAMPLES:-0}" != "1" && -d "$src/examples" ]]; then
		local dir name found=0
		for dir in "$src"/examples/*/; do
			[[ -d "$dir" ]] || continue
			compgen -G "$dir*.odin" >/dev/null || continue
			found=1
			name="$(basename -- "$dir")"
			run_step "example check $name" "$T_EXAMPLE" \
				bash -c 'cd "$1" && exec "$2" check .' _ "$dir" "$ODIN_BIN"
			run_step "example build $name" "$T_EXAMPLE" \
				bash -c 'cd "$1" && exec "$2" build . -out:"$3/example_$4"' \
				_ "$dir" "$ODIN_BIN" "$out" "$name"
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
