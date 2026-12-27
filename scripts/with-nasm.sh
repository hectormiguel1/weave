#!/usr/bin/env bash
# NASM for weave's foreign assembly: fiber_linux_amd64.asm (root package) and the
# tests/abi helpers. Odin runs `nasm` from PATH to assemble every `.asm` import.
#
# Lookup, first match wins. A system NASM is always preferred:
#   1. nasm on PATH
#   2. .tools/bin/nasm inside this repository (project-private, gitignored)
# A candidate is accepted only if `nasm -v` prints a "NASM version" banner, so a
# wrapper or shim script is rejected.
#
# Bootstrap on a clean machine (no root, no system changes, nothing in /tmp):
#   scripts/with-nasm.sh --install     # only needed when `nasm` is not on PATH
#   scripts/check.sh
#
# Commands:
#   scripts/with-nasm.sh --install     download, verify and unpack NASM into .tools/
#   scripts/with-nasm.sh --which       print the nasm that would be used
#   scripts/with-nasm.sh CMD [ARGS...] run CMD with a usable nasm on PATH
#
# --install:
#   The package is nasm from the Arch Linux `extra` repository. Mirrors are the
#   `Server =` lines of /etc/pacman.d/mirrorlist, tried in order; set
#   WEAVE_NASM_MIRROR=<base URL ending in /extra/os/x86_64> to use one mirror only.
#   The package's detached signature must verify against the Arch keyring that
#   pacman installs (/usr/share/pacman/keyrings/archlinux.gpg), checked in a
#   private GnuPG home under .tools/gpg. The package SHA256 must also match the
#   repository database entry. The database is unsigned on the mirror, so its
#   trust comes from the signed package it names.
#   Requires: curl, gpg, zstd, tar, bsdtar, sha256sum.

set -euo pipefail

readonly REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
readonly TOOLS_DIR="$REPO_ROOT/.tools"
readonly KEYRING="/usr/share/pacman/keyrings/archlinux.gpg"
readonly MIRRORLIST="/etc/pacman.d/mirrorlist"
readonly STAGE_BASE="$TOOLS_DIR/tmp"
readonly GNUPG_HOME="$TOOLS_DIR/gpg"

STAGE=""
cleanup() {
	if [[ -n "$STAGE" && -d "$STAGE" ]]; then
		rm -rf -- "$STAGE"
	fi
	return 0
}

die() {
	echo "with-nasm: $*" >&2
	exit 2
}

# True when the file runs and identifies itself as NASM.
is_nasm() {
	local banner
	banner="$("$1" -v 2>/dev/null | head -n 1)" || return 1
	[[ "$banner" == "NASM version "* ]]
}

# Print the nasm to use. System nasm first, then the project copy.
find_nasm() {
	local system
	if system="$(command -v nasm 2>/dev/null)" && is_nasm "$system"; then
		printf '%s\n' "$system"
	elif [[ -x "$TOOLS_DIR/bin/nasm" ]] && is_nasm "$TOOLS_DIR/bin/nasm"; then
		printf '%s\n' "$TOOLS_DIR/bin/nasm"
	else
		return 1
	fi
}

# Mirror base URLs for the Arch `extra` repository, one per line.
mirror_candidates() {
	if [[ -n "${WEAVE_NASM_MIRROR:-}" ]]; then
		printf '%s\n' "${WEAVE_NASM_MIRROR%/}"
		return 0
	fi
	[[ -r "$MIRRORLIST" ]] || die "no $MIRRORLIST; set WEAVE_NASM_MIRROR=<base URL>/extra/os/x86_64"
	local line url found=0
	while IFS= read -r line; do
		if [[ "$line" =~ ^[[:space:]]*Server[[:space:]]*=[[:space:]]*(https://[^[:space:]]+) ]]; then
			url="${BASH_REMATCH[1]}"
			url="${url//'$repo'/extra}"
			url="${url//'$arch'/x86_64}"
			printf '%s\n' "${url%/}"
			found=1
		fi
	done <"$MIRRORLIST"
	(( found )) || die "no https Server line in $MIRRORLIST"
}

fetch() {
	curl -fsSL --proto '=https' --tlsv1.2 -o "$2" "$1"
}

install_nasm() {
	local tool
	for tool in curl gpg zstd tar bsdtar sha256sum; do
		command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
	done
	[[ -r "$KEYRING" ]] || die "missing Arch keyring: $KEYRING"

	mkdir -p -- "$STAGE_BASE" "$TOOLS_DIR/bin"
	trap cleanup EXIT
	STAGE="$(mktemp -d "$STAGE_BASE/nasm.XXXXXX")" || die "mktemp failed"

	# Private keyring for verification only. The system keyring is only read.
	rm -rf -- "$GNUPG_HOME"
	mkdir -p -m 700 -- "$GNUPG_HOME"
	gpg --homedir "$GNUPG_HOME" --batch --quiet --no-default-keyring \
		--keyring "$GNUPG_HOME/arch.kbx" --import "$KEYRING" || die "cannot import $KEYRING"

	local base="" candidate
	while IFS= read -r candidate; do
		if fetch "$candidate/extra.db.tar.gz" "$STAGE/extra.db.tar.gz"; then
			base="$candidate"
			break
		fi
		echo "with-nasm: mirror unavailable: $candidate" >&2
	done < <(mirror_candidates)
	[[ -n "$base" ]] || die "could not fetch extra.db.tar.gz from any mirror"
	echo "mirror:  $base"

	mkdir -- "$STAGE/db"
	bsdtar -xf "$STAGE/extra.db.tar.gz" -C "$STAGE/db"

	local -a entries=()
	mapfile -t entries < <(find "$STAGE/db" -mindepth 1 -maxdepth 1 -type d -name 'nasm-*' | sort)
	(( ${#entries[@]} == 1 )) || die "expected one nasm entry in the database, found ${#entries[@]}"
	local desc="${entries[0]}/desc" name fname sha
	name="$(awk '/^%NAME%$/ { getline; print; exit }' "$desc")"
	fname="$(awk '/^%FILENAME%$/ { getline; print; exit }' "$desc")"
	sha="$(awk '/^%SHA256SUM%$/ { getline; print; exit }' "$desc")"
	[[ "$name" == nasm ]] || die "database entry is not nasm"
	[[ "$fname" =~ ^nasm-[A-Za-z0-9._+~-]+-x86_64\.pkg\.tar\.zst$ ]] || die "unexpected package name: $fname"
	[[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "malformed SHA256 in database entry"

	fetch "$base/$fname" "$STAGE/$fname" || die "download failed: $fname"
	fetch "$base/$fname.sig" "$STAGE/$fname.sig" || die "download failed: $fname.sig"

	printf '%s  %s\n' "$sha" "$fname" >"$STAGE/SHA256SUMS"
	(cd -- "$STAGE" && sha256sum -c --quiet SHA256SUMS) || die "sha256 mismatch for $fname"

	local status
	status="$(gpg --homedir "$GNUPG_HOME" --batch --no-default-keyring \
		--keyring "$GNUPG_HOME/arch.kbx" --status-fd 1 \
		--verify "$STAGE/$fname.sig" "$STAGE/$fname" 2>/dev/null)" || die "signature check failed for $fname"
	[[ "$status" == *"[GNUPG:] GOODSIG "* ]] || die "no good signature on $fname"
	echo "verified: $fname (sha256 and Arch packager signature)"

	mkdir -- "$STAGE/root"
	zstd -dc -- "$STAGE/$fname" | tar -x -C "$STAGE/root" --exclude='.*' || die "unpack failed for $fname"
	[[ -f "$STAGE/root/usr/bin/nasm" ]] || die "package has no usr/bin/nasm"
	is_nasm "$STAGE/root/usr/bin/nasm" || die "unpacked usr/bin/nasm does not report a NASM version"

	rm -rf -- "$TOOLS_DIR/root"
	mv -- "$STAGE/root" "$TOOLS_DIR/root"
	ln -sfn -- ../root/usr/bin/nasm "$TOOLS_DIR/bin/nasm"
	ln -sfn -- ../root/usr/bin/ndisasm "$TOOLS_DIR/bin/ndisasm"
	printf '%s\n' "$fname" >"$TOOLS_DIR/nasm.package"

	echo "installed: $TOOLS_DIR/bin/nasm ($("$TOOLS_DIR/bin/nasm" -v | head -n 1))"
}

case "${1:-}" in
--install)
	install_nasm
	exit 0
	;;
--which)
	nasm_path="$(find_nasm)" || die "no usable nasm (run: scripts/with-nasm.sh --install)"
	printf '%s\n' "$nasm_path"
	exit 0
	;;
"")
	die "usage: $0 <command> [args...] | --install | --which"
	;;
esac

nasm_path="$(find_nasm)" || die "no usable nasm on PATH or in $TOOLS_DIR/bin (run: $0 --install)"
if [[ "$(command -v nasm 2>/dev/null || true)" != "$nasm_path" ]]; then
	export PATH="$(dirname -- "$nasm_path"):$PATH"
fi

exec "$@"
