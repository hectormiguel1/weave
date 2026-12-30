# Shared compiler checks for the validation scripts. Callers define
# VERSION_FILE and die before sourcing this file.

ODIN_BIN="${WEAVE_ODIN:-$HOME/Development/SDK/Odin/odin}"
[[ "$ODIN_BIN" == /* ]] || ODIN_BIN="$PWD/$ODIN_BIN"
readonly ODIN_BIN

verify_compiler() {
	[[ -f "$ODIN_BIN" && -x "$ODIN_BIN" ]] || die "compiler not executable: $ODIN_BIN"
	[[ -f "$VERSION_FILE" ]] || die "missing $VERSION_FILE"

	local expected actual root_reported root_reported_raw odin_dir
	expected="$(head -n 1 "$VERSION_FILE")"
	actual="$("$ODIN_BIN" version 2>/dev/null | awk '{print $NF}')"
	[[ "$actual" == "$expected" ]] ||
		die "version mismatch: compiler reports '$actual', odin-version.txt pins '$expected'"

	odin_dir="$(cd -P -- "$(dirname -- "$ODIN_BIN")" 2>/dev/null && pwd -P)" ||
		die "cannot resolve compiler directory: $ODIN_BIN"
	root_reported_raw="$("$ODIN_BIN" root 2>/dev/null)" || die "'odin root' failed"
	root_reported="$(cd -P -- "$root_reported_raw" 2>/dev/null && pwd -P)" ||
		die "compiler root is not a directory: $root_reported_raw"
	[[ "$root_reported" == "$odin_dir" ]] ||
		die "root mismatch: compiler root '$root_reported_raw' is not '$odin_dir'"
	[[ -d "$odin_dir/core" && -d "$odin_dir/base" ]] ||
		die "compiler root lacks core/ or base/: $odin_dir"

	echo "compiler: $ODIN_BIN"
	echo "version:  $actual (matches odin-version.txt)"
	echo "root:     $odin_dir"
}

# Linux check scripts use this handler. Empty test packages are skipped unless
# STRICT_TESTS is set.
run_step() {
	local name="$1" secs="$2"
	shift 2
	local log="$WORK/logs/${name//[^A-Za-z0-9_.-]/_}.log" rc=0
	mkdir -p -- "$WORK/logs"

	echo "==> $name (timeout ${secs}s)"
	timeout --kill-after=10 "$secs" "$@" >"$log" 2>&1 || rc=$?

	if (( rc == 0 )); then
		RESULTS+=("PASS  $name")
	elif (( ${STRICT_TESTS:-0} == 0 )) &&
		grep -q 'no procedures with @(test) attribute found' "$log"; then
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

# Change directory in the timed process, keeping results in the caller's shell.
odin_step() {
	local name=$1 timeout=$2 dir=$3
	shift 3
	run_step "$name" "$timeout" bash -c 'cd "$1" && shift && exec "$@"' _ "$dir" "$ODIN_BIN" "$@"
}
