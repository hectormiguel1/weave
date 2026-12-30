#!/usr/bin/env bash
# Weave CI gate for the Debian trixie container (no network). Runs from any
# cwd. STRESS_RUNS defaults to 2. Native Linux only; no cross-target checks.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

if [ -n "${CI:-}" ]; then weave_odin_name="${WEAVE_ODIN:-/opt/odin/odin}"; else weave_odin_name="${WEAVE_ODIN:-odin}"; fi
WEAVE_ODIN="$(command -v "$weave_odin_name")" || { echo "WEAVE_ODIN not found: $weave_odin_name" >&2; exit 1; }
WEAVE_ODIN="$(readlink -f -- "$WEAVE_ODIN")" || { echo "cannot resolve WEAVE_ODIN: $weave_odin_name" >&2; exit 1; }
[ -x "$WEAVE_ODIN" ] || { echo "WEAVE_ODIN not executable: $WEAVE_ODIN" >&2; exit 1; }
export WEAVE_ODIN ODIN="$WEAVE_ODIN"

mkdir -p build
WORK="$(mktemp -d "$ROOT/build/ci-verify.XXXXXX")"
cleanup() { rm -rf -- "$WORK"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$WORK/tmp" "$WORK/run"
chmod 0700 "$WORK/run"
export TMPDIR="$WORK/tmp" TEMP="$WORK/tmp" TMP="$WORK/tmp"
export XDG_RUNTIME_DIR="$WORK/run"

git_head="$(git rev-parse HEAD)"
echo "==> git $git_head"
expected="$(head -n 1 odin-version.txt)"
actual="$("$WEAVE_ODIN" version 2>/dev/null | awk '{print $NF}')"
[ "$actual" = "$expected" ] || { echo "odin $actual != pinned $expected" >&2; exit 1; }
echo "==> odin $actual"

python3 -B scripts/check-aliases.py

echo "==> scripts/check.sh (WEAVE_ODIN=$WEAVE_ODIN)"
bash scripts/check.sh

echo "==> scripts/stress.sh (STRESS_RUNS=${STRESS_RUNS:-2})"
STRESS_RUNS="${STRESS_RUNS:-2}" bash scripts/stress.sh

echo "PASS weave ci/verify.sh"
echo "scope: native Linux only; no cross-target checks"
