# Tooling and CI

Weave uses pure Odin tools for repository checks, cross-target builds, benchmarks, and API documentation generation.

## Pure Odin CLI (`tools/weave-tool`)

`tools/weave-tool` replaces the legacy shell and Python helper scripts with one cross-platform Odin command. Run commands from the repository root.

| Command | Replaces | Purpose |
| --- | --- | --- |
| `odin run tools/weave-tool -- check` | `scripts/check.sh` | Run native build, vet, test, and example checks |
| `odin run tools/weave-tool -- stress` | `scripts/stress.sh` | Repeat scheduler and concurrency stress suites |
| `odin run tools/weave-tool -- aliases` | `scripts/check-aliases.py` | Verify re-export alias parity across `tasks`, `streams`, `files`, and `net` |
| `odin run tools/weave-tool -- nasm --install` | `scripts/with-nasm.sh --install` | Install NASM into `.tools/` |
| `odin run tools/weave-tool -- nasm --which` | `scripts/with-nasm.sh --which` | Print the resolved NASM path |
| `odin run tools/weave-tool -- nasm -- <cmd>` | `scripts/with-nasm.sh <cmd>` | Run a command with `.tools/` NASM on `PATH` |
| `odin run tools/weave-tool -- check-arm64 [--install-emulator]` | `scripts/check-arm64.sh` | Cross-compile and optionally run Linux arm64 checks via QEMU |
| `odin run tools/weave-tool -- check-darwin` | `scripts/check-darwin.sh` | Check or cross-link macOS targets (`darwin_arm64`, `darwin_amd64`) |
| `odin run tools/weave-tool -- check-windows [flags]` | `scripts/check-windows.sh` / `.ps1` | Cross-compile or run Windows amd64 checks |
| `odin run tools/weave-tool -- bench-vfs [samples]` | `scripts/bench-vfs.sh [samples]` | Run the VFS comparison benchmark |
| `odin run tools/weave-tool -- bench-io <before> <after> --pairs N` | `benchmarks/io/compare.py` | Run alternating paired file I/O comparisons |
| `odin run tools/weave-tool -- bench-random-io` | `benchmarks/random_io/run.py` | Run the random 4 KiB packed-file read matrix |
| `odin run tools/weave-tool -- bench-scaling` | `benchmarks/scaling/run.py` | Run the worker-count and task-capacity scaling matrix |

`ci/verify.sh` remains as a thin POSIX shell entrypoint for CI containers. It resolves `WEAVE_ODIN`, checks `odin version` against `odin-version.txt`, and invokes the checks inside a temporary workspace under `build/`.

## API doc generator (`tools/docgen`)

`tools/docgen` generates Markdown API reference files for every public Weave package using Odin's native binary documentation format (`core:odin/doc-format`).

Packages emitted in order:
1. `.` (`weave` -> `docs/reference/weave.md`)
2. `tasks` (`docs/reference/tasks.md`)
3. `streams` (`docs/reference/streams.md`)
4. `files` (`docs/reference/files.md`)
5. `net` (`docs/reference/net.md`)
6. `memory` (`docs/reference/memory.md`)
7. `fsmodel` (`docs/reference/fsmodel.md`)
8. `containerfs` (`docs/reference/containerfs.md`)
9. `archivefs` (`docs/reference/archivefs.md`)

For each package, `tools/docgen` invokes `odin doc <pkg_dir> -doc-format -out:<tmp>`, validates the `.odin-doc` header (`magic`, `version`, `header_size`, `total_size`, and table bounds), skips private entities and `*_test.odin` / `@(test)` declarations, groups symbols into Constants, Types, Procedures, Procedure groups, and Variables, sorts deterministically by name, renders Odin signatures and source links (`https://github.com/hectormiguel1/weave/blob/main/<path>#L<line>`), and writes `index.md` with counts.

Note on re-export alias packages: `odin doc -doc-format` emits constants, types, and `proc_group` entries for `tasks`, `streams`, `files`, and `net`, but omits single-procedure aliases such as `await :: w.await`. Check `docs/reference/weave.md` for those signatures.

Flags:
- `--out <dir>` sets the output directory (default `docs/reference`).
- `--check` regenerates into a temporary directory and exits `1` if any file is missing, extra, or differs from `--out`.
- `--odin <path>` overrides `WEAVE_ODIN` and `PATH` lookup.
- `--repo-url <url>` overrides the base URL for source links.

Verify `tools/docgen` itself:

```sh
odin test tools/docgen -vet
odin check tools/docgen -vet -target:windows_amd64
odin check tools/docgen -vet -target:darwin_arm64
```

## Documentation site and GitHub Pages

`book.toml` configures mdBook with `src = "docs"` and `build-dir = "build/book"`, deployed to `https://hectormiguel1.github.io/weave/`.

`.github/workflows/pages.yml` runs on pushes to `main` and `next` and on manual `workflow_dispatch`:
1. Checks out the repository.
2. Reads `odin-version.txt`, strips the `-nightly:<hash>` suffix to get the release tag (for example `dev-2026-12`), downloads `odin-linux-amd64-${TAG}.tar.gz` from `odin-lang/Odin` releases, and sets `PATH` and `WEAVE_ODIN`.
3. Runs `odin run tools/docgen -- --out docs/reference` to regenerate fresh API docs directly from source.
4. Downloads `mdbook` `v0.5.4` (`mdbook-v0.5.4-x86_64-unknown-linux-gnu.tar.gz`) and runs `mdbook build`.
5. Uploads `build/book` via `actions/upload-pages-artifact@v3` and deploys it with `actions/deploy-pages@v4`.
