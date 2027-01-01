# Weave on macOS

Install the Xcode command line tools and the [Odin SDK](https://github.com/hectormiguel1/weave/blob/main/odin-version.txt). Use `darwin_arm64` for Apple Silicon and `darwin_amd64` for Intel. Run the platform checks from the repository root.

```sh
odin run tools/weave-tool -- check-darwin
```

To cross-link from Linux, install `ld64.lld` and point `WEAVE_LIBSYSTEM_TBD` at the SDK's `libSystem.tbd`.

Darwin sockets use kqueue. Hostname lookup uses the Odin `core:net` resolver
from a blocking worker. It does not read macOS-specific resolver sources such
as VPN or split-DNS configuration, so names available only through those
sources may fail.
