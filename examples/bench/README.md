# Runtime benchmark modes

One executable measures scheduler operations and timer behavior on a single worker. For workload selection and comparison guidance, see [the benchmark index](../../docs/BENCHMARKS.md).

Build from the repository root with the pinned Odin compiler.

```sh
export ODIN="${WEAVE_ODIN:-$(command -v odin)}"
mkdir -p build
odin run tools/weave-tool -- nasm -- "$ODIN" build examples/bench -o:speed -out:build/bench
```

## Modes

```text
build/bench [yield|joins|parked|tcp|yields|timer|cycles] [count]
```

| Mode | Default | Maximum | One unit |
|---|---:|---:|---|
| `yield` | 10000 | 10000 | One rendezvous round trip over two unbuffered channels with a peer task |
| `joins` | 10000 | 10000 | One typed child submitted and awaited |
| `parked` | 10000 | 10000 | One child blocked in channel receive at once |
| `tcp` | 100 | 1000 | One sequential loopback TCP echo client |
| `yields` | 1000000 | 1000000 | One root task call to `yield()` |
| `timer` | 1000 | 10000 | One 1 ms sleep measured against its requested duration, with 64 busy-yielding tasks |
| `cycles` | 50 | 1000 | One complete `w.run`, including runtime startup and shutdown |

Counts outside a mode's range print usage and exit 2. A Weave error exits 1.

`yield` counts round trips, not individual switches. `yields` counts calls that move the task to the back of the run queue and switch to the worker loop. `joins` measures repeated child launches and joins. Use `parked` when the question is how many live stacks can wait at once.

`parked` polls `runtime_snapshot` every 64 yields until exactly `count` children are parked in channel receive. It releases and joins submitted children on every path. A 30-second deadline bounds the wait. A timeout returns `Deadline` and the polling wait spins one core.

`timer` prints minimum, p50, p99 and maximum latency in nanoseconds. Latency is measured sleep duration minus requested duration, so an early wake is negative. Percentiles use nearest rank on sorted samples.

`cycles` reads `/proc/self` for open file descriptors, threads and mappings. The first 10 cycles warm the allocator. Later cycles fail if file descriptors or threads differ from the initial baseline, or mappings or mapped KiB exceed the warm-up level. Thread counts are polled for up to one second to allow joined threads to disappear from `/proc`.

## Bounded runs

```sh
timeout 10s build/bench yield 10000
timeout 30s build/bench joins 10000
timeout 60s build/bench parked 10000
timeout 60s build/bench yields 1000000
timeout 60s build/bench timer 1000
timeout 60s build/bench cycles 50
timeout 60s build/bench tcp 100
```

`tcp` uses one sequential loopback client, so use a small request count. Host load, compiler and runtime configuration affect timing. Repeat modes in fresh processes when comparing changes.
