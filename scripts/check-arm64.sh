#!/usr/bin/env bash
# Checks for the Linux arm64 (AArch64) fiber backend.
#
#   scripts/check-arm64.sh                 run every step that the local tools allow
#   scripts/check-arm64.sh --install-emulator
#                                          fetch and verify qemu-user, capstone and the
#                                          aarch64 glibc sysroot into .tools/arm64/ (no
#                                          system changes; needs curl, gpg, zstd, bsdtar)
#
# Steps:
#   1. compiler: the pinned SDK odin (odin-version.txt), never a PATH `odin`
#   2. assembler: fiber_linux_arm64.asm and the test helpers assemble with
#      clang --target=aarch64-linux-gnu; the disassembly must contain the
#      expected save/restore instructions and no relocations may be left
#   3. isolated subset: only the arm64 fiber files and tests/abi_arm64 are copied
#      into a private directory, so unrelated in-progress edits in the live
#      tree cannot break these checks
#   4. odin check and build (obj) of the subset for linux_arm64
#   5. odin check of the root package from a full snapshot of the tree
#      (no .git, no .tools) for linux_arm64; gating
#   6. odin check of each examples/ package for linux_arm64
#   7. odin build -build-mode:test of tests/abi_arm64 and of the root package,
#      debug and speed, linked with clang's aarch64 driver and the glibc sysroot
#   8. odin build of each example, linked the same way
#   9. run every test binary and example under qemu-aarch64 user-mode emulation;
#      an example passes when it exits 0
#      each binary runs in the temporary directory, so a core dump is removed on exit
#
# Steps 7 to 9 need the emulator and sysroot. When they are missing they are
# reported as SKIP; set WEAVE_ARM64_REQUIRE_RUN=1 to make a SKIP a failure.
#
# Environment overrides:
#   WEAVE_ODIN                compiler binary        (default: $HOME/Development/SDK/Odin/odin)
#   WEAVE_CLANG               clang driver           (default: clang)
#   WEAVE_OBJDUMP             llvm-objdump           (default: llvm-objdump)
#   WEAVE_QEMU_AARCH64        qemu-aarch64 binary    (default: .tools/arm64/qemu/usr/bin, then PATH)
#   WEAVE_ARM64_SYSROOT       aarch64 sysroot usr/aarch64-linux-gnu directory
#                             (default: .tools/arm64/sysroot/usr/aarch64-linux-gnu)
#   WEAVE_ARCH_MIRROR         base URL ending in /extra/os/x86_64 for --install-emulator
#   WEAVE_ARM64_REQUIRE_RUN=1 treat missing emulator or sysroot as a failure
#   WEAVE_ARM64_ROOT_THREADS=n     test threads for the root package under qemu (default 4)
#   T_CHECK, T_BUILD, T_TEST_BUILD, T_TEST_RUN, T_EXAMPLE, T_EXAMPLE_RUN
#                             seconds per step
#
# Exit status: 0 when every executed step passes, 1 when a step fails, 2 for setup errors.
# Temporary files live under .tools/arm64/tmp and are removed on exit.

set -uo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
readonly ARM_DIR="$REPO_ROOT/.tools/arm64"
readonly VERSION_FILE="$REPO_ROOT/odin-version.txt"
readonly ODIN_BIN="${WEAVE_ODIN:-$HOME/Development/SDK/Odin/odin}"
readonly CLANG_BIN="${WEAVE_CLANG:-clang}"
readonly OBJDUMP_BIN="${WEAVE_OBJDUMP:-llvm-objdump}"
readonly TARGET=linux_arm64
readonly CLANG_TARGET=aarch64-linux-gnu
readonly KEYRING="/usr/share/pacman/keyrings/archlinux.gpg"
readonly MIRRORLIST="/etc/pacman.d/mirrorlist"

readonly T_CHECK="${T_CHECK:-120}"
readonly T_BUILD="${T_BUILD:-120}"
readonly T_TEST_BUILD="${T_TEST_BUILD:-300}"
readonly T_TEST_RUN="${T_TEST_RUN:-300}"
readonly T_EXAMPLE="${T_EXAMPLE:-300}"
readonly T_EXAMPLE_RUN="${T_EXAMPLE_RUN:-300}"
# Test-runner threads for the root package under emulation. See docs/ARM64.md.
readonly ROOT_TEST_THREADS="${WEAVE_ARM64_ROOT_THREADS:-4}"

WORK=""
FAILURES=0
declare -a RESULTS=()
SR_DIR=""
QEMU_BIN=""
QEMU_LIBDIR=""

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

# ---------------------------------------------------------------------------
# --install-emulator: qemu-user (qemu-aarch64), capstone (its runtime library)
# and the aarch64 glibc sysroot, all from Arch's `extra` repository. Each
# package's sha256 must match the repository database entry, and its detached
# signature must verify against the Arch keyring that pacman installs. The
# database itself is unsigned, so its trust comes from the signed packages.

install_emulator() {
	local tool
	for tool in curl gpg zstd bsdtar sha256sum; do
		command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
	done
	[[ -r "$KEYRING" ]] || die "missing Arch keyring: $KEYRING"

	local base="${WEAVE_ARCH_MIRROR:-}"
	if [[ -z "$base" ]]; then
		[[ -r "$MIRRORLIST" ]] || die "no $MIRRORLIST; set WEAVE_ARCH_MIRROR=<base URL>/extra/os/x86_64"
		base="$(awk -F'= *' '/^[[:space:]]*Server[[:space:]]*=/ { print $2; exit }' "$MIRRORLIST")"
		base="${base//\$repo/extra}"
		base="${base//\$arch/x86_64}"
	fi
	base="${base%/}"
	[[ "$base" == https://* ]] || die "mirror must be an https URL: $base"

	mkdir -p -- "$ARM_DIR/tmp"
	local stage
	stage="$(mktemp -d "$ARM_DIR/tmp/install.XXXXXX")" || die "mktemp failed"
	trap 'rm -rf -- "$stage"' RETURN

	local gnupg="$ARM_DIR/gpg"
	rm -rf -- "$gnupg"
	mkdir -p -m 700 -- "$gnupg"
	gpg --homedir "$gnupg" --batch --quiet --no-default-keyring \
		--keyring "$gnupg/arch.kbx" --import "$KEYRING" || die "cannot import $KEYRING"

	curl -fsSL --proto '=https' --tlsv1.2 -o "$stage/extra.db.tar.gz" "$base/extra.db.tar.gz" ||
		die "cannot fetch extra.db.tar.gz from $base"
	mkdir -- "$stage/db"
	bsdtar -xf "$stage/extra.db.tar.gz" -C "$stage/db" || die "cannot read extra database"

	# Each package is fetched once into its own directory and unpacked into a
	# fixed destination. Only the named members are used.
	local prefix dir name fname sha dest
	for prefix in qemu-user capstone aarch64-linux-gnu-glibc; do
		dir=""
		local candidate
		for candidate in "$stage"/db/"$prefix"-[0-9]*/; do
			[[ -d "$candidate" ]] || continue
			dir="${candidate%/}"
		done
		[[ -n "$dir" ]] || die "no $prefix entry in the extra database"
		name="$(awk '/^%NAME%$/ { getline; print; exit }' "$dir/desc")"
		fname="$(awk '/^%FILENAME%$/ { getline; print; exit }' "$dir/desc")"
		sha="$(awk '/^%SHA256SUM%$/ { getline; print; exit }' "$dir/desc")"
		[[ "$name" == "$prefix" ]] || die "database entry name mismatch for $prefix"
		[[ "$fname" =~ ^[A-Za-z0-9._+~-]+-(x86_64|any)\.pkg\.tar\.zst$ ]] || die "unexpected package name: $fname"
		[[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "malformed SHA256 for $prefix"

		curl -fsSL --proto '=https' --tlsv1.2 -o "$stage/$fname" "$base/$fname" || die "download failed: $fname"
		curl -fsSL --proto '=https' --tlsv1.2 -o "$stage/$fname.sig" "$base/$fname.sig" || die "download failed: $fname.sig"
		printf '%s  %s\n' "$sha" "$fname" >"$stage/SHA256SUMS"
		(cd -- "$stage" && sha256sum -c --quiet SHA256SUMS) || die "sha256 mismatch for $fname"

		local status
		status="$(gpg --homedir "$gnupg" --batch --no-default-keyring --keyring "$gnupg/arch.kbx" \
			--status-fd 1 --verify "$stage/$fname.sig" "$stage/$fname" 2>/dev/null)" ||
			die "signature check failed for $fname"
		[[ "$status" == *"[GNUPG:] GOODSIG "* ]] || die "no good signature on $fname"
		echo "verified: $fname (sha256 and Arch packager signature)"

		case "$prefix" in
		qemu-user | capstone) dest="$ARM_DIR/qemu" ;;
		aarch64-linux-gnu-glibc) dest="$ARM_DIR/sysroot" ;;
		esac
		mkdir -p -- "$dest"
		zstd -dc -- "$stage/$fname" | tar -x -C "$dest" --exclude='.*' || die "unpack failed for $fname"
	done

	[[ -x "$ARM_DIR/qemu/usr/bin/qemu-aarch64" ]] || die "qemu-aarch64 missing after install"
	[[ -f "$ARM_DIR/sysroot/usr/aarch64-linux-gnu/lib/libc.so.6" ]] || die "aarch64 libc missing after install"
	echo "installed: $ARM_DIR/qemu/usr/bin/qemu-aarch64 ($(env LD_LIBRARY_PATH="$ARM_DIR/qemu/usr/lib" "$ARM_DIR/qemu/usr/bin/qemu-aarch64" -version | head -n 1))"
	echo "sysroot:   $ARM_DIR/sysroot/usr/aarch64-linux-gnu"
}

# ---------------------------------------------------------------------------

verify_compiler() {
	[[ -f "$ODIN_BIN" && -x "$ODIN_BIN" ]] || die "compiler not executable: $ODIN_BIN"
	[[ -f "$VERSION_FILE" ]] || die "missing $VERSION_FILE"

	local expected actual root_reported root_expected
	expected="$(head -n 1 "$VERSION_FILE")"
	actual="$("$ODIN_BIN" version 2>/dev/null | awk '{print $NF}')"
	[[ "$actual" == "$expected" ]] ||
		die "version mismatch: compiler reports '$actual', odin-version.txt pins '$expected'"

	root_reported="$("$ODIN_BIN" root 2>/dev/null)" || die "'odin root' failed"
	root_expected="$(realpath -m -- "$(dirname -- "$ODIN_BIN")")"
	[[ "$(realpath -m -- "$root_reported")" == "$root_expected" ]] ||
		die "root mismatch: compiler root '$root_reported' is not '$root_expected'"

	echo "compiler: $ODIN_BIN"
	echo "version:  $actual (matches odin-version.txt)"
}

# Locate the emulator and sysroot. Each is optional; missing ones only skip steps.
locate_emulator() {
	if [[ -n "${WEAVE_QEMU_AARCH64:-}" ]]; then
		QEMU_BIN="$WEAVE_QEMU_AARCH64"
	elif [[ -x "$ARM_DIR/qemu/usr/bin/qemu-aarch64" ]]; then
		QEMU_BIN="$ARM_DIR/qemu/usr/bin/qemu-aarch64"
	else
		QEMU_BIN="$(command -v qemu-aarch64 2>/dev/null || true)"
	fi
	QEMU_LIBDIR="$(dirname -- "$QEMU_BIN")/../lib"

	if [[ -n "${WEAVE_ARM64_SYSROOT:-}" ]]; then
		SR_DIR="$WEAVE_ARM64_SYSROOT"
	else
		SR_DIR="$ARM_DIR/sysroot/usr/aarch64-linux-gnu"
	fi
	[[ -f "$SR_DIR/lib/libc.so.6" ]] || SR_DIR=""
	[[ -n "$QEMU_BIN" && -x "$QEMU_BIN" ]] || QEMU_BIN=""

	echo "emulator: ${QEMU_BIN:-none}"
	echo "sysroot:  ${SR_DIR:-none}"
}

# Assemble the arm64 switch and its test helpers, then check the disassembly for
# the save/restore sequence and for absence of relocations that the linker would
# have to fix up.
check_assembly() {
	local asm="$REPO_ROOT/fiber_linux_arm64.asm" helpers="$REPO_ROOT/tests/abi_arm64/abi_helpers_linux_arm64.asm"
	local obj="$WORK/fiber_linux_arm64.o" dis="$WORK/fiber_linux_arm64.dis"
	local log="$WORK/logs/assembly.log"
	mkdir -p -- "$WORK/logs"

	echo "==> assembly (clang --target=$CLANG_TARGET)"
	(
		"$CLANG_BIN" --target="$CLANG_TARGET" -c "$asm" -o "$obj" &&
		"$CLANG_BIN" --target="$CLANG_TARGET" -c "$helpers" -o "$WORK/abi_helpers_linux_arm64.o" &&
		"$OBJDUMP_BIN" -d --no-show-raw-insn "$obj" >"$dis" &&
		"$OBJDUMP_BIN" -r "$obj" >"$WORK/fiber.relocs" &&
		grep -q 'FIBER_BOOTSTRAP_FRAME_SIZE :: 176' "$REPO_ROOT/fiber_posix.odin" &&
		grep -Eq 'sub[[:space:]]+sp, sp, #0xb0$' "$dis" || { echo "frame size instruction not found"; exit 1; }
		local pattern
		for pattern in \
			'msr.*fpcr' 'msr.*fpsr' 'mrs.*fpcr' \
			'stp.*x19, x20' 'ldp.*x19, x20' 'stp.*x29, x30' 'stp.*d8, d9' 'ldp.*d14, d15' \
			'add.*sp, sp, #0xb0' 'blr.*x19' 'brk' 'adr.*x0' 'ret$' ; do
			grep -Eiq -- "$pattern" "$dis" || { echo "missing instruction pattern: $pattern"; exit 1; }
		done
		# Only the .note.GNU-stack section and the local branch may remain. Any
		# relocation means a symbol the switch depends on was not resolved here.
		if grep -q 'R_AARCH64' "$WORK/fiber.relocs"; then
			echo "unexpected relocation in fiber_linux_arm64.o:"; cat "$WORK/fiber.relocs"; exit 1
		fi
	) >"$log" 2>&1
	local rc=$?
	if (( rc == 0 )); then
		RESULTS+=("PASS  assembly (clang --target=$CLANG_TARGET, disassembly, no relocations)")
	else
		RESULTS+=("FAIL  assembly")
		FAILURES=$((FAILURES + 1))
		tail -n 40 "$log"
	fi
}

# Run one step with a timeout. Output goes to a log that is shown only on failure.
run_step() {
	local name="$1" secs="$2"
	shift 2
	local log="$WORK/logs/${name//[^A-Za-z0-9_.-]/_}.log" rc=0
	mkdir -p -- "$WORK/logs"

	echo "==> $name (timeout ${secs}s)"
	timeout --kill-after=10 "$secs" "$@" >"$log" 2>&1 || rc=$?

	if (( rc == 0 )); then
		RESULTS+=("PASS  $name")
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

skip_step() {
	RESULTS+=("SKIP  $1 ($2)")
	if [[ "${WEAVE_ARM64_REQUIRE_RUN:-0}" == "1" ]]; then
		FAILURES=$((FAILURES + 1))
	fi
}

main() {
	if [[ "${1:-}" == "--install-emulator" ]]; then
		install_emulator
		exit 0
	fi
	[[ $# -eq 0 ]] || die "usage: $0 [--install-emulator]"

	verify_compiler
	locate_emulator

	mkdir -p -- "$ARM_DIR/tmp"
	WORK="$(mktemp -d "$ARM_DIR/tmp/check.XXXXXX")" || die "mktemp failed"
	local src="$WORK/src" out="$WORK/out" full="$WORK/root_full"
	mkdir -p -- "$src/tests" "$out" "$full"
	export TMPDIR="$WORK/tmp"
	mkdir -p -- "$TMPDIR"

	check_assembly

	# Isolated subset: the arm64 backend files and its tests, nothing else.
	cp -- "$REPO_ROOT/fiber_posix.odin" "$REPO_ROOT/fiber_stack_posix.odin" "$REPO_ROOT/fiber_stack_linux.odin" \
		"$REPO_ROOT/fiber_linux_arm64.asm" "$src/" || die "subset copy failed"
	cp -r -- "$REPO_ROOT/tests/abi_arm64" "$src/tests/" || die "subset copy failed"

	run_step "arm64 check subset" "$T_CHECK" \
		bash -c 'cd "$1" && exec "$2" check . -no-entry-point -target:'"$TARGET" _ "$src" "$ODIN_BIN"

	run_step "arm64 build subset obj" "$T_BUILD" \
		bash -c 'cd "$1" && exec "$2" build . -build-mode:obj -no-entry-point -target:'"$TARGET"' -out:"$3/fiber.o"' \
		_ "$src" "$ODIN_BIN" "$out"

	run_step "arm64 check tests/abi_arm64" "$T_CHECK" \
		bash -c 'cd "$1" && exec "$2" check tests/abi_arm64 -no-entry-point -target:'"$TARGET" _ "$src" "$ODIN_BIN"

	# Full snapshot of the tree without .git and .tools. The root package, its tests
	# and the examples are built from here, so every result describes one set of files.
	tar -C "$REPO_ROOT" --exclude=./.git --exclude=./.tools -cf - . | tar -C "$full" -xf - ||
		die "root snapshot failed"

	run_step "arm64 check root package" "$T_CHECK" \
		bash -c 'cd "$1" && exec "$2" check . -no-entry-point -target:'"$TARGET" _ "$full" "$ODIN_BIN"
	run_step "arm64 check containerfs" "$T_CHECK" \
		bash -c 'cd "$1" && exec "$2" check containerfs -no-entry-point -target:'"$TARGET" _ "$full" "$ODIN_BIN"
	run_step "arm64 check archivefs" "$T_CHECK" \
		bash -c 'cd "$1" && exec "$2" check archivefs -no-entry-point -target:'"$TARGET" _ "$full" "$ODIN_BIN"

	# Examples: each subdirectory of examples/ that holds .odin files. Checking them
	# needs no linker, so this runs even without the sysroot.
	local dir name
	declare -a EXAMPLES=()
	for dir in "$full"/examples/*/; do
		[[ -d "$dir" ]] || continue
		compgen -G "$dir*.odin" >/dev/null || continue
		name="$(basename -- "$dir")"
		EXAMPLES+=("$name")
		run_step "arm64 example check $name" "$T_EXAMPLE" \
			bash -c 'cd "$1" && exec "$2" check . -target:'"$TARGET" _ "$dir" "$ODIN_BIN"
	done
	(( ${#EXAMPLES[@]} > 0 )) || RESULTS+=("SKIP  examples (no subdirectories with .odin files)")

	if [[ -z "$SR_DIR" ]]; then
		skip_step "arm64 test build" "needs the aarch64 sysroot; run --install-emulator"
		skip_step "arm64 test run" "needs the aarch64 sysroot and qemu-aarch64"
		skip_step "arm64 root test build" "needs the aarch64 sysroot; run --install-emulator"
		skip_step "arm64 containerfs test build debug" "needs the aarch64 sysroot; run --install-emulator"
		skip_step "arm64 containerfs test build speed" "needs the aarch64 sysroot; run --install-emulator"
		skip_step "arm64 archivefs test build debug" "needs the aarch64 sysroot; run --install-emulator"
		skip_step "arm64 archivefs test build speed" "needs the aarch64 sysroot; run --install-emulator"
		skip_step "arm64 example build and run" "needs the aarch64 sysroot; run --install-emulator"
	else
		# Link with clang's aarch64 driver against the glibc sysroot. -nodefaultlibs
		# keeps clang from adding libgcc, which this sysroot does not provide.
		local link_flags="--target=$CLANG_TARGET --sysroot=$SR_DIR -nodefaultlibs -nostartfiles -L$SR_DIR/lib $SR_DIR/lib/Scrt1.o $SR_DIR/lib/crti.o $SR_DIR/lib/crtn.o"

		run_step "arm64 test build debug" "$T_TEST_BUILD" \
			bash -c 'cd "$1" && exec "$2" build tests/abi_arm64 -build-mode:test -target:'"$TARGET"' -debug -linker:lld -extra-linker-flags:"$4" -define:ODIN_TEST_THREADS=1 -out:"$3/abi_test_debug"' \
			_ "$src" "$ODIN_BIN" "$out" "$link_flags"
		run_step "arm64 test build speed" "$T_TEST_BUILD" \
			bash -c 'cd "$1" && exec "$2" build tests/abi_arm64 -build-mode:test -target:'"$TARGET"' -o:speed -linker:lld -extra-linker-flags:"$4" -define:ODIN_TEST_THREADS=1 -out:"$3/abi_test_speed"' \
			_ "$src" "$ODIN_BIN" "$out" "$link_flags"

		# The whole root package's tests, debug and speed, as check.sh runs them on amd64.
		run_step "arm64 root test build debug" "$T_TEST_BUILD" \
			bash -c 'cd "$1" && exec "$2" build . -build-mode:test -target:'"$TARGET"' -debug -linker:lld -extra-linker-flags:"$4" -define:ODIN_TEST_THREADS="$5" -out:"$3/root_test_debug"' \
			_ "$full" "$ODIN_BIN" "$out" "$link_flags" "$ROOT_TEST_THREADS"
		run_step "arm64 root test build speed" "$T_TEST_BUILD" \
			bash -c 'cd "$1" && exec "$2" build . -build-mode:test -target:'"$TARGET"' -o:speed -linker:lld -extra-linker-flags:"$4" -define:ODIN_TEST_THREADS="$5" -out:"$3/root_test_speed"' \
			_ "$full" "$ODIN_BIN" "$out" "$link_flags" "$ROOT_TEST_THREADS"

		# The containerfs test package, debug and speed, as check.sh runs it on amd64.
		run_step "arm64 containerfs test build debug" "$T_TEST_BUILD" \
			bash -c 'cd "$1" && exec "$2" build containerfs -build-mode:test -target:'"$TARGET"' -debug -linker:lld -extra-linker-flags:"$4" -out:"$3/containerfs_test_debug"' \
			_ "$full" "$ODIN_BIN" "$out" "$link_flags"
		run_step "arm64 containerfs test build speed" "$T_TEST_BUILD" \
			bash -c 'cd "$1" && exec "$2" build containerfs -build-mode:test -target:'"$TARGET"' -o:speed -linker:lld -extra-linker-flags:"$4" -out:"$3/containerfs_test_speed"' \
			_ "$full" "$ODIN_BIN" "$out" "$link_flags"
		# The archivefs test package, debug and speed, as check.sh runs it on amd64.
		run_step "arm64 archivefs test build debug" "$T_TEST_BUILD" \
			bash -c 'cd "$1" && exec "$2" build archivefs -build-mode:test -target:'"$TARGET"' -debug -linker:lld -extra-linker-flags:"$4" -out:"$3/archivefs_test_debug"' \
			_ "$full" "$ODIN_BIN" "$out" "$link_flags"
		run_step "arm64 archivefs test build speed" "$T_TEST_BUILD" \
			bash -c 'cd "$1" && exec "$2" build archivefs -build-mode:test -target:'"$TARGET"' -o:speed -linker:lld -extra-linker-flags:"$4" -out:"$3/archivefs_test_speed"' \
			_ "$full" "$ODIN_BIN" "$out" "$link_flags"

		for name in "${EXAMPLES[@]}"; do
			run_step "arm64 example build $name" "$T_EXAMPLE" \
				bash -c 'cd "$1" && exec "$2" build . -target:'"$TARGET"' -linker:lld -extra-linker-flags:"$4" -out:"$3/example_$5"' \
				_ "$full/examples/$name" "$ODIN_BIN" "$out" "$link_flags" "$name"
		done

		if [[ -z "$QEMU_BIN" ]]; then
			skip_step "arm64 test run" "no qemu-aarch64; run --install-emulator or set WEAVE_QEMU_AARCH64"
			skip_step "arm64 example run" "no qemu-aarch64; run --install-emulator or set WEAVE_QEMU_AARCH64"
		else
			# The emulator's own shared library (capstone) is found through
			# LD_LIBRARY_PATH for this process only.
			local bin
			for bin in abi_test_debug abi_test_speed root_test_debug root_test_speed containerfs_test_debug containerfs_test_speed archivefs_test_debug archivefs_test_speed; do
				run_step "arm64 test run $bin (qemu)" "$T_TEST_RUN" \
					bash -c 'cd "$1" && exec env LD_LIBRARY_PATH="$2" "$3" -L "$4" "$5"' \
					_ "$out" "$QEMU_LIBDIR" "$QEMU_BIN" "$SR_DIR" "$out/$bin"
			done
			# read_pair opens the same two files as it would at the repository root.
			cp "$full/odin-version.txt" "$full/LICENSE" "$out/" || die "cannot stage read_pair inputs"
			for name in "${EXAMPLES[@]}"; do
				run_step "arm64 example run $name (qemu)" "$T_EXAMPLE_RUN" \
					bash -c 'cd "$1" && exec env LD_LIBRARY_PATH="$2" "$3" -L "$4" "$5"' \
					_ "$out" "$QEMU_LIBDIR" "$QEMU_BIN" "$SR_DIR" "$out/example_$name"
			done
		fi
	fi

	echo
	echo "---- summary ----"
	printf '%s\n' "${RESULTS[@]}"
	if (( FAILURES > 0 )); then
		echo "RESULT: FAILED ($FAILURES step(s))"
		return 1
	fi
	if [[ -z "$SR_DIR" || -z "$QEMU_BIN" ]]; then
		echo "RESULT: PASSED (run steps skipped; see SKIP lines)"
	else
		echo "RESULT: PASSED"
	fi
	return 0
}

main "$@"
