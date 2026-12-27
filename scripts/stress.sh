#!/usr/bin/env bash
# Repeated concurrent-runner and external-consumer checks for Weave and containerfs.
# Runs only from an isolated source snapshot and bounds each Odin process.
#
# Environment: WEAVE_ODIN (compiler path), STRESS_RUNS (default 2),
# STRESS_TIMEOUT (seconds per Odin invocation, default 300).
set -uo pipefail
ulimit -c 0

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
readonly ODIN_BIN="${WEAVE_ODIN:-$HOME/Development/SDK/Odin/odin}"
readonly RUNS="${STRESS_RUNS:-2}"
readonly LIMIT="${STRESS_TIMEOUT:-300}"
readonly VERSION_FILE="$REPO_ROOT/odin-version.txt"
readonly WORK_BASE="$REPO_ROOT/.tools/tmp"
WORK=""
FAILURES=0
declare -a RESULTS=()

die() { echo "setup error: $*" >&2; exit 2; }
cleanup() { [[ -z "$WORK" || ! -d "$WORK" ]] || rm -rf -- "$WORK"; }
trap cleanup EXIT INT TERM

canon() { local p; p="$(realpath -m -- "$1")" || return 1; printf '%s\n' "${p%/}"; }

verify_tools() {
	[[ -x "$ODIN_BIN" ]] || die "compiler not executable: $ODIN_BIN"
	[[ -r "$VERSION_FILE" ]] || die "missing $VERSION_FILE"
	local expected actual root expected_root nasm current
	expected="$(head -n 1 "$VERSION_FILE")"
	actual="$("$ODIN_BIN" version 2>/dev/null | awk '{print $NF}')"
	[[ "$actual" == "$expected" ]] || die "compiler version mismatch: expected $expected, got $actual"
	root="$("$ODIN_BIN" root 2>/dev/null)" || die "odin root failed"
	expected_root="$(canon "$(dirname -- "$ODIN_BIN")")"
	[[ "$(canon "$root")" == "$expected_root" ]] || die "compiler root mismatch: $root"
	nasm="$("$SCRIPT_DIR/with-nasm.sh" --which)" || die "no usable NASM"
	current="$(command -v nasm 2>/dev/null || true)"
	if [[ "$current" != "$nasm" ]]; then export PATH="$(dirname -- "$nasm"):$PATH"; fi
	echo "compiler: $ODIN_BIN ($actual)"
	echo "nasm: $nasm ($("$nasm" -v | head -n 1))"
}

build_and_run() {
	local label="$1" package="$2" mode="$3" threads="$4" binary="$WORK/out/$1" log="$WORK/logs/${1//[^A-Za-z0-9_.-]/_}.log" rc=0
	echo "==> $label compile+run (timeout ${LIMIT}s)"
	(
		ulimit -c 0
		cd -- "$WORK/src"
		exec timeout --signal=TERM --kill-after=5 "$LIMIT" "$ODIN_BIN" test "$package" "$mode" \
			-keep-executable "-define:ODIN_TEST_THREADS=$threads" "-out:$binary"
	) >"$log" 2>&1 || rc=$?
	if (( rc == 0 )); then
		if [[ ! -x "$binary" ]]; then
			RESULTS+=("FAIL  $label (test executable missing after successful build)")
			FAILURES=$((FAILURES + 1))
			return 1
		fi
		RESULTS+=("PASS  $label")
	else
		if (( rc == 124 || rc == 137 )); then RESULTS+=("FAIL  $label (watchdog ${LIMIT}s)")
		else RESULTS+=("FAIL  $label (exit $rc)"); fi
		FAILURES=$((FAILURES + 1))
		tail -n 60 "$log"
		return 1
	fi
}

run_binary() {
	local label="$1" binary="$2" log="$WORK/logs/${1//[^A-Za-z0-9_.-]/_}.log" rc=0
	echo "==> $label (timeout ${LIMIT}s)"
	(
		ulimit -c 0
		cd -- "$WORK/src"
		exec timeout --signal=TERM --kill-after=5 "$LIMIT" "$binary"
	) >"$log" 2>&1 || rc=$?
	if (( rc == 0 )); then
		RESULTS+=("PASS  $label")
	else
		if (( rc == 124 || rc == 137 )); then RESULTS+=("FAIL  $label (watchdog ${LIMIT}s)")
		else RESULTS+=("FAIL  $label (exit $rc)"); fi
		FAILURES=$((FAILURES + 1))
		tail -n 60 "$log"
	fi
}

main() {
	[[ "$RUNS" =~ ^[1-9][0-9]*$ ]] || die "STRESS_RUNS must be a positive integer"
	[[ "$LIMIT" =~ ^[1-9][0-9]*$ ]] || die "STRESS_TIMEOUT must be a positive integer"
	verify_tools
	mkdir -p -- "$WORK_BASE"
	WORK="$(mktemp -d "$WORK_BASE/stress.XXXXXX")" || die "cannot create private work directory"
	mkdir -p -- "$WORK/src" "$WORK/out" "$WORK/logs" "$WORK/tmp"
	export TMPDIR="$WORK/tmp"
	tar -C "$REPO_ROOT" --exclude=./.git --exclude=./.tools -cf - . | tar -C "$WORK/src" -xf - || die "snapshot copy failed"
	for required_package in tests/consumer tests/host_loop containerfs archivefs; do
		[[ -d "$WORK/src/$required_package" ]] || die "required external test package missing: $required_package"
	done
	echo "snapshot: $WORK/src"
	for config in "debug|-debug|4" "debug16|-debug|16" "speed|-o:speed|4" "speed16|-o:speed|16"; do
		IFS='|' read -r name mode threads <<<"$config"
		for package in . tests/consumer tests/host_loop containerfs archivefs; do
			package_name="root"
			[[ "$package" == . ]] || package_name="${package#tests/}"
			label="${package_name}_${name}"
			if build_and_run "$label" "$package" "$mode" "$threads"; then
				for (( repeat = 2; repeat <= RUNS; repeat++ )); do
					run_binary "${label}_repeat_${repeat}" "$WORK/out/$label"
				done
			fi
		done
	done
	echo
	printf '%s\n' "${RESULTS[@]}"
	if (( FAILURES )); then echo "RESULT: FAILED ($FAILURES invocation(s))"; return 1; fi
	echo "RESULT: PASSED"
}

main "$@"
