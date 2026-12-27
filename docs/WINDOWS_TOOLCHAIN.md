# Windows amd64 cross checks

Run `scripts/check-windows.sh` to check Windows-target packages, build the root
and external tests in debug and speed modes, build the selected examples, and
execute them through Wine when available. Use `scripts/check-windows.sh
--strict-run` in validation jobs that must execute every Windows binary; without
Wine, the default run reports execution skips. `--build-only` builds the test
suites and examples but does not run them, while `--check-only` runs Odin target
checks without requiring a linker toolchain.

The script uses the pinned compiler from `~/Development/SDK/Odin/odin` and
validates its version against `odin-version.txt`. It emits Windows COFF objects
with `-target:windows_amd64 -build-mode:obj -use-single-module`, then links them
with clang/LLD and the local MinGW CRT. This route keeps the MinGW CRT startup
and TLS directory; Weave relies on thread local storage, so do not use
`-no-thread-local` or `-no-crt` for these builds.

On Linux, set `WEAVE_WINDOWS_MINGW_USR` to the MinGW package `usr` root if it is
not under `/usr` or `/usr/local`. The script accepts `WEAVE_WINDOWS_CLANG`,
`WEAVE_WINDOWS_MINGW_SYSROOT`, `WEAVE_WINDOWS_GCC_LIB`, `WEAVE_WINDOWS_WINE`,
and `WEAVE_WINDOWS_WINEPREFIX` overrides. By default, Wine uses the private
`.tools/windows/wineprefix`; no project or user PATH changes are made. Build
outputs and per-step logs stay in `.tools/windows/build/check` and
`.tools/reports/`.

The run validates Windows-target type checks and PE builds on Linux. Wine
execution exercises Windows behavior under Wine; a native Windows run is still
needed for native-platform validation.

The ZIP reader uses the Odin SDK's local time-zone lookup. The MinGW link
therefore needs the ICU import library (`libicu.a`). Some Wine builds ship
an `icu.dll` whose calendar functions abort, alongside working versioned ICU
68 libraries. When that bundle exists under Wine's `lib/wine/icu/x86_64-windows`,
the script uses `lld-link` to forward the two calendar calls to those libraries
in a private test directory. This affects only the Wine archive tests. Native
binaries use Windows ICU. A test run must print a successful nonempty test
summary as well as exit zero.
