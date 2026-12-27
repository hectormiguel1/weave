#!/usr/bin/env bash
# Cross-check and run Weave on Windows amd64 using the pinned Odin compiler,
# a local MinGW CRT/sysroot, clang/LLD and Wine. No global tool or PATH changes.
set -uo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
readonly TOOLS_DIR="$REPO_ROOT/.tools/windows"
readonly REPORT_DIR="$REPO_ROOT/.tools/reports"
readonly ODIN_BIN="${WEAVE_ODIN:-$HOME/Development/SDK/Odin/odin}"
readonly CLANG_BIN="${WEAVE_WINDOWS_CLANG:-$(command -v clang 2>/dev/null || true)}"
readonly T_CHECK="${WEAVE_WINDOWS_T_CHECK:-120}"
readonly T_BUILD="${WEAVE_WINDOWS_T_BUILD:-180}"
readonly T_TEST="${WEAVE_WINDOWS_T_TEST:-300}"
readonly T_EXAMPLE="${WEAVE_WINDOWS_T_EXAMPLE:-180}"

STRICT_RUN=0
CHECK_ONLY=0
BUILD_ONLY=0
FAILURES=0
declare -a RESULTS=()

usage() {
	cat <<'USAGE'
Usage: scripts/check-windows.sh [--strict-run | --build-only | --check-only]

Checks Windows amd64 packages, builds the root and external test suites in
debug and speed modes, builds selected examples, and runs them via Wine when
available. Without Wine, execution is reported as skipped. --strict-run makes
that skip a failure. --build-only skips executions; --check-only runs type
checks and does not require the MinGW linker toolchain.

Tool overrides:
  WEAVE_ODIN                    pinned Odin binary
  WEAVE_WINDOWS_CLANG           clang executable
  WEAVE_WINDOWS_MINGW_USR       MinGW package usr root
  WEAVE_WINDOWS_MINGW_SYSROOT   MinGW x86_64-w64-mingw32 directory
  WEAVE_WINDOWS_GCC_LIB         MinGW GCC runtime library directory
  WEAVE_WINDOWS_WINE            Wine executable
  WEAVE_WINDOWS_WINEPREFIX      Wine prefix (default: project-private .tools/windows/wineprefix)
USAGE
}

die() {
	echo "setup error: $*" >&2
	exit 2
}

while (($#)); do
	case "$1" in
	--strict-run) STRICT_RUN=1 ;;
	--build-only) BUILD_ONLY=1 ;;
	--check-only) CHECK_ONLY=1 ;;
	-h | --help) usage; exit 0 ;;
	*) die "unknown option: $1" ;;
	esac
	shift
done
if (( CHECK_ONLY && BUILD_ONLY )); then
	die "--check-only and --build-only cannot be combined"
fi

verify_compiler() {
	[[ -x "$ODIN_BIN" ]] || die "compiler not executable: $ODIN_BIN"
	local expected actual root_expected root_reported
	expected="$(head -n 1 "$REPO_ROOT/odin-version.txt")"
	actual="$("$ODIN_BIN" version 2>/dev/null | awk '{print $NF}')"
	[[ "$actual" == "$expected" ]] || die "compiler version '$actual' does not match $expected"
	root_reported="$("$ODIN_BIN" root 2>/dev/null)" || die "odin root failed"
	root_expected="$(realpath -m -- "$(dirname -- "$ODIN_BIN")")"
	[[ "$(realpath -m -- "$root_reported")" == "$root_expected" ]] ||
		die "compiler root '$root_reported' is not next to the pinned binary"
	[[ -d "$root_expected/core" && -d "$root_expected/base" ]] || die "pinned SDK lacks core/ or base/"
	echo "compiler: $ODIN_BIN ($actual)"
	echo "root:     $root_expected"
}

locate_mingw() {
	MINGW_USR="${WEAVE_WINDOWS_MINGW_USR:-}"
	if [[ -z "$MINGW_USR" ]]; then
		local candidate
		for candidate in /usr /usr/local; do
			if [[ -f "$candidate/x86_64-w64-mingw32/lib/libkernel32.a" ]]; then
				MINGW_USR="$candidate"
				break
			fi
		done
	fi
	[[ -n "$MINGW_USR" && -d "$MINGW_USR" ]] || die "MinGW sysroot not found; set WEAVE_WINDOWS_MINGW_USR"
	MINGW_SYSROOT="${WEAVE_WINDOWS_MINGW_SYSROOT:-$MINGW_USR/x86_64-w64-mingw32}"
	[[ -d "$MINGW_SYSROOT/lib" ]] || die "missing MinGW library directory: $MINGW_SYSROOT/lib"
	MINGW_GCC_LIB="${WEAVE_WINDOWS_GCC_LIB:-}"
	if [[ -z "$MINGW_GCC_LIB" ]]; then
		local gcc_root="$MINGW_USR/lib/gcc/x86_64-w64-mingw32"
		MINGW_GCC_LIB="$(find "$gcc_root" -mindepth 1 -maxdepth 1 -type d -name '*-win32' -print -quit 2>/dev/null)"
		[[ -n "$MINGW_GCC_LIB" ]] ||
			MINGW_GCC_LIB="$(find "$gcc_root" -mindepth 1 -maxdepth 1 -type d -print -quit 2>/dev/null)"
	fi
	[[ -d "$MINGW_GCC_LIB" ]] || die "missing MinGW GCC runtime library directory; set WEAVE_WINDOWS_GCC_LIB"
	[[ -n "$CLANG_BIN" && -x "$CLANG_BIN" ]] || die "clang not found; set WEAVE_WINDOWS_CLANG"
	command -v timeout >/dev/null 2>&1 || die "timeout command not found"
	echo "clang:    $CLANG_BIN"
	echo "MinGW:    $MINGW_SYSROOT"
	echo "GCC libs: $MINGW_GCC_LIB"
}

locate_wine() {
	WINE_BIN="${WEAVE_WINDOWS_WINE:-$(command -v wine 2>/dev/null || true)}"
	WINE_PREFIX="${WEAVE_WINDOWS_WINEPREFIX:-$TOOLS_DIR/wineprefix}"
	if [[ -n "$WINE_BIN" && -x "$WINE_BIN" ]]; then
		echo "Wine:     $WINE_BIN"
		echo "prefix:   $WINE_PREFIX"
	else
		WINE_BIN=""
		echo "Wine:     unavailable"
	fi
}

step() {
	local kind="$1" name="$2" seconds="$3"
	shift 3
	local safe="${kind,,}-${name//[^A-Za-z0-9_.-]/_}" log="$REPORT_DIR/windows-${kind,,}-${name//[^A-Za-z0-9_.-]/_}.log" rc=0
	echo "==> $kind: $name (timeout ${seconds}s)" >&2
	timeout --kill-after=10 "$seconds" "$@" >"$log" 2>&1 || rc=$?
	if (( rc == 0 )); then
		RESULTS+=("PASS $kind $name")
		return 0
	fi
	if (( rc == 124 || rc == 137 )); then
		RESULTS+=("FAIL $kind $name (timed out after ${seconds}s)")
	else
		RESULTS+=("FAIL $kind $name (exit $rc)")
	fi
	FAILURES=$((FAILURES + 1))
	tail -n 30 "$log" >&2
	return "$rc"
}

check_package() {
	local pkg="$1"
	step CHECK "$pkg" "$T_CHECK" "$ODIN_BIN" check "$pkg" -target:windows_amd64 -no-entry-point || true
}

make_support_object() {
	local output="$TOOLS_DIR/build/check/win-support.o"
	mkdir -p "$(dirname -- "$output")"
	printf '%s\n' \
		'int _fltused = 0;' \
		'__asm__(".text\n.globl __chkstk\n__chkstk:\n jmp ___chkstk_ms");' |
		"$CLANG_BIN" --target=x86_64-w64-windows-gnu --sysroot="$MINGW_SYSROOT" -O2 -c -x c -o "$output" - || return $?
	SUPPORT_OBJECT="$output"
}

build_odin_objects() {
	local action="$1" pkg="$2" label="$3"
	shift 3
	local outdir="$TOOLS_DIR/build/check/$label/obj"
	mkdir -p "$outdir"
	rm -f -- "$outdir"/*.obj
	step BUILD "$label objects" "$T_BUILD" \
		"$ODIN_BIN" "$action" "$pkg" -target:windows_amd64 -build-mode:obj -use-single-module \
		-define:ODIN_TEST_THREADS=1 "$@" -out:"$outdir/$label.obj" || return 1
	LAST_OBJDIR="$outdir"
}

link_odin_objects() {
	local objdir="$1" label="$2"
	local exe="$TOOLS_DIR/build/check/$label/$label.exe"
	local temp_exe="$exe.tmp"
	local -a objects=()
	shopt -s nullglob
	objects=("$objdir"/*.obj)
	shopt -u nullglob
	if ((${#objects[@]} == 0)); then
		echo "no COFF objects in $objdir" >&2
		RESULTS+=("FAIL LINK $label (no COFF objects in $objdir)")
		FAILURES=$((FAILURES + 1))
		return 1
	fi
	rm -f -- "$temp_exe"
	step LINK "$label" "$T_BUILD" \
		"$CLANG_BIN" --target=x86_64-w64-windows-gnu --sysroot="$MINGW_SYSROOT" -O2 -fuse-ld=lld \
		-L"$MINGW_GCC_LIB" -municode "${objects[@]}" "$SUPPORT_OBJECT" \
		-lbcrypt -lntdll -lsynchronization -lgdi32 -lshell32 -luser32 -lws2_32 -ldnsapi -lmswsock -licu \
		-o "$temp_exe" || { rm -f -- "$temp_exe"; return 1; }
	if ! mv -f -- "$temp_exe" "$exe"; then
		RESULTS+=("FAIL LINK $label (could not replace $exe)")
		FAILURES=$((FAILURES + 1))
		return 1
	fi
	LAST_EXE="$exe"
}

# Wine can ship real ICU 68 alongside a system icu.dll whose calendar
# exports abort. Forward only the two SDK timezone calls in a private Wine
# run directory. The original PE still imports the Windows system library.
prepare_wine_icu() {
	local src="$1" dir="$2"
	mkdir -p "$dir" || return 1
	cp --remove-destination "$src"/{icuin,icuuc,icudt}68.dll "$dir/" || return 1
	printf '%s\n' 'LIBRARY icu.dll' EXPORTS \
		'ucal_getDefaultTimeZone=icuin68.ucal_getDefaultTimeZone_68' \
		'ucal_getWindowsTimeZoneID=icuin68.ucal_getWindowsTimeZoneID_68' >"$dir/icu.def" || return 1
	"$CLANG_BIN" --target=x86_64-w64-windows-gnu -x c -c /dev/null -o "$dir/empty.obj" || return 1
	lld-link /noentry /dll /machine:x64 /def:"$dir/icu.def" /out:"$dir/icu.dll" "$dir/empty.obj"
}

execute_windows() {
	local label="$1" exe="$2"
	local seconds="$T_EXAMPLE" log="$REPORT_DIR/windows-execute-${label//[^A-Za-z0-9_.-]/_}.log" rc=0
	[[ "$label" == test-* ]] && seconds="$T_TEST"
	if (( BUILD_ONLY )); then
		RESULTS+=("SKIP EXECUTE $label (--build-only)")
		return 0
	fi
	if [[ -z "$WINE_BIN" ]]; then
		if (( STRICT_RUN )); then
			RESULTS+=("FAIL EXECUTE $label (Wine unavailable; --strict-run)")
			FAILURES=$((FAILURES + 1))
		else
			RESULTS+=("SKIP EXECUTE $label (Wine unavailable)")
		fi
		return 0
	fi
	echo "==> EXECUTE: $label (timeout ${seconds}s)" >&2
	local overrides='mscoree,mshtml=' icu="${WINE_BIN%/*}/../lib/wine/icu/x86_64-windows"
	if [[ "$label" == test-archivefs-* && -f "$icu/icuin68.dll" ]]; then
		local dir="${exe%/*}/wine-icu"
		echo "    forwarding ZIP timezone calls to Wine's bundled ICU 68"
		prepare_wine_icu "$icu" "$dir" && cp "$exe" "$dir/" || die "could not prepare Wine ICU"
		exe="$dir/${exe##*/}"
		overrides+=';icu=n'
	fi
	timeout --kill-after=10 "$seconds" env WINEPREFIX="$WINE_PREFIX" WINEDEBUG=-all WINEDLLOVERRIDES="$overrides" \
		"$WINE_BIN" "$exe" >"$log" 2>&1 || rc=$?
	# A Wine abort can exit zero before the test runner prints its summary.
	if [[ "$label" == test-* && "$rc" == 0 ]] && ! grep -Eq 'Finished [1-9][0-9]* tests? .*successful' "$log"; then
		echo "missing successful test summary" >>"$log"
		rc=1
	fi
	if (( rc == 0 )); then
		RESULTS+=("PASS EXECUTE $label")
	else
		if (( rc == 124 || rc == 137 )); then
			RESULTS+=("FAIL EXECUTE $label (timed out after ${seconds}s)")
		else
			RESULTS+=("FAIL EXECUTE $label (exit $rc)")
		fi
		FAILURES=$((FAILURES + 1))
		tail -n 30 "$log" >&2
	fi
	{
		printf '\n===== %s (exit %s) =====\n' "$label" "$rc"
		cat "$log"
	} >>"$REPORT_DIR/windows-wine.log"
	return 0
}

main() {
	cd -- "$REPO_ROOT" || die "cannot enter project root"
	local pkg safe mode label objdir name exe
	local -a mode_flags=()
	verify_compiler
	mkdir -p "$REPORT_DIR" "$TOOLS_DIR/build/check"
	if (( ! CHECK_ONLY && ! BUILD_ONLY )); then
		: >"$REPORT_DIR/windows-wine.log"
		{
			printf 'Windows amd64 Wine validation · %s\n' "$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
			printf 'Compiler: %s\n' "$ODIN_BIN"
		} >>"$REPORT_DIR/windows-wine.log"
	fi

	if (( ! BUILD_ONLY )); then
		for pkg in . containerfs archivefs tests/consumer tests/host_loop ports/windows \
			examples/hello examples/futures examples/scopes examples/parallel \
			examples/host_loop examples/ui_queue examples/fan_in examples/service examples/process \
			examples/virtual_files examples/nested_pack examples/compressed_pack; do
			check_package "$pkg"
		done
	fi
	(( CHECK_ONLY )) && return

	locate_mingw
	locate_wine
	make_support_object || die "failed to build MinGW linker support object"

	for pkg in . containerfs archivefs tests/consumer tests/host_loop; do
		safe="${pkg//\//_}"
		[[ "$safe" == "." ]] && safe="root"
		for mode in debug speed; do
			mode_flags=()
			if [[ "$mode" == debug ]]; then mode_flags=(-debug); else mode_flags=(-o:speed); fi
			label="test-$safe-$mode"
			build_odin_objects test "$pkg" "$label" "${mode_flags[@]}" || continue
			link_odin_objects "$LAST_OBJDIR" "$label" || continue
			execute_windows "$label" "$LAST_EXE"
		done
	done
	for name in hello futures scopes parallel host_loop ui_queue fan_in service process virtual_files nested_pack compressed_pack; do
		objdir="$TOOLS_DIR/build/check/example-$name/obj"
		mkdir -p "$objdir"
		rm -f -- "$objdir"/*.obj
		if ! step BUILD "example-$name objects" "$T_BUILD" \
			"$ODIN_BIN" build "examples/$name" -target:windows_amd64 -build-mode:obj -use-single-module -out:"$objdir/$name.obj"; then
			continue
		fi
		link_odin_objects "$objdir" "example-$name" || continue
		execute_windows "example-$name" "$LAST_EXE"
	done

	objdir="$TOOLS_DIR/build/check/ports-windows-roundtrip/obj"
	mkdir -p "$objdir"
	rm -f -- "$objdir"/*.obj
	if step BUILD "ports-windows-roundtrip objects" "$T_BUILD" \
		"$ODIN_BIN" build ports/windows -target:windows_amd64 -build-mode:obj -use-single-module -out:"$objdir/roundtrip.obj"; then
		if link_odin_objects "$objdir" "ports-windows-roundtrip"; then
			execute_windows "ports-windows-roundtrip" "$LAST_EXE"
		fi
	fi
}

main "$@"

echo
printf '%s\n' "Windows validation results:"
for result in "${RESULTS[@]}"; do echo "  $result"; done
if (( FAILURES > 0 )); then
	echo "$FAILURES Windows validation step(s) failed; per-step logs are in $REPORT_DIR" >&2
	if (( ! CHECK_ONLY && ! BUILD_ONLY )); then
		{
			printf '\n===== summary =====\n'
			for result in "${RESULTS[@]}"; do printf '%s\n' "$result"; done
		} >>"$REPORT_DIR/windows-wine.log"
	fi
	exit 1
fi
if (( ! CHECK_ONLY && ! BUILD_ONLY )); then
	{
		printf '\n===== summary =====\n'
		for result in "${RESULTS[@]}"; do printf '%s\n' "$result"; done
	} >>"$REPORT_DIR/windows-wine.log"
	echo "Detailed Wine output: $REPORT_DIR/windows-wine.log"
else
	echo "Windows Wine report left unchanged."
fi
