# Cross-compiling for Windows

Install the [Odin SDK](../odin-version.txt), clang, LLD and the MinGW CRT. Add Wine to run the resulting Windows amd64 binaries. From the repository root, run the cross-build script.

```sh
scripts/check-windows.sh
```

Use `--check-only` for a type check without linking, `--build-only` to stop after linking or `--strict-run` to require Wine in CI.

The script looks for MinGW under `/usr` and `/usr/local`. For a custom installation, set `WEAVE_WINDOWS_MINGW_USR` to its `usr` directory. Keep the CRT enabled for thread-local storage.

Override the tools with `WEAVE_ODIN`, `WEAVE_WINDOWS_CLANG`, `WEAVE_WINDOWS_WINE` and `WEAVE_WINDOWS_WINEPREFIX`. See [Windows](WINDOWS.md) for a native build.
