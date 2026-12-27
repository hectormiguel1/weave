# Darwin integration preview

The root package contains integrated Darwin backends for `darwin_arm64` and
`darwin_amd64`, including fiber switching, guarded stacks, file operations and
TCP and UDP sockets. The socket reactor uses kqueue. Both targets have been
checked and object-built on Linux with the pinned Odin compiler. No native
macOS build or execution has been recorded, so kernel behavior and operation on
Apple hardware remain unverified. Treat both targets as an integrated preview
pending native validation.

The separate `ports/darwin` implementation described below is an earlier
standalone kqueue and arm64 fiber proof. It is historical and is not the
implementation selected by the root package.

## Full-package validation with scripts/check-darwin.sh

[`scripts/check-darwin.sh`](../scripts/check-darwin.sh) checks the full package
for `darwin_arm64` and `darwin_amd64` from a private snapshot. Per target it
runs the root check, root object build, root test debug and speed builds, and
these test packages in debug and speed modes:

- `tests/consumer` and `tests/host_loop` external packages
- `tests/abi_darwin` fiber switch tests, with
  `-define:ODIN_TEST_THREADS=1`
- `containerfs`, including async mount tests
- `archivefs`, including nested TAR and ZIP round trips

A missing or empty required package is a failure, not a skip. Every
`examples/*` directory with `.odin` files is checked and built, including
`examples/nested_pack`, except `bench` and `idle_clients`, which are Linux-only.
`tests/abi` and `tests/abi_arm64` are Linux-only and are not part of the Darwin suite.

Run from the repository root:

```sh
scripts/check-darwin.sh
```

Output is a short summary plus the tail of each failed step log. Set
`WEAVE_DARWIN_KEEP=1` to keep the snapshot and logs under `.tools/tmp/darwin.*`.
Exit status is 0 when every step passes, 1 on a failed step, and 2 on a setup
error.

### How linking works

Odin emits Darwin target objects, and the script links them into Mach-O outputs:

- **Linux host** uses `ld64.lld -arch <arch> -platform_version macos 11.0 11.0
  -syslibroot .tools/darwin-sysroot -lSystem`. The sysroot holds a
  `usr/lib/libSystem.tbd` copied from the local Zig install. Set
  `WEAVE_LIBSYSTEM_TBD` to override the path. No SDK or download is used.
- **Darwin host** uses clang with the macOS SDK returned by `xcrun`.

Every output is checked for its Mach-O architecture. Test executables run only
on a Darwin host whose architecture matches the target. On Linux they are linked
but not run.

### Foreign assembly

The validation script handles Darwin assembly explicitly. It assembles
`*_darwin_arm64.asm` files with clang targeting `arm64-apple-macos11`, and
`*_darwin_amd64.asm` files with NASM using `-f macho64`. The resulting objects
are linked next to the Odin objects. This is the path used by the cross-target
workflow. Direct native builds outside the script have not been verified on
macOS.

## Root package behavior

- Root Darwin fiber and stack files select arm64 or amd64 assembly by target.
- Darwin file calls use the platform file backend and preserve the shared Weave
  file API.
- TCP and UDP sockets are nonblocking. A per-runtime kqueue reactor registers
  one-shot read and write events and wakes through `EVFILT_USER`. Generation
  tokens reject stale readiness after descriptor reuse. Each socket sets
  `SO_NOSIGPIPE`.
- `resolve` uses the `core:net` resolver on a blocking worker. IP literals are
  handled without a lookup. Hostname resolution uses the nameserver
  configuration that `core:net` reads. It does not read macOS system resolver
  configuration from `scutil`, mDNSResponder, VPN profiles or split-DNS
  configuration. A name available only through those sources can fail to
  resolve. Native behavior remains untested.

## Nested mounts

`containerfs` supports `async_mount` and `async_mount_child` on blocking
workers. Await a successful parent mount future before starting a child mount.
Child entry offsets are relative to the selected parent entry. A mounted child
pins its parent until child unmount, so parent unmount returns `.Busy` while a
child is mounted. [`examples/nested_pack`](../examples/nested_pack) exercises
nested entries and relative reads. The backing file must remain unchanged while
the mounts are live. Edits use copy-on-write storage. See [TAR and ZIP](FILESYSTEMS.md#tar-and-zip) for writable archives and explicit saves.

## Historical standalone proof under ports/darwin

`ports/darwin/kqueue.odin` wraps the SDK kqueue bindings. Its arm64 fiber and
roundtrip program demonstrated an `EVFILT_USER` wake, pipe readiness and a
fiber switch. These files remain an isolated proof. The root runtime uses its
own integrated scheduler and reactor implementations.

The historical roundtrip can still be run on macOS arm64 from the repository
root:

```sh
odin run ports/darwin -target:darwin_arm64
```

The standalone fiber frame is 176 bytes for AAPCS64 callee-saved registers,
FPCR and FPSR. Its stack pointer remains 16-byte aligned, and its trampoline
starts with the preparing thread's FP control state. That proof is not a
substitute for executing the integrated root runtime.

## Evidence and native work remaining

On 2026-12-26, `scripts/check-darwin.sh` completed 56 steps across both targets
on Linux x86_64 using the pinned Odin compiler. It linked test and example
executables, including the archive tests, with no failed or skipped steps.
The snapshot hash was
`e0c5c7c159eb390c35f2647e4834842cc63c83044fac979eea269c30f429a7b8`.

Cross-target checks and Mach-O linking do not verify Darwin kernel behavior.
The root tests and examples still need execution on native macOS arm64 and
amd64. Verify kqueue readiness, `EVFILT_USER` wake and shutdown behavior, socket
SIGPIPE handling, filesystem operations, DNS behavior, fiber switching and
guarded stack faults on the actual OS. Until those runs are recorded, the root
backends remain an integrated preview and this guide makes no native execution
claim.
