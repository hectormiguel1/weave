# Linux arm64

For a native build, use the [Odin SDK](../odin-version.txt) for Linux arm64. To cross-compile from Linux amd64, run the following script from the repository root.

```sh
scripts/check-arm64.sh
```

With QEMU user mode and an AArch64 glibc sysroot installed, the script also runs tests and examples. Set `WEAVE_ARM64_REQUIRE_RUN=1` in CI to require execution. On Arch, `--install-emulator` downloads the emulator and sysroot to `.tools/arm64/`.

The [fiber stack](STACKS.md) has a 64 KiB guard below it. Allocation uses the kernel's page size. If you deploy on a system with 16 KiB or 64 KiB pages, check your stack sizes there.

The bootstrap uses an unsigned trampoline address and has no BTI landing pad. Builds that enforce pointer authentication or branch target identification need a different trampoline.
