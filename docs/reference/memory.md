# Package `memory`

Reference-counted byte leases and reusable buffer pools (no runtime required).

Source: [`memory/`](https://github.com/hectormiguel1/weave/blob/main/memory).

| Constants | Types | Procedures | Groups | Variables | Total |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | 3 | 7 | 0 | 0 | 10 |

## Types

### `Blob`

```odin
Blob :: distinct struct {using methods: ^Blob_Methods, bytes: []u8, state: ^Blob_State}
```

Copies alias the same lease. Use retain or slice for a new lifetime.

Defined at [`memory/blob.odin:19`](https://github.com/hectormiguel1/weave/blob/main/memory/blob.odin#L19).

### `Buffer_Pool`

```odin
Buffer_Pool :: distinct struct {
	using methods: ^Buffer_Methods,
	mu: Mutex,
	storage: []u8,
	blocks: []Blob_State,
	head: ^Blob_State,
	active: int,
}
```

All storage and lease records are allocated at construction. Acquire
grants exclusive write access until the caller publishes the bytes.
Reused blocks can contain old data. Only share the initialized prefix.

Defined at [`memory/buffers.odin:11`](https://github.com/hectormiguel1/weave/blob/main/memory/buffers.odin#L11).

### `Byte_Lease`

```odin
Byte_Lease :: distinct struct {bytes: []u8, user: rawptr, release: proc(_: rawptr, _: []u8)}
```

The provider transfers one immutable lease. Release must be thread safe,
nonblocking and callable outside a Weave task.

Defined at [`memory/blob.odin:10`](https://github.com/hectormiguel1/weave/blob/main/memory/blob.odin#L10).

## Procedures

### `blob_adopt`

```odin
blob_adopt :: proc(lease: Byte_Lease) -> (Blob, Error)
```

Defined at [`memory/blob.odin:28`](https://github.com/hectormiguel1/weave/blob/main/memory/blob.odin#L28).

### `blob_release`

```odin
blob_release :: proc(b: Blob)
```

Defined at [`memory/blob.odin:56`](https://github.com/hectormiguel1/weave/blob/main/memory/blob.odin#L56).

### `blob_retain`

```odin
blob_retain :: proc(b: Blob) -> Blob
```

Defined at [`memory/blob.odin:39`](https://github.com/hectormiguel1/weave/blob/main/memory/blob.odin#L39).

### `blob_slice`

```odin
blob_slice :: proc(b: Blob, start: int, end: int) -> (Blob, Error)
```

Half-open [start, end) with an independent reference.

Defined at [`memory/blob.odin:45`](https://github.com/hectormiguel1/weave/blob/main/memory/blob.odin#L45).

### `buffer_acquire`

```odin
buffer_acquire :: proc(p: ^Buffer_Pool) -> (Blob, Error)
```

Defined at [`memory/buffers.odin:62`](https://github.com/hectormiguel1/weave/blob/main/memory/buffers.odin#L62).

### `buffer_pool`

```odin
buffer_pool :: proc(capacity: int, block_size: int) -> (^Buffer_Pool, Error)
```

Defined at [`memory/buffers.odin:26`](https://github.com/hectormiguel1/weave/blob/main/memory/buffers.odin#L26).

### `buffer_pool_destroy`

```odin
buffer_pool_destroy :: proc(p: ^Buffer_Pool) -> Error
```

Stop new acquisitions before destroy. Busy leaves the pool intact.

Defined at [`memory/buffers.odin:89`](https://github.com/hectormiguel1/weave/blob/main/memory/buffers.odin#L89).

