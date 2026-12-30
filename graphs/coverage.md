# Odin graph coverage

A clean checkout of `b89ab36ba1f95df47d6ff76200e0b1202ed3f934` reproduced the published [source graph](graph.json) byte for byte. Running `graphify-ast "$PWD"` indexed all 162 eligible files and reported 89 parse errors in eight files. The graph contains 14,304 nodes and 20,391 edges. Its SHA-256 is `e7f41eee2b5748540a1d2c25f5498327dd607a929058a50f1e7952e6c9992f45`.

The published revision `61b6e202143519324d3108a788c8d8f81aee57c4` has the same Odin sources. All 79 semantic link hashes match. Verify Linux networking, future types and listener registration against source. Missing declarations can send a query to another platform's implementation.

## Parser and extractor pins

- Extractor schema: `graphify-ast-production-v1`, cache version `5532ddb5716f2b99c70dde884cd5be3b95fbbccf8694e3bc5b946a208f39bd04`. The local `.ast-cache.json` version matches this value.
- Tool hashes under `~/.local/share/graphify-ast/`:
  - `build.py`: `70e2aac74f02f9a403ef8f84fdfcee29f8fa3410b73a221c5346e0364da94e81`
  - `odin_ast.py`: `7a40a995df0ae2363f1eb42709c13b7c84881c60be97cbcdcdb1c47f5aaf518f`
  - `odin_links.py`: `d31ef6959641fe5da27a5d6f0e30b5e7cc9f9e0f99ffa06bc5b777aa92f2bac1`
  - `odin-1.3.0.patch`: `30c01974d5dabe76d84f5857ea24fa4d7fc222ea8296a0336bcf448cc7a09517`
  - `grammars/tree_sitter_odin/_binding.abi3.so`: `2cfe639fcf8c321aa32312ab7f3824472042e956f467a0b4a074f74a1512134c`
- Odin grammar: tree-sitter-odin v1.3.0 at commit `e8adc739b78409a99f8c31313f0bb54cc538cf73`, with `odin-1.3.0.patch` applied. `GRAMMARS.md` lists Tree-sitter CLI 0.25.10 for rebuilding.
- Runtime: Python 3.14.10, `tree-sitter` Python package 0.25.2, installed `tree-sitter-odin` package 1.3.0, Graphify CLI 0.9.120. Weave uses the local `grammars.tree_sitter_odin` binding and `odin_ast.py`, not the Graphify generic extractor.
- `graphs/README.md` states 89 errors in eight files. The manifest records 89 errors with parser `odin` for all 162 files.

## Eight files with parser errors

All eight file hashes below equal `git show HEAD:<file>`. For these files, published graph nodes and file-local edges match the current `odin_ast.extract` output on HEAD bytes exactly.

| File | Bytes | Nodes | Edges | Errors | SHA-256 |
| --- | ---: | ---: | ---: | ---: | --- |
| `direct_io.odin` | 3730 | 30 | 43 | 14 | `0f5adf60f004ad0dbc980f08faf8f672cd76c475953bfa862bc3811409e96c9b` |
| `files_whole.odin` | 4858 | 68 | 88 | 2 | `c08bdd305997dc180edd4c2e2ad106152d9d8686d850eabfd4142c32604326c8` |
| `frame_cache.odin` | 1513 | 26 | 27 | 2 | `9035b967c48225ae7aed064f7b216e3415e75c075613dae3443e7554f503f631` |
| `future.odin` | 14709 | 142 | 210 | 36 | `7229786dc125e0b58778e8f059ffce9f14c2a7ce23c4be7452647e8e94481737` |
| `net.odin` | 13642 | 49 | 52 | 31 | `3952ae0e056b8f74ede5cfd615a488e4f10d5f284dde6b0c185f7ec0a4883e25` |
| `stream.odin` | 6654 | 71 | 108 | 2 | `5d15838e2c428e3fdb6fb0c280a6d9954a9f27741fa2fd08e89352c0296fac15` |
| `tests/abi/fiber_abi_test.odin` | 21771 | 305 | 389 | 1 | `d37c433e58ddc882da99e22d98697940d28d199fdca370c965e09c62cd5ced95` |
| `tests/abi_arm64/fiber_abi_test.odin` | 12387 | 163 | 205 | 1 | `2137a1a402ea090fc0c95192b550c9c63cbcba42398204e9634b4bde63ec996d` |

## Exact missing symbols and edges

Missing graph nodes total 17: 16 top-level declarations plus the `net.odin` package node. All listed symbols are absent from `graphs/graph.json`; unlisted declarations in these files are present.

### `direct_io.odin`

- Construct: `when T == []byte { ... } else when T == Blob { ... } ...` cleanup chain at L93-101. Tree-sitter ERROR spans L93-112 with a missing identifier at L114.
- Missing symbols: none. All 6 declarations and the package node are present.
- Missing call nodes and `calls`/`resolves_to` edges: `release_unclaimed_bytes` L94, `blob_release` L96, `free_listing` L98, `close` L100, `task_frame_cleanup` L102, `fallback` L107, `task_submit` L110, `cleanup` L111, `future_launch_failed` L111, `future_ops` L112.
- Impact: the `owned_async` body loses its cleanup calls and its links to the scheduler submit, frame cleanup, and future completion helpers.

### `files_whole.odin`

- Construct: `when S == ^os.File` at L43 and L46. Tree-sitter emits one ERROR node for `^` in each condition.
- Missing symbols: none. All 13 declarations are present.
- Missing call nodes and edges: none observed. All 51 call nodes remain.

### `frame_cache.odin`

- Construct: `@(private) Frame_Block :: struct #align (16)` at L9. ERROR nodes are the `(` and `)` around `16`.
- Missing symbol: type `Frame_Block` at L9, plus its `defines` edge from `file:frame_cache.odin`.
- Missing call nodes and edges: none observed. All 17 call nodes remain.
- Impact: `Frame_Block` disappears while `Frame_Cache`, `frame_cache_flush`, `recycle_small_frame`, `task_frame`, and `task_frame_cleanup` remain.

### `future.odin`

- Constructs:
  - Procedure-typed struct fields with tuple returns in `Future_Ops` L21-34, such as `proc(Future(T)) -> (T, Error)`. Tree-sitter errors on `) ->`, `) -> (T`, and similar spans at L22-33.
  - The same field pattern in `Captured_Future` L51-56 at L54-55.
  - Slice-type comparisons in `when T == []byte || T == []Dir_Entry || T == TCP_Socket || T == Blob` at L210, with ERROR nodes `== []byte` and `== []Dir_Entry`.
- Missing symbols: type `Future_Ops` at L21 and type `Captured_Future` at L51, plus their `defines` edges.
- Missing alias edge: `tasks/aliases.odin:alias:Captured_Future:12` exists with reference `w.Captured_Future` but has no `aliases` edge because its target is missing.
- Missing call nodes and edges: none observed. All 85 call nodes remain. The L210 error does not remove `take_result` calls such as `cleanup` at L211.

### `net.odin`

- Construct: parser recovery breakdown starting in `_net_wait` around L173, with ERROR spans including `atomic_load_explicit(&r.dead, .Acquire)`, L173-190, and cascading errors through L212. The root node is ERROR across L1-365.
- Missing package node: `net.odin:package:weave` at L3, plus the package `contains` edge to `file:net.odin`.
- Missing declarations and their 13 `defines` edges:
  - procedure `_net_wait` L156
  - procedure `_net_notify` L196
  - procedure `_net_die` L215
  - procedure `net_reactor` L220
  - procedure `_net_address` L245
  - procedure `_net_endpoint` L257
  - alias `Net_Sockaddr` L263
  - procedure `_net_close_fd` L264
  - procedure `_net_open` L266
  - procedure `_net_try` L276
  - procedure `_net_close` L309
  - procedure `_net_retire` L318
  - procedure `_net_local` L355
- Missing call nodes and edges: every call and `resolves_to` edge originating in those 12 missing procedures is absent. Calls in the 10 retained procedures before L156 are present.
- Cross-file effects:
  - `_net_notify` has no declaration node anywhere in the published graph.
  - `net_reactor` and `_net_die` only remain from `net_reactor_darwin.odin`.
  - `_net_wait` calls at `net_transfer.odin` L48 and L52, `proc_io_darwin.odin` L81, and `proc_io_linux.odin` L62 resolve to `net_common.odin:procedure:_net_wait:169`, which sits in the `when ODIN_OS != .Linux` block. The Linux declaration is absent.
  - `_net_retire` calls at `net_common.odin` L271 and `proc_io.odin` L33 resolve to `net_common.odin:procedure:_net_retire:258` in the same non-Linux block. The Linux declaration is absent.
  - `_net_address`, `_net_endpoint`, `_net_open`, `_net_try`, `_net_close`, `_net_close_fd`, and `_net_local` calls stay unresolved. Darwin and Windows variants exist, so the resolver would not pick one candidate even if the Linux variant were present.
  - `Net_Sockaddr` remains only as the Darwin type and the Windows alias.

### `stream.odin`

- Construct: `chan_lock(c); defer chan_unlock(c)` followed by `listener_status(s) or_return` at L144-145. ERROR spans L144-145.
- Missing symbols: none. All 22 declarations are present.
- Missing call nodes and edges: `chan_lock` L144, `chan_unlock` L144, `listener_status` L145, `dispatcher_reserve` L146. The second locked block at L155-156 keeps its `chan_lock`, `chan_unlock`, and `listener_status` calls.
- Impact: `register_listener` loses its first lock pair and its dispatcher reservation edge. `listener_status` keeps one resolved caller at L156; `dispatcher_reserve` keeps callers in `dispatcher.odin` L294 and `dispatcher_test.odin` L330/L356.

### ABI tests

- `tests/abi/fiber_abi_test.odin`: `w := v * #simd[4]f32{...}` at L240 produces one ERROR node for `#simd[4]`. All 52 declarations and 242 call nodes remain.
- `tests/abi_arm64/fiber_abi_test.odin`: the same construct at L246 produces one ERROR node for `#simd[4]`. All 32 declarations and 123 call nodes remain.

## Spot checks

### Scheduler queues

Published graph nodes present: `Task_Queue` L287, `Worker` L79, `queue_push_locked` L302, `queue_pop_locked` L328, `worker_main` L899, `scheduler_yield` L1199, and `task_submit` L348 in `scheduler.odin`.

Resolved incoming call sites: `queue_push_locked` 8, `queue_pop_locked` 1, `scheduler_yield` 2, `task_submit` 26. `worker_main` has a declaration and no call node. The missing `task_submit` call at `direct_io.odin` L110 lowers the `task_submit` count. `scheduler.odin` has parse_errors 0 in coverage.

### Completions

`completion.odin` has no parse errors. `Completion_Queue` L18, `Completion_Methods` L25, `completion_queue` L33, `completion_submit` L82, `completion_pending` L97, `completion_next` L103, `completion_try_next` L107, `completion_destroy` L146, and `completion_publish_locked` L69 are present. Their `tasks/aliases.odin` aliases resolve.

Dispatcher completion nodes are present: `Dispatcher_Completion_Header` L244, `dispatcher_completion_free` L261 with 4 resolved callers, `dispatcher_push_locked` L88 with 3 resolved callers, `dispatcher_unreserve` L117 with 3 resolved callers, and `dispatcher_reserve` L109 with 3 resolved callers. The `stream.odin` L146 `dispatcher_reserve` call is missing.

Future completion types are incomplete: `future_ops` L38 has 4 resolved call sites, but its return type `Future_Ops` is missing. `capture` L58 is present, while its return type `Captured_Future` is missing. The `direct_io.odin` L112 `future_ops` call edge is also missing.

### Streams and listeners

All 22 `stream.odin` declarations are present: `Stream` L5, `Stream_Listener` L10, `Sink` L20, `Source` L21, `stream_make` L23, `sink` L29, `source` L33, `emit` L37, `try_emit` L44, `receive` L51, `try_receive` L56, `receive_many` L63, `try_receive_many` L73, `close_stream` L86, `stream_destroy` L95, overload `listen` L106, `listen_host` L111, `listen_host_plain` L116, `Listener_Binding` L121, `listener_status` L128, `register_listener` L138, and `stream_signal` L177.

`register_listener` is called from `listen_host` and `listen_host_plain` at L113 and L118. `stream_signal` has 5 resolved callers. `listener_status` has only the L156 caller because L145 is missing. `register_listener` L144-146 loses `chan_lock`, `chan_unlock`, `listener_status`, and `dispatcher_reserve`.

### Captures and aliases

`capture` at `future.odin` L58 is present and resolves from `tasks/aliases.odin` L13 and `tests/consumer/capture_test.odin` L102. `Captured_Future` is absent from `future.odin`, so the alias at `tasks/aliases.odin` L12 is unresolved. `Future_Ops` is absent; `future_ops` remains.

The graph has 324 alias nodes and 316 `aliases` edges. Eight aliases lack an `aliases` edge: seven reference external or unindexed packages (`net.odin` `Socket_Fd`, `net_reactor_darwin.odin` `Socket_Fd`, `net_windows.odin` `win`, `Socket_Fd`, and `Net_Sockaddr`, `proc_io_darwin.odin` `Native_Fd`, `proc_io_linux.odin` `Native_Fd`), and one is `tasks/aliases.odin` `Captured_Future` whose target declaration is missing. `streams/aliases.odin` has 43 aliases and all resolve. `blob.odin` has 6 aliases and all resolve.

## Checking a new snapshot

1. Use a clean checkout at the published commit. Run `graphify-ast "$PWD"` and compare `graphify-out/graph.json` to `graphs/graph.json` with `cmp`.
2. Check `counts.parse_errors`, `counts.omissions` and individual file errors in `graphify-out/coverage.json`. Compare each file hash to the bytes at the source revision. Local edits can change node IDs even when declarations stay the same.
3. Check the extractor version and grammar hashes above. Query the affected symbols and verify the platform guards on the targets. A clean file count alone cannot establish call completeness.
