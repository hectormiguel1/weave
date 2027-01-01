#!/bin/sh
# Weave CI gate: native Linux only, no network. Builds tools/weave-tool with the
# pinned compiler and runs its aliases, check and stress commands.
# WEAVE_ODIN defaults to /opt/odin/odin when CI is set, otherwise to odin on PATH.
set -eu
cd "$(dirname "$0")/.."

name="${WEAVE_ODIN:-$([ -n "${CI:-}" ] && echo /opt/odin/odin || echo odin)}"
WEAVE_ODIN="$(command -v "$name")" || { echo "WEAVE_ODIN not found: $name" >&2; exit 1; }
WEAVE_ODIN="$(readlink -f -- "$WEAVE_ODIN")"
export WEAVE_ODIN

expected="$(head -n 1 odin-version.txt)"
actual="$("$WEAVE_ODIN" version | awk '{print $NF}')"
[ "$actual" = "$expected" ] || { echo "odin $actual != pinned $expected" >&2; exit 1; }
echo "==> git $(git rev-parse HEAD), odin $actual"

mkdir -p build
work="$(mktemp -d "$PWD/build/ci-verify.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -m 0700 "$work/run"
export TMPDIR="$work" XDG_RUNTIME_DIR="$work/run"

tool="$work/weave-tool"
"$WEAVE_ODIN" build tools/weave-tool "-out:$tool"
for command in aliases check stress; do
	echo "==> weave-tool $command"
	"$tool" "$command"
done
echo "PASS weave ci/verify.sh"
