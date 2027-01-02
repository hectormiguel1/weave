# Filesystems

Weave uses one path API for disk files, custom providers and mounted containers. A zero `FS` selects the host filesystem. Providers can expose only the operations they support.

Run [`examples/virtual_files`](https://github.com/hectormiguel1/weave/blob/main/examples/virtual_files/main.odin) to read generated files individually and in batches.

## Receiver calls

See [recipes](RECIPES.md) for reusable handles, Blob leases, batch loads and directory walks.

Inside a Weave task, get a handle from `w.native_fs()`, `w.provider_fs(&drive)`, `cf.filesystem(&mount)` or `cf.catalog_filesystem(&catalog)`. The catalog exposes read operations. Select a specific writable mount for edits. A pointer to a successfully mounted `cf.Container` also supports the same calls directly.

```odin
read_config :: proc(c: ^cf.Container) -> w.Error {
    pending := c->async_read_file("config.json")
    data, err := pending->await()
    defer delete(data, runtime.heap_allocator())
    if err != .None { return err }
    if len(data) == 0 { return .Invalid }
    return .None
}
```

Receiver methods take the receiver first, as in `proc(this: ^cf.Container, path: string, ...)`. `fs->ls(".")` and `w.ls(".", fs)` wait for the operation. Use `fs->async_ls(".")` to keep working while it runs. Calls with two filesystems take the destination explicitly, as in `fs->copy_file("a", "b", w.native_fs())`.

## The FS record

```odin
FS :: struct {
	using methods: ^FS_Methods(FS),
	data:    rawptr,
	load:    proc(data: rawptr, path: string, allocator: runtime.Allocator) -> ([]byte, Error),
	read_at: proc(data: rawptr, path: string, dst: []byte, offset: i64) -> Transfer,
	ops:     ^FS_Ops,
}
```

- The free procedures select native I/O when `data`, `load`, `read_at` and `ops` are all nil. The method pointer does not affect this choice.
- **Use a bound handle for arrow calls.** A literal `w.FS{}` has a nil method pointer. Call `w.native_fs()` for disk or `w.bind_fs(raw)` for an existing callback record. Use named fields when constructing records.
- Setting any of the four backend fields selects a custom FS. A custom `FS` never falls back to the disk, so it cannot read a file it was not given.
- A field that is `nil` makes the matching call return `.Unsupported`. A custom `FS` that only provides `load` can still serve `read_file` and `async_read_file`, but `read_file_at` returns `.Unsupported`.
- `data` is passed to the callbacks as their first argument. Weave borrows it and never frees it, so the caller decides how long it lives.

Callbacks run on blocking workers, not in the calling task. They may block, but must not use task context or call Weave task APIs. Allocate returned bytes and listings with the callback allocator.

## Writable paths

Use one set of calls with the native filesystem (`w.FS{}`), a custom provider, or `cf.filesystem(&mount)` at any nesting depth. Each call parks the current task while the pool performs the operation. Prefix the name with `async_` to start a child and keep working. The last arguments are the provider and an optional absolute deadline.

```odin
edit :: proc(fs: w.FS) -> w.Error {
    w.mkdir_all("notes/2026", fs) or_return
    path := "notes/2026/log.txt"
    text := transmute([]byte)string("hello")
    n, err := w.async_write_file(path, text, fs)->await()
    if err != .None { return err }
    if n != len(text) { return .IO }

    entries, list_err := w.async_ls("notes/2026", fs)->await()
    if list_err != .None { return list_err }
    defer w.free_listing(entries)
    for entry in entries {
        fmt.println(entry.name, entry.kind, entry.size)
    }
    return .None
}
```

| Call inside a task | Behavior |
| --- | --- |
| `ls(path, fs)` | Returns immediate children sorted by name. Release a successful snapshot with `free_listing` once, including results from `async_ls`. A failed or cancelled listing returns `nil` and an error. |
| `stat_path(path, fs)` | Returns `FS_Info` with the kind and logical file size. Native stat reports symbolic links themselves. |
| `mkdir(path, fs)`, `mkdir_all(path, fs)` | Create one directory or ensure a directory and all its parents exist. |
| `create_file(path, fs)` | Create an empty file exclusively. Fails if it exists. |
| `write_file(path, bytes, fs)` | Create or replace the whole file. The parent must exist. |
| `write_file_at(path, bytes, offset, fs)` | Patch an existing file. A nonempty write beyond EOF zero-fills the gap. |
| `append_file(path, bytes, fs)` | Append to a file, creating it if missing. |
| `truncate_file(path, size, fs)` | Shrink or zero-extend an existing file. |
| `rename_path(old, new, fs)` | Move a file or directory within a provider. Can replace an existing file. Use a fresh destination for directories. |
| `remove_path(path, fs)` | Delete one file or empty directory. |
| `copy_file(src, dst, from, to)` | Read a whole logical file and replace the destination. Both providers are explicit. |

Writes, appends and copies return `Transfer`. Other mutations return `Error`, or `Unit` and error from a future. Keep input buffers, paths and provider storage alive and unchanged until completion. A deadline or cancellation before dispatch skips the operation. A started mutation can take effect even if the wait later reports an error. Native whole-file replacement can leave a partial file on failure.

### Mounted edits and persistence

An outer mount and each child have independent writable trees. To start with an empty tree, call `cf.mount_empty(&c)` and pass `cf.filesystem(&c)` to the same operations. Use relative paths with slash separators, and `.` for the root.

Weave infers directories from member names. Some flat indexes are ambiguous. Entries with empty components, dot components or embedded NULs remain available by exact key and are omitted from directory listings. When both `a` and `a/b` exist, `stat_path("a")` reports the file and `ls("a")` lists its children. Valid siblings stay visible in both mount and catalog listings. Such mounts refuse mutations with `.Invalid` to protect the original flat keys.

The original backing stays immutable. The first edit publishes a copy-on-write layer in memory. Patching a compressed member uses its decoded contents. Replacing the entire file can skip decoding. Existing views, subviews and mounted children pin their version even across replacement, rename or deletion. Opening a new child sees the current version. An edit inside an existing child changes that child's tree only.

**Unmount discards that mount's edits.** To save a logical file, use `w.copy_file("notes/2026/log.txt", "saved.txt", cf.filesystem(&inner), w.FS{})` before unmount. This allocates the whole file and replaces the destination. Choose a separate output path from every live mapping.

To rebuild a packed file, the archive writer must serialize the edited children, update offsets and compression metadata, and write a new backing file. Weave cannot infer those format rules from a range index.

Edits and retained versions use heap memory outside the decoded cache budget. A sparse write allocates the full logical file, including its gap, so validate sizes and offsets from untrusted input. Writers serialize per mount. Readers keep using the published version while a patch is prepared. On edited mounts `try_view` may return `.Busy`. `view` can wait on a worker.

## TAR and ZIP

Import [archivefs](https://github.com/hectormiguel1/weave/tree/main/archivefs) as `af`, [containerfs](https://github.com/hectormiguel1/weave/tree/main/containerfs) as `cf` and Weave as `w`. Mount reads from any provider with whole-file reads. Save writes to any provider with whole-file writes. Build a new archive with `cf.mount_empty`, edit the tree, then call `af.save`. For a ZIP inside a TAR, save the innermost archive first.

```odin
update_pack :: proc() -> w.Error {
    outer, inner: cf.Container
    af.mount(&outer, "outer.tar", .Tar) or_return
    defer cf.unmount(&outer)
    parent := cf.filesystem(&outer)
    af.mount(&inner, "inner.zip", .Zip, parent) or_return
    defer cf.unmount(&inner)

    c := &inner
    c->mkdir_all("notes") or_return
    bytes := transmute([]byte)string("updated")
    _, err := c->async_write_file("notes/log.txt", bytes)->await()
    if err != .None { return err }

    af.save(c, "inner.zip", .Zip, parent) or_return
    return af.save(&outer, "saved.tar", .Tar)
}
```

`af.async_mount` and `af.async_save` return `Future(Unit)`. Keep the container at a stable address and the provider and paths alive until completion. Await a successful mount before making receiver calls. Always unmount a successful mount. For an executable round trip, see the [nested archive tests](https://github.com/hectormiguel1/weave/blob/main/archivefs/archive_test.odin).

Mounting expands regular files into a writable memory tree on a blocking worker. Import defaults to 256 MiB of decoded file data, 65,536 entries and an expansion ratio of 1,032 where stored sizes are known. Configure these with `af.Options`. Encoded input, metadata, later edits and encoding scratch space are outside these limits.

Unsafe relative names, duplicate files, encrypted members, links and unsupported member types are rejected. For indexed archives that should decode on demand, use [mapped containers](#mapped-containers).

Saving serializes a consistent tree while holding the mount's writer lock. Reads can continue. The encoder rebuilds file contents and directories in memory and writes the result through the destination FS. Original timestamps, permissions and compression settings are discarded. Save is explicit and provides no atomic replacement guarantee. Choose a new output path when preserving the source matters.

## Implementing a provider

Declare only the procedure fields your backend supports, or embed the full [typed table](https://github.com/hectormiguel1/weave/blob/main/fs_provider.odin) with `using callbacks: w.Provider_Ops(^Drive)`. The adapter supplies the typed receiver. For example, this read-only provider serves a range of a borrowed byte slice.

```odin
Drive :: struct {
    bytes: []byte,
    read_file_at: proc(this: ^Drive, path: string, dst: []byte, offset: i64) -> w.Transfer,
}

read_header :: proc(bytes: []byte) -> w.Error {
    drive := Drive{
        bytes = bytes,
        read_file_at = proc(this: ^Drive, path: string, dst: []byte, offset: i64) -> w.Transfer {
            if path != "item" || offset < 0 { return {err = .Invalid} }
            if offset >= i64(len(this.bytes)) { return {err = .EOF} }
            return {n = copy(dst, this.bytes[offset:])}
        },
    }
    fs := w.provider_fs(&drive)
    header: [4]byte
    n, err := fs->async_read_file_at("item", header[:], 0)->await()
    if err != .None { return err }
    if n != len(header) { return .EOF }
    return .None
}
```

Keep the receiver and any embedded procedure tables alive and initialized through every operation. Supply your own synchronization for concurrent mutable state. Set the callbacks before binding and keep them fixed. Omitted operations return `.Unsupported`. Weave implements batches and file copies from the underlying read and write callbacks. See the [typed provider tests](https://github.com/hectormiguel1/weave/blob/main/fs_provider_test.odin).

### Low-level callbacks

Set `FS.ops` to a stable `^w.FS_Ops` with any subset of `stat`, `list` and `change`. Keep the table immutable after publishing it. A list callback allocates the entry slice and each name with the supplied allocator.

The change callback receives a borrowed `w.FS_Change`. Dispatch on `op` and return a `Transfer`. For `.Truncate`, `offset` is the target size. For `.Rename`, `destination` is the new path. Return `.Unsupported` for operations you do not implement. See the [provider definitions](https://github.com/hectormiguel1/weave/blob/main/fs_ops.odin) for signatures.

## Read calls

| Call | Result | Use it for |
| --- | --- | --- |
| `read_file(path, fs = {}, deadline_ns = 0)` | `([]byte, Error)` | Read a whole file. The call parks the task until the read finishes. |
| `async_read_file(path, fs = {}, deadline_ns = 0)` | `Future([]byte)` | Start a whole-file read on a child task and await it later. |
| `read_file_at(path, dst, offset, fs = {}, deadline_ns = 0)` | `Transfer` | Fill `dst` from `offset` inside one file. |
| `read_files_at(requests, results, fs = {}, deadline_ns = 0)` | `(completed: int, err: Error)` | Run several `Read_Range` requests in one call. |

`Read_Range` holds one request.

```odin
Read_Range :: struct {
	path:   string,
	dst:    []byte,
	offset: i64,
}
```

`Transfer` holds `n` and `err`. `n` counts the bytes written before `err`, so a failure still reports progress. Read `n` even when `err` is not `.None`.

A deadline is an absolute time on the runtime's clock, and `w.deadline_after(duration)` builds one from a relative time. A zero deadline means no deadline. A call whose deadline passes while it waits in the queue never starts its callback.

## Ownership and freeing

Each result has one owner, and the owner frees it. The allocator depends on the call.

- `read_file` allocates with `context.allocator` at the call. Free the result with `delete(bytes)` while that allocator is still in scope.
- `async_read_file` allocates on the heap, not with the caller's allocator, because the child task runs with the default context. Await the future, then free the bytes with `delete(bytes, runtime.heap_allocator())`.
- `read_file_at` borrows `dst`. The caller keeps ownership of the buffer.
- `read_files_at` borrows `requests` and `results`. The caller keeps both.
- A custom `load` allocates from the allocator it receives. Weave frees its own scratch memory, and the caller frees the result it gets back.

On failure the result can still hold the bytes read before the error. A missing or refused file returns `nil`. Deleting a `nil` slice does nothing, so the same `defer delete(...)` line works on success and on failure.

```odin
bytes, err := w.read_file(path, fs)
defer delete(bytes)
if err != .None {
	return err
}
```

For an async read, use the heap allocator on both paths.

```odin
bytes, err := future->await()
defer delete(bytes, runtime.heap_allocator())
```

An async future that nobody awaits does not leak. The scheduler frees its bytes when the child task ends, for example after `cancel_and_join`, when a scope closes or when the task finishes without awaiting it.

## Batch reads

`read_files_at` runs requests in order. Request `i` writes `results[i]`, and `results` must be at least as long as `requests`. The call needs a task, so call it from inside `w.run`.

- `completed` counts the requests that were processed, in order. Results past `completed` are not written.
- An error for one request goes in its own `results[i].err`. The batch error only reports problems that affect the whole batch, such as cancellation, a deadline or a bad `FS`.
- A negative offset gets `.Invalid` without invoking the callback. The provider decides how to handle an empty path.
- With a custom `FS`, the whole batch runs in one trip to a worker. Cancellation and deadlines are checked between requests, so a request that has started always finishes.
- With the zero `FS`, one blocking worker handles the whole batch. Each valid request independently opens, reads and closes its path. The worker checks cancellation and deadlines between requests and after opening a file. An interrupted read keeps its byte count. A single `read_file_at` also uses one pool trip.
- A full blocking queue can reject the whole batch with `.Capacity`, zero completed requests and untouched results. A large batch occupies one worker through its last request. Split it into smaller batches when other work needs the pool.
- Linux `enable_uring` can route eligible native reads through the ring.
- A custom `FS` without `read_at` returns `.Unsupported` before anything runs. A custom `FS` never falls back to the disk.

## Writing a custom loader

A custom loader only needs `load`. This one builds its bytes in memory on the worker.

```odin
generated_load :: proc(data: rawptr, path: string, allocator: runtime.Allocator) -> ([]byte, w.Error) {
	if path != GENERATED_PATH {
		return nil, .Invalid
	}
	seed := (^u8)(data)^
	out, alloc_err := make([]byte, 8, allocator)
	if alloc_err != nil {
		return nil, .Out_Of_Memory
	}
	for i in 0 ..< len(out) {
		out[i] = seed + u8(i)
	}
	return out, .None
}

generated_seed: u8 = 7
generated_fs := w.FS{data = &generated_seed, load = generated_load}
```

The seed lives at package scope, so its address stays valid while the reads run.

## Mapped containers

`containerfs` maps one backing file and serves named byte ranges from it. Each entry gives a path, an offset into the file and a size, all in bytes.

```odin
import cf "../../containerfs"

container: cf.Container

setup :: proc() -> w.Error {
	entries := []cf.Entry{
		{path = "alpha.txt", offset = 0, size = 5},
		{path = "beta.txt", offset = 5, size = 4},
	}
	return cf.mount(&container, packed_path, entries)
}

app :: proc() -> w.Error {
	fs := cf.filesystem(&container)
	bytes, err := w.read_file("alpha.txt", fs)
	defer delete(bytes)
	if err != .None {
		return err
	}
	...
}

teardown :: proc() {
	cf.unmount(&container)
}
```

Two mount calls exist, and they differ in where they may run.

- `cf.mount` and `cf.mount_child` are synchronous and block. Call them before `w.run`, where the blocking mapping does not stall a task. Inside a task, call the `async` forms instead.
- `cf.async_mount` and `cf.async_mount_child` run the same work on the blocking pool and return a `Future(Unit)`. They are safe inside a task. Await each one before using its container, and await the parent before starting a child.

Keep the `Container` in a variable that does not move, such as a package-level variable, because the `FS` record keeps its address.

- By default paths match byte for byte. `alpha.txt` and `./alpha.txt` are different names.
- Zero-size entries are valid. An empty backing file works when every entry is zero-size.
- A duplicate path returns `.Invalid`. A bad range returns `.Invalid`. A file that cannot be opened or mapped returns `.IO`.
- A failed mount leaves the container ready to mount again.
- A `Container` is one-shot. After `unmount`, it stays retired, and mounting it again returns `.Closed`.

`cf.unmount` returns `.Busy` while any read is still running. In that case it changes nothing, so you can call it again later. After unmount, every call through the old `FS` returns `.Closed`.

## Why the backing file is read-only

The container maps the file into memory. A mapped file behaves like memory that the operating system fills from disk as the program touches it.

- The mapping loads file pages as reads touch them. A first read can wait on disk, and a direct view can stall the thread that accesses it.
- Do not change or truncate a backing file while it is mounted. Reads can see mixed data, and touching a page beyond a truncated file can crash the process. Write to a new path instead.

## Lifetime and cancellation

The `Container` must stay in place and stay mounted until every call through its `FS` has finished.

- `unmount` does not wait. It returns `.Busy` while a read is running and changes nothing. A running read keeps the container pinned until it returns.
- A started worker read always runs to completion. Cancelling a future or hitting a deadline does not stop a copy that is already running. The caller stays parked until the callback returns, and the result still holds whatever bytes were read.
- Wait for the reads to finish before unmounting. Await each future, or call `cancel_and_join`, then call `unmount`. Calling `unmount` after `w.run` returns is the simplest safe order.
- Path strings are borrowed. A path passed to an async read must stay valid until the future completes. String literals and package-level strings always do.

## Aliases

- A `Future` has one consumer. Copies of a future share one token. The first `await` consumes it, and every copy becomes stale. A later use returns `.Invalid_Future`.
- Copies of an `FS` record all point at the same container. They see the same mount and the same unmount.
- Two entries may overlap, or may name the same bytes under different paths. Each name keeps its own offset and size. Entries may not share a path, though.

## Compressed members and nested packs

An archive reader supplies the index. Give every entry its **stored** offset and byte length. For each compressed name, add a codec and exact **decoded** length in `Mount_Options.compression`. The adapter can decode zlib, raw DEFLATE, gzip, LZ4 blocks and LZ4 frames. It does not parse game formats or write archives.

```odin
// Use this inside a task that returns w.Error. Keep the index and options
// alive until the corresponding mount finishes.
outer, inner: cf.Container
pack := []cf.Entry{{"inner.pack", 0, stored_size}}
opts := cf.Mount_Options{compression = {{"inner.pack", .Zlib, inner_size}}}
if _, e := cf.async_mount(&outer, path, pack, options = opts)->await(); e != .None { return e }
defer cf.unmount(&outer)

files := []cf.Entry{{"header", 0, 3}, {"file", 3, inner_size-3}}
leaf := cf.Mount_Options{compression = {{"file", .Gzip, file_size}}}
if _, e := cf.async_mount_child(&inner, &outer, "inner.pack", files, options = leaf)->await(); e != .None { return e }
defer cf.unmount(&inner)

v, err := cf.view(&inner, "file", 4, 4)
if err != .None { return err }
defer cf.release_view(&v)
// v.bytes contains bytes [4, 8) of the decoded file.
```

Mounting the child decodes the parent member once and pins those bytes until child unmount. Offsets in the child index refer to that decoded region. If the child index lives inside the region, acquire a view of the parent member, parse the index, and retain the view through child mount.

A plain member shares its mapped or decoded backing. A compressed leaf decodes in full on its first read, even for a small range. Independently compressed blocks can be indexed separately to bound that cost.

`cf.filesystem(&inner)` makes the same decoded bytes available through ordinary Weave file reads. These calls use the blocking pool and copy into owned or caller-supplied memory. Reading a whole member that nobody has cached decodes it straight into that memory and leaves the cache as it is. Borrow a view when several readers share the bytes. The [compressed pack example](https://github.com/hectormiguel1/weave/blob/main/examples/compressed_pack/main.odin) exercises both paths.

### Cache and expansion limits

Every compressed member must fit its mount's decoded payload budget and any shared budget. The default limit is 256 MiB. The default maximum expansion ratio is 1,032 decoded bytes per stored byte. Set `max_ratio` to a smaller positive integer for a tighter policy. Mounting rejects excessive ratios with `.Invalid` before allocating a decoder.

The codec output is capped at the declared length (one byte for an empty payload), and a malformed stream, trailing data or a decoded length mismatch returns `.IO`.

```odin
budget := cf.Cache_Budget{limit = 512 << 20}
opts := cf.Mount_Options{
    compression = metadata,
    cache_bytes = 128 << 20,
    budget = &budget,
    max_ratio = 256,
}
```

Reuse the budget pointer across roots. A child inherits its parent's explicit budget unless you provide a different one. Standalone mounts without an explicit budget stay independent. Keep the budget at a stable address, with its limit unchanged through the last unmount.

`cf.cache_usage(&budget)` includes reservations for in-flight decodes and resident decoded payloads. Empty members count as one byte. Indexes, allocator capacity, scratch, mapped pages, edits and caller-owned results are separate. A ratio cap applies to each member independently. Limit nesting and total work when processing untrusted indexes.

A member larger than either byte cap fails mount with `.Capacity`. Reads reclaim unused decoded members within the mount and shared budgets. Active views, child mounts and concurrent decodes can prevent reclamation, so release unused views before retrying `.Capacity`. Concurrent reads of one member share its decode.

### One filesystem across several mounts

A zero-initialized `cf.Catalog` owns stable mount storage, one shared decoded budget and in-memory edits.

A catalog always uses archive keys. It removes leading separators, converts backslashes to forward slashes and folds ASCII letters to lower case. It leaves internal repeated separators and dot components alone. These are logical keys only. A collision inside a mount returns `.Invalid`. For standalone mounts the default stays byte-exact. Choose `paths = .Archive` in `cf.Mount_Options` to use archive keys there too.

```odin
// Set up on a host thread or blocking worker. Both mount calls can block.
table: cf.Catalog
table.budget.limit = 512 << 20
defer cf.catalog_destroy(&table)
parent, err := cf.catalog_mount(&table, .Archive, image_path, entries, archive_opts)
if err != .None { return err }
_, child_err := cf.catalog_mount(&table, .Zone, "zone.bin", members, member_opts, parent = parent)
if child_err != .None { return child_err }
fs := cf.catalog_filesystem(&table)
```

Here `archive_opts` and `member_opts` supply compression metadata and optional per-mount limits. Leave their `budget` fields nil. The catalog sets the shared budget for every mount. For individual files, use `cf.catalog_loose(&table, logical_name, physical_path)`. Pass `.Overlay` as its fourth argument to make the file an overlay instead. Either form maps only the specified file. Lookup never walks directories or probes an arbitrary host path.

A catalog checks edits first, then searches these layers in order.

| Layer | Which match wins |
| --- | --- |
| Overlay | Newest mount |
| Loose | Newest mount |
| Archive | Lowest `priority` passed to `cf.catalog_mount`, then earliest mount |
| Zone | Earliest mount |

A corrupt match returns its error and stops the search. Use `cf.catalog_try_view` or `cf.catalog_view` to borrow bytes. Use `cf.catalog_filesystem` for reads, stat and merged directory listings.

Mutations through `cf.catalog_filesystem` return `.Unsupported`. Write through `cf.filesystem(c)` on the mount returned by `catalog_mount`. Deleting a file can reveal a copy in a lower layer.

`cf.catalog_put(&table, name, bytes)` copies an edit into memory. `cf.catalog_revert(&table, name)` reveals the underlying source. Replacing an edit publishes a fresh version. Existing views keep the earlier bytes until released. Reverting an edit removes its mount, so it returns `.Busy` while any version has a live lease. Editing never rewrites an archive.

`catalog_try_view` returns `.Busy` if a mount index is locked or a member needs decoding. `catalog_view` can wait on a blocking worker. Finish setup before publishing the catalog. Keep the catalog at a stable address and do not unmount containers it owns.

Join pending jobs, destroy rings and release views before calling `cf.catalog_destroy`. Stop direct access to borrowed container pointers first. Outstanding pins return `.Busy`. Successful teardown unmounts children before parents and retires the catalog. The [compressed pack example](https://github.com/hectormiguel1/weave/blob/main/examples/compressed_pack/main.odin) demonstrates a nested mount, an asynchronous read of an edit and a revert.

### Picking a read path

| Operation | Behaviour |
| --- | --- |
| `cf.try_view(&c, path, offset, size)` | Before edits, uses an immutable index and atomic references. After edits, tries the mount lock without waiting. A cold or loading member returns `.Busy`. |
| `cf.view(&c, path, offset, size)` | Same fast path. From a Weave task, a cold miss parks the task for a blocking-pool decode. |
| `v.bytes[lo:hi]` | Direct slice while the original view remains alive. Best for repeated random access. |
| `cf.subview(&v, offset, size)` | Independent reference for a range that needs to outlive the original view. |
| `cf.with_view` | Synchronous callback. A cold decode can block its calling thread. |

The default offset is zero and the default size of -1 selects the remaining bytes. Explicit view ranges must fit or the call returns `.Invalid`.

Treat all views as read-only. Each successful acquisition has one owner. Call `cf.release_view(&v)` exactly once. Copying a struct or slice does not extend its lifetime. If another task needs the bytes, join it before release or transfer a separate subview. The OS can still fault in a mapped page on the thread touching it.

### Optional ring and event loop

For a UI or producer that needs asynchronous delivery, initialize a fresh `cf.View_Ring` with `cf.view_ring_init(&q, &c, capacity, wake, user)`. Run one `w.async(cf.view_ring_run, &q)` task. Check for launch failure before submitting work.

- One producer calls `cf.view_ring_submit(&q, path, offset, size)`. Keep path storage alive through completion or loop shutdown. A full ring returns `.Busy`. Unread completions occupy slots.
- One consumer calls `cf.view_ring_poll(&q)` from a host or `cf.view_ring_recv(&q, deadline_ns)` from a task. The producer and consumer may be the same thread. Check the receive error and then `item.err`. Release successful `item.view` values. A receive deadline leaves the ticket pending.
- The loop parks on a channel when idle. It takes up to 32 contiguous tickets per batch, publishes the ready prefix as soon as it is known, and groups cold requests by member. By default a batch dispatches up to four blocking jobs. Available task slots, pool capacity and worker count bound actual parallelism. The optional wake hook runs on the loop task after publication and at exit. Signal the host and return promptly.
- The producer calls `cf.view_ring_close` to drain accepted work. Join the loop, stop all ring access, and call `cf.view_ring_destroy` to release unread views and the mount pin. Cancellation can abandon pending tickets. Join even on error. A loop cancelled before it starts cannot notify the host.

The default order is FIFO, so a cold ticket delays later hits. Set `order = .Ready_First` to publish ready requests first within a batch. Match completions by ticket. Set parallelism to 1 for serial decoding, or choose a limit up to 32.

Use direct views for ready bytes. The ring is optional and its channel notifications can take locks.

## Nested containers

Mount the parent before its child and keep both containers at stable addresses. The child index uses offsets relative to the selected parent entry. A mounted child pins its parent, so unmount the child first. Join every read before unmounting either container. See [`examples/nested_pack`](https://github.com/hectormiguel1/weave/tree/main/examples/nested_pack) for a complete example.
