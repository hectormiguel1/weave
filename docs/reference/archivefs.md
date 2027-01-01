# Package `archivefs`

Read-only archive filesystem provider with nested mounting.

Writable, in-memory TAR and ZIP filesystems. Archive parsing and encoding
take place on workers. The source and destination can be any Weave FS.

Source: [`archivefs/`](https://github.com/hectormiguel1/weave/blob/main/archivefs).

| Constants | Types | Procedures | Groups | Variables | Total |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | 2 | 4 | 0 | 0 | 6 |

## Types

### `Format`

```odin
Format :: distinct enum int {
	Tar,
	Zip,
}
```

Defined at [`archivefs/archive.odin:15`](https://github.com/hectormiguel1/weave/blob/main/archivefs/archive.odin#L15).

### `Options`

```odin
Options :: distinct struct {max_bytes: int, max_entries: int, max_ratio: int}
```

Defined at [`archivefs/archive.odin:17`](https://github.com/hectormiguel1/weave/blob/main/archivefs/archive.odin#L17).

## Procedures

### `async_mount`

```odin
async_mount :: proc(c: ^Container, path: string, format: Format, source: FS = {}, options: Options = {}, deadline_ns: i64 = 0) -> Future($T=Unit)
```

Defined at [`archivefs/archive.odin:153`](https://github.com/hectormiguel1/weave/blob/main/archivefs/archive.odin#L153).

### `async_save`

```odin
async_save :: proc(c: ^Container, path: string, format: Format, destination: FS = {}, deadline_ns: i64 = 0) -> Future($T=Unit)
```

Defined at [`archivefs/archive.odin:249`](https://github.com/hectormiguel1/weave/blob/main/archivefs/archive.odin#L249).

### `mount`

```odin
mount :: proc(c: ^Container, path: string, format: Format, source: FS = {}, options: Options = {}, deadline_ns: i64 = 0) -> Error
```

Defined at [`archivefs/archive.odin:120`](https://github.com/hectormiguel1/weave/blob/main/archivefs/archive.odin#L120).

### `save`

```odin
save :: proc(c: ^Container, path: string, format: Format, destination: FS = {}, deadline_ns: i64 = 0) -> Error
```

Defined at [`archivefs/archive.odin:233`](https://github.com/hectormiguel1/weave/blob/main/archivefs/archive.odin#L233).

