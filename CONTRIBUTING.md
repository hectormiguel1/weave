# Contributing to Weave

## Report a bug

A small reproducer is enough to [open an issue](https://github.com/hectormiguel1/weave/issues/new). Tell us what you expected, what happened, which revision you used, your OS and the output of `odin version`. Remove private data from examples and logs.

For a hang or race, include the worker count, runtime options, any deadlines and how often it happens. If a file or socket call fails, include the backend, the error and how many bytes transferred.

## Send a patch

Start a branch from `next` and keep the change focused. Discuss public API changes in an issue first. For a bug fix, add a test that fails on the old code. For documentation, check the links and run any examples you change.

We welcome AI-generated code, documentation and bug reports. If you submit a patch, you're responsible for it. Review the entire diff, run the tests yourself and be ready to explain your choices, including what happens on failure and who owns any new resources. We may review unverified patches more closely or decline them pending validation.

Open the pull request against `next`. We merge releases into `main` by pull request. Include the commands you ran, the results and anything you couldn't check.

## Package boundaries

The scheduler owns the task and wait queues. Keep operations that need those queues with the runtime. Add the corresponding public aliases to [tasks](tasks/), [streams](streams/), [files](files/) or [net](net/) so a caller can use either import path.

The [memory](memory/) package owns byte leases and buffer pools. Filesystem metadata and change requests live in [fsmodel](fsmodel/). Both can be used without starting a runtime. Keep interoperability tests in [tests/consumer](tests/consumer/).

## Testing

On Linux amd64, put [Odin](odin-version.txt) and NASM on your path. From the repository root, run the following commands.

```sh
export WEAVE_ODIN="$(command -v odin)"
scripts/check.sh
```

For scheduler or synchronization changes, also run `STRESS_RUNS=3 scripts/stress.sh`. Prefer a channel or barrier over a short sleep to put a task in the state you need. Test cancellation before a task starts, while it waits and after it makes progress.

See the build notes for [Linux arm64](docs/ARM64.md), [Windows](docs/WINDOWS.md) and [macOS](docs/DARWIN.md). For performance changes, include the [workload](docs/BENCHMARKS.md), build flags, worker counts and timings for both revisions.
