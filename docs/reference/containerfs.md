# Package `containerfs`

Hierarchical container filesystem with catalog, compression, and mutation support.

Source: [`containerfs/`](https://github.com/hectormiguel1/weave/blob/main/containerfs).

| Constants | Types | Procedures | Groups | Variables | Total |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 2 | 15 | 32 | 0 | 0 | 49 |

## Constants

### `DEFAULT_CACHE_BYTES`

```odin
DEFAULT_CACHE_BYTES :: 256 << 20
```

Defined at [`containerfs/compression.odin:18`](https://github.com/hectormiguel1/weave/blob/main/containerfs/compression.odin#L18).

### `MAX_RATIO`

```odin
MAX_RATIO :: 1032
```

Defined at [`containerfs/compression.odin:20`](https://github.com/hectormiguel1/weave/blob/main/containerfs/compression.odin#L20).

## Types

### `Cache_Budget`

```odin
Cache_Budget :: distinct struct {
	limit: int,
	mu: Mutex,
	used: int,
	count: int,
	hand: ^Decode_Slot,
}
```

Zero initialization selects the default byte limit. Keep this object at a
stable address and its limit unchanged through the last attached unmount.

Defined at [`containerfs/compression.odin:24`](https://github.com/hectormiguel1/weave/blob/main/containerfs/compression.odin#L24).

### `Catalog`

```odin
Catalog :: distinct struct {budget: Cache_Budget, sources: [dynamic]Source, access: int}
```

A zero Catalog is ready for use. Set budget.limit before adding mounts.
The catalog owns stable heap addresses and tears mounts down in reverse
order. Do not manually unmount or free the returned, borrowed containers.

Defined at [`containerfs/catalog.odin:14`](https://github.com/hectormiguel1/weave/blob/main/containerfs/catalog.odin#L14).

### `Codec`

```odin
Codec :: distinct enum u8 {
	Zlib,
	Deflate,
	Gzip,
	LZ4_Block,
	LZ4_Frame,
}
```

Defined at [`containerfs/compression.odin:12`](https://github.com/hectormiguel1/weave/blob/main/containerfs/compression.odin#L12).

### `Compression`

```odin
Compression :: distinct struct {path: string, codec: Codec, decoded_size: i64}
```

The archive parser supplies one row per compressed member. Entry.size is
always the stored length. decoded_size is the exact logical length.

Defined at [`containerfs/compression.odin:16`](https://github.com/hectormiguel1/weave/blob/main/containerfs/compression.odin#L16).

### `Container`

```odin
Container :: distinct struct {
	using methods: ^FS_Methods($T=^Container),
	mu: Mutex,
	state: State,
	refs: int,
	cache: Decode_Cache,
	paths: Path_Mode,
	tree: Tree,
	parent_blob: ^Edit_Blob,
	parent_slot: ^Decode_Slot,
	allocator: Allocator,
	backing: []u8,
	records: []Record,
	parent: ^Container,
}
```

Container provides a writable session over one memory-mapped backing file, or over a byte range of a parent
container's entry.

The caller owns the Container and must keep it at a stable address from mount until every scheduled
call through its FS has drained. Mount copies the entry names into an owned index. The backing must not
change while the container is mounted. The mapping is read-only and the adapter never writes through it.
A Container is one-shot: after unmount it stays retired and cannot be mounted again.

A child container borrows mapped or decoded bytes of its parent's entry. It owns no mapping, so unmount
never unmaps its backing. While it is mounted it holds a pin on its parent, so the parent cannot unmount.

Defined at [`containerfs/container.odin:42`](https://github.com/hectormiguel1/weave/blob/main/containerfs/container.odin#L42).

### `Entry`

```odin
Entry :: distinct struct {path: string, offset: i64, size: i64}
```

Entry names one byte range of a backing. Paths match byte for byte. Offset and size are in bytes:
from the start of the backing file for mount, and from the start of the parent entry for mount_child.

Defined at [`containerfs/container.odin:14`](https://github.com/hectormiguel1/weave/blob/main/containerfs/container.odin#L14).

### `Layer`

```odin
Layer :: distinct enum int {
	Overlay,
	Loose,
	Archive,
	Zone,
}
```

Defined at [`containerfs/catalog.odin:9`](https://github.com/hectormiguel1/weave/blob/main/containerfs/catalog.odin#L9).

### `Mount_Options`

```odin
Mount_Options :: distinct struct {
	compression: []Compression,
	cache_bytes: int,
	budget: ^Cache_Budget,
	max_ratio: int,
	paths: Path_Mode,
}
```

Defined at [`containerfs/compression.odin:32`](https://github.com/hectormiguel1/weave/blob/main/containerfs/compression.odin#L32).

### `Path_Mode`

```odin
Path_Mode :: distinct enum int {
	Exact,
	Archive,
}
```

Defined at [`containerfs/paths.odin:6`](https://github.com/hectormiguel1/weave/blob/main/containerfs/paths.odin#L6).

### `View`

```odin
View :: distinct struct {
	bytes: []u8,
	owner: ^Container,
	slot: ^Decode_Slot,
	blob: ^Edit_Blob,
}
```

A View owns one lease. Its bytes are read-only and remain valid until
release_view. Transfer ownership by convention. Never release a copy.

Defined at [`containerfs/view.odin:9`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view.odin#L9).

### `View_Completion`

```odin
View_Completion :: distinct struct {ticket: u64, view: View, err: Error}
```

Defined at [`containerfs/view_ring.odin:31`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view_ring.odin#L31).

### `View_Order`

```odin
View_Order :: distinct enum int {
	FIFO,
	Ready_First,
}
```

Defined at [`containerfs/view_ring.odin:8`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view_ring.odin#L8).

### `View_Proc`

```odin
View_Proc :: distinct proc(user: rawptr, view: []u8)
```

View_Proc receives a borrowed, read-only view of an entry. The slice is valid only during the call.

Defined at [`containerfs/container.odin:59`](https://github.com/hectormiguel1/weave/blob/main/containerfs/container.odin#L59).

### `View_Ring`

```odin
View_Ring :: distinct struct {
	container: ^Container,
	options: View_Ring_Options,
	slots: []View_Slot,
	submitted: u64,
	completed: u64,
	consumed: u64,
	closed: bool,
	running: int,
	work: Ring_Event,
	ready: Ring_Event,
	wake: proc(_: rawptr),
	user: rawptr,
}
```

One producer owns submit and close. One consumer owns poll and recv.
They can be the same thread. One Weave task runs the event loop.
The loop may reorder a private batch before publishing any of its slots.
Paths are borrowed through completion. A successful poll transfers a lease.

Defined at [`containerfs/view_ring.odin:19`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view_ring.odin#L19).

### `View_Ring_Options`

```odin
View_Ring_Options :: distinct struct {order: View_Order, parallelism: int}
```

Defined at [`containerfs/view_ring.odin:10`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view_ring.odin#L10).

## Procedures

### `async_mount`

```odin
async_mount :: proc(c: ^Container, path: string, entries: []Entry, deadline_ns: i64 = 0, options: Mount_Options = {}) -> Future($T=Unit)
```

async_mount runs mount on a blocking-pool worker and resolves after the mapping
and owned index have been published. The caller must keep `c`, `path`, and
`entries` and the compression table alive and unchanged until the Future finishes. Read or publish the
container only after awaiting a successful Future.

On .None, the caller owns the mounted container and must call unmount before
discarding the container, including when the Future's Unit result is ignored.
If the blocking operation completes after its deadline or cancellation, this
function unmounts the mount on a blocking worker and returns that late error.

Defined at [`containerfs/async.odin:69`](https://github.com/hectormiguel1/weave/blob/main/containerfs/async.odin#L69).

### `async_mount_child`

```odin
async_mount_child :: proc(c: ^Container, parent: ^Container, path: string, entries: []Entry, deadline_ns: i64 = 0, options: Mount_Options = {}) -> Future($T=Unit)
```

async_mount_child mounts a child over an already mounted parent's entry on a
blocking-pool worker. Await the parent's successful async_mount Future before
starting this operation. The caller keeps both containers, `path`, and
`entries` and the compression table alive and unchanged until this Future finishes.

On .None, the caller owns the child mount and must unmount it, even when the
Future's Unit result is ignored. A late deadline or cancellation after a
successful mount triggers cleanup on a blocking worker.

Defined at [`containerfs/async.odin:92`](https://github.com/hectormiguel1/weave/blob/main/containerfs/async.odin#L92).

### `cache_usage`

```odin
cache_usage :: proc(b: ^Cache_Budget) -> int
```

Defined at [`containerfs/compression.odin:26`](https://github.com/hectormiguel1/weave/blob/main/containerfs/compression.odin#L26).

### `catalog_destroy`

```odin
catalog_destroy :: proc(t: ^Catalog) -> Error
```

Quiesce direct users of borrowed container pointers before teardown.
Outstanding leases and rings return Busy before any source is retired.

Defined at [`containerfs/catalog.odin:251`](https://github.com/hectormiguel1/weave/blob/main/containerfs/catalog.odin#L251).

### `catalog_filesystem`

```odin
catalog_filesystem :: proc(t: ^Catalog) -> FS
```

Defined at [`containerfs/catalog.odin:237`](https://github.com/hectormiguel1/weave/blob/main/containerfs/catalog.odin#L237).

### `catalog_loose`

```odin
catalog_loose :: proc(t: ^Catalog, name: string, path: string, layer: Layer = .Loose) -> Error
```

Map a single physical file under an explicit logical name. Lookup never
joins untrusted archive keys to a host directory or probes the host.

Defined at [`containerfs/catalog.odin:73`](https://github.com/hectormiguel1/weave/blob/main/containerfs/catalog.odin#L73).

### `catalog_mount`

```odin
catalog_mount :: proc(t: ^Catalog, layer: Layer, path: string, entries: []Entry, options: Mount_Options = {}, priority: int = 0, parent: ^Container = nil) -> (container: ^Container, err: Error)
```

This synchronous operation can map files and decode the parent member.
For children, path is the parent's logical member name.

Defined at [`containerfs/catalog.odin:38`](https://github.com/hectormiguel1/weave/blob/main/containerfs/catalog.odin#L38).

### `catalog_put`

```odin
catalog_put :: proc(t: ^Catalog, path: string, bytes: []u8) -> Error
```

An edit shadows all file layers. Views keep their own version when the
edit is replaced. Revert still requires the mount itself to be idle.

Defined at [`containerfs/catalog.odin:102`](https://github.com/hectormiguel1/weave/blob/main/containerfs/catalog.odin#L102).

### `catalog_revert`

```odin
catalog_revert :: proc(t: ^Catalog, path: string) -> (err: Error)
```

Defined at [`containerfs/catalog.odin:151`](https://github.com/hectormiguel1/weave/blob/main/containerfs/catalog.odin#L151).

### `catalog_try_view`

```odin
catalog_try_view :: proc(t: ^Catalog, path: string, offset: i64 = 0, size: i64 = -1) -> (View, Error)
```

Defined at [`containerfs/catalog.odin:229`](https://github.com/hectormiguel1/weave/blob/main/containerfs/catalog.odin#L229).

### `catalog_view`

```odin
catalog_view :: proc(t: ^Catalog, path: string, offset: i64 = 0, size: i64 = -1) -> (View, Error)
```

Defined at [`containerfs/catalog.odin:233`](https://github.com/hectormiguel1/weave/blob/main/containerfs/catalog.odin#L233).

### `filesystem`

```odin
filesystem :: proc(c: ^Container) -> FS
```

filesystem returns the FS record for c. The record holds c's address, so keep c alive and in place while
the record is in use. After unmount every call on the record returns .Closed.

Defined at [`containerfs/container.odin:203`](https://github.com/hectormiguel1/weave/blob/main/containerfs/container.odin#L203).

### `load`

```odin
load :: proc(data: rawptr, path: string, allocator: Allocator) -> ([]u8, Error)
```

load returns a fresh copy of entry `path`, allocated with `allocator`. The result is non-nil and the caller
frees it with delete. Unknown paths return .Invalid. Allocation failure returns .Out_Of_Memory.

A compressed entry that is not in the cache is decoded straight into the caller's memory, and the cache stays
as it is. Use view for bytes that several readers share.

Defined at [`containerfs/container.odin:241`](https://github.com/hectormiguel1/weave/blob/main/containerfs/container.odin#L241).

### `mount`

```odin
mount :: proc(c: ^Container, path: string, entries: []Entry, options: Mount_Options = {}) -> Error
```

mount maps `path` read-only and indexes `entries`. It runs outside the runtime and may block.

The entries must lie inside the backing file, may not repeat a path, and may be empty. Zero-size entries
are valid. An empty backing file is accepted when every entry is zero-size. The file size used for range
checks is the length of the mapping itself. If the file changes size between the stat and the mapping,
mount fails with .IO.

Errors: .Invalid for bad entries or a duplicate path, .IO when the file cannot be opened or mapped,
.Out_Of_Memory when the index cannot be allocated, .Capacity for a size that does not fit in int. A failed
mount releases everything it took and leaves c mountable again. Mounting a mounted container returns .Busy.
Mounting after unmount returns .Closed.

Defined at [`containerfs/container.odin:74`](https://github.com/hectormiguel1/weave/blob/main/containerfs/container.odin#L74).

### `mount_child`

```odin
mount_child :: proc(c: ^Container, parent: ^Container, path: string, entries: []Entry, options: Mount_Options = {}) -> Error
```

mount_child mounts `c` over the bytes of `parent`'s entry named `path`. Child entry offsets and sizes are
relative to the start of that parent entry, so an entry may not run past the end of the parent entry.

The child borrows mapped bytes or a decoded cache entry. It keeps a pin on the
parent until its own unmount. Parent unmount returns .Busy while a child is mounted.

Lock order: the parent is pinned before the child's lock is taken, and the child's unmount releases its
lock before it unpins the parent. Neither path holds both locks at once.

Errors: .Invalid for a nil container, `c == parent`, a missing parent path, bad ranges, or a
duplicate path. .Closed when the parent is not mounted. .Busy when c is already mounted. .Out_Of_Memory
when the index cannot be allocated. Every failure releases its index and its parent pin, and c stays
mountable.

Defined at [`containerfs/container.odin:93`](https://github.com/hectormiguel1/weave/blob/main/containerfs/container.odin#L93).

### `mount_empty`

```odin
mount_empty :: proc(c: ^Container, paths: Path_Mode = .Exact) -> (err: Error)
```

Start an empty writable tree without an OS file. The same unmount and
lease rules apply to this container and any children mounted inside it.

Defined at [`containerfs/container.odin:378`](https://github.com/hectormiguel1/weave/blob/main/containerfs/container.odin#L378).

### `mount_populated`

```odin
mount_populated :: proc(c: ^Container, user: rawptr, populate: proc(_: rawptr, _: FS) -> Error) -> (err: Error)
```

Build a private in-memory tree, then publish it as one mount. The callback
runs synchronously and may only use the supplied worker callbacks. It must
finish all edits and retain no references to staging storage.

Defined at [`containerfs/serialize.odin:11`](https://github.com/hectormiguel1/weave/blob/main/containerfs/serialize.odin#L11).

### `read_at`

```odin
read_at :: proc(data: rawptr, path: string, dst: []u8, offset: i64) -> Transfer
```

read_at copies bytes of entry `path` into dst, starting at `offset` within the entry.

It is synchronous and meant for a blocking worker. An unknown path, or a negative offset, returns .Invalid.
An offset past the end returns .EOF with n = 0. A read that reaches the end copies what remains, returns
n &lt; len(dst), and reports .EOF. A read that fits completes with .None. The offset is absolute within the
entry, so calls share no cursor.

Defined at [`containerfs/container.odin:215`](https://github.com/hectormiguel1/weave/blob/main/containerfs/container.odin#L215).

### `release_view`

```odin
release_view :: proc(v: ^View)
```

Defined at [`containerfs/view.odin:113`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view.odin#L113).

### `subview`

```odin
subview :: proc(parent: ^View, offset: int, size: int) -> (view: View, err: Error)
```

A subview has its own lease and may outlive the original View.

Defined at [`containerfs/view.odin:100`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view.odin#L100).

### `try_view`

```odin
try_view :: proc(c: ^Container, path: string, offset: i64 = 0, size: i64 = -1) -> (View, Error)
```

try_view borrows mapped or already decoded bytes without waiting.
An edited mount also uses a try-lock for the directory index. A cold compressed entry returns .Busy. A size
of -1 selects the rest of the member. Explicit ranges must fit exactly.

Defined at [`containerfs/view.odin:16`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view.odin#L16).

### `unmount`

```odin
unmount :: proc(c: ^Container) -> Error
```

unmount releases the index and, for a root, the mapping. For a child it releases the parent pin after the
child's lock is released. It returns .Busy while any read, view or child mount is in flight, and then
changes nothing, so the caller can retry. It returns .Invalid for a container never mounted, and .Closed
for one already unmounted.

Defined at [`containerfs/container.odin:159`](https://github.com/hectormiguel1/weave/blob/main/containerfs/container.odin#L159).

### `view`

```odin
view :: proc(c: ^Container, path: string, offset: i64 = 0, size: i64 = -1) -> (View, Error)
```

view is the task API. Cold decodes and contended edits use a pool job.
If cancellation wins during a decode, release the worker's lease here.

Defined at [`containerfs/view.odin:95`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view.odin#L95).

### `view_ring_close`

```odin
view_ring_close :: proc(r: ^View_Ring)
```

Defined at [`containerfs/view_ring.odin:255`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view_ring.odin#L255).

### `view_ring_destroy`

```odin
view_ring_destroy :: proc(r: ^View_Ring) -> Error
```

Join the loop and stop all producer and consumer access before destroy.
A ring whose loop never started can also be destroyed.

Defined at [`containerfs/view_ring.odin:263`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view_ring.odin#L263).

### `view_ring_init`

```odin
view_ring_init :: proc(r: ^View_Ring, c: ^Container, capacity: int, wake: proc(_: rawptr) = nil, user: rawptr = nil, options: View_Ring_Options = {}) -> Error
```

Use fresh, zero-initialized storage. The optional wake hook runs outside
locks on the loop task. It should notify the host and return promptly.

Defined at [`containerfs/view_ring.odin:45`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view_ring.odin#L45).

### `view_ring_poll`

```odin
view_ring_poll :: proc(r: ^View_Ring) -> (View_Completion, Error)
```

Caller takes ownership of result.view on success. A member error is
delivered in result.err. .Busy means the next completion is pending.

Defined at [`containerfs/view_ring.odin:91`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view_ring.odin#L91).

### `view_ring_recv`

```odin
view_ring_recv :: proc(r: ^View_Ring, deadline_ns: i64 = 0) -> (View_Completion, Error)
```

Cooperative receive. Host threads should use poll and the wake hook.

Defined at [`containerfs/view_ring.odin:107`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view_ring.odin#L107).

### `view_ring_run`

```odin
view_ring_run :: proc(r: ^View_Ring) -> (unit: Unit, err: Error)
```

Run once in a Weave task. Close drains admissions. Cancellation stops
the loop after any in-flight worker returns. Destroy reclaims unread views.

Defined at [`containerfs/view_ring.odin:198`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view_ring.odin#L198).

### `view_ring_submit`

```odin
view_ring_submit :: proc(r: ^View_Ring, path: string, offset: i64 = 0, size: i64 = -1) -> (ticket: u64, err: Error)
```

Defined at [`containerfs/view_ring.odin:75`](https://github.com/hectormiguel1/weave/blob/main/containerfs/view_ring.odin#L75).

### `visit_tree`

```odin
visit_tree :: proc(c: ^Container, user: rawptr, visit: proc(_: rawptr, _: string, _: FS_Info, _: []u8) -> Error) -> (err: Error)
```

Synchronous serialization on a worker. The visitor receives a stable
snapshot in path order, with at most one cache lease at a time. Borrowed
names and data expire on return. The visitor must not mutate this mount.

Defined at [`containerfs/serialize.odin:50`](https://github.com/hectormiguel1/weave/blob/main/containerfs/serialize.odin#L50).

### `with_view`

```odin
with_view :: proc(c: ^Container, path: string, user: rawptr, fn: View_Proc) -> Error
```

with_view calls fn with a zero-copy, read-only view of entry `path`. The view is valid only inside fn, and
fn must not keep it. The container stays pinned for the whole call, so unmount returns .Busy from inside fn.
An empty entry gives an empty view. Unknown paths return .Invalid.

Defined at [`containerfs/container.odin:267`](https://github.com/hectormiguel1/weave/blob/main/containerfs/container.odin#L267).

