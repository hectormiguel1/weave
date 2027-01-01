# Contributing to Weave

## Report a bug

A small reproducer is enough to [open an issue](https://github.com/hectormiguel1/weave/issues/new). Tell us what you expected, what happened, which revision you used, your OS and the output of `odin version`. Remove private data from examples and logs.

For a hang or race, include the worker count, runtime options, any deadlines and how often it happens. If a file or socket call fails, include the backend, the error and how many bytes transferred.

## Send a patch

Start a focused branch such as `feat/stream-metrics` from the latest `next`. Discuss public API changes in an issue first. For a bug fix, add a test that fails on the old code. For documentation, check the links and run any examples you change.

We welcome AI-generated code, documentation and bug reports. If you submit a patch, you're responsible for it. Review the entire diff, run the tests yourself and be ready to explain your choices, including what happens on failure and who owns any new resources. We may review unverified patches more closely or decline them pending validation.

Open your pull request against `next`, including for fixes and documentation. Include the commands you ran, the results and anything you couldn't check.

## Releases

`next` stages the next release. Both `next` and `main` require pull requests, including for administrators.

1. Once the release changes land on `next`, branch from it and open a version bump PR against `next`. Update [CHANGELOG.md](CHANGELOG.md) with the version, date and release notes.
2. After the bump merges, verify the exact `next` commit and open the release PR from `next` to `main`. Repeat verification if the head changes.
3. Use a merge commit for the release so `main` retains the history of `next`. Keep `next` for the following release.

## Package boundaries

The scheduler owns the task and wait queues. Keep operations that need those queues with the runtime. Add the corresponding public aliases to [tasks](tasks/), [streams](streams/), [files](files/) or [net](net/) so a caller can use either import path.

The [memory](memory/) package owns byte leases and buffer pools. Filesystem metadata and change requests live in [fsmodel](fsmodel/). Both can be used without starting a runtime. Keep interoperability tests in [tests/consumer](tests/consumer/).

## Testing

On Linux amd64, put [Odin](odin-version.txt) and NASM on your path. From the repository root, run the following commands.

```sh
export WEAVE_ODIN="$(command -v odin)"
odin run tools/weave-tool -- check
```

For scheduler or synchronization changes, also run `STRESS_RUNS=3 odin run tools/weave-tool -- stress`. Prefer a channel or barrier over a short sleep to put a task in the state you need. Test cancellation before a task starts, while it waits and after it makes progress.

When changing public declarations, regenerate and verify the API reference with `odin run tools/docgen -- --out docs/reference` and `odin run tools/docgen -- --out docs/reference --check`.

See the build notes for [Linux arm64](docs/ARM64.md), [Windows](docs/WINDOWS.md) and [macOS](docs/DARWIN.md). For performance changes, include the [workload](docs/BENCHMARKS.md), build flags, worker counts and timings for both revisions.
