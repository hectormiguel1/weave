# Package `files`

Re-exported async file I/O, filesystem provider, and batch loading APIs (`odin doc -doc-format` omits single-proc aliases; see `weave.md` for full signatures).

Source: [`files/`](https://github.com/hectormiguel1/weave/blob/main/files).

| Constants | Types | Procedures | Groups | Variables | Total |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | 25 | 0 | 0 | 0 | 25 |

## Types

### `Blob`

```odin
Blob :: w.Blob
```

Defined at [`files/aliases.odin:39`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L39).

### `Byte_Lease`

```odin
Byte_Lease :: w.Byte_Lease
```

Reference-counted blobs and batch loads.

Defined at [`files/aliases.odin:38`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L38).

### `Dir_Entry`

```odin
Dir_Entry :: w.Dir_Entry
```

Defined at [`files/aliases.odin:53`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L53).

### `Error`

```odin
Error :: w.Error
```

Common result and unit types.

Defined at [`files/aliases.odin:6`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L6).

### `FS`

```odin
FS :: w.FS
```

Filesystem interface, reads, metadata, and mutations.

Defined at [`files/aliases.odin:50`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L50).

### `FS_Change`

```odin
FS_Change :: w.FS_Change
```

Defined at [`files/aliases.odin:55`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L55).

### `FS_Handle`

```odin
FS_Handle :: w.FS_Handle
```

Defined at [`files/aliases.odin:87`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L87).

### `FS_Info`

```odin
FS_Info :: w.FS_Info
```

Defined at [`files/aliases.odin:52`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L52).

### `FS_Kind`

```odin
FS_Kind :: w.FS_Kind
```

Defined at [`files/aliases.odin:51`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L51).

### `FS_Methods`

```odin
FS_Methods :: w.FS_Methods
```

Receiver-style filesystem methods and provider adapters.

Defined at [`files/aliases.odin:77`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L77).

### `FS_Op`

```odin
FS_Op :: w.FS_Op
```

Defined at [`files/aliases.odin:54`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L54).

### `FS_Ops`

```odin
FS_Ops :: w.FS_Ops
```

Defined at [`files/aliases.odin:56`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L56).

### `File`

```odin
File :: w.File
```

Defined at [`files/aliases.odin:11`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L11).

### `File_Info`

```odin
File_Info :: w.File_Info
```

Defined at [`files/aliases.odin:12`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L12).

### `File_Range`

```odin
File_Range :: w.File_Range
```

Batched positional ranges and core:io adapter.

Defined at [`files/aliases.odin:31`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L31).

### `Load_Result`

```odin
Load_Result :: w.Load_Result
```

Defined at [`files/aliases.odin:40`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L40).

### `Open_File`

```odin
Open_File :: w.Open_File
```

Defined at [`files/aliases.odin:86`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L86).

### `Open_Mode`

```odin
Open_Mode :: w.Open_Mode
```

Filesystem handles and read/write operations.

Defined at [`files/aliases.odin:85`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L85).

### `Provider_Ops`

```odin
Provider_Ops :: w.Provider_Ops
```

Defined at [`files/aliases.odin:81`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L81).

### `Read_Range`

```odin
Read_Range :: w.Read_Range
```

Defined at [`files/aliases.odin:57`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L57).

### `Transfer`

```odin
Transfer :: w.Transfer
```

File handles, metadata, and positional I/O.

Defined at [`files/aliases.odin:10`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L10).

### `Unit`

```odin
Unit :: w.Unit
```

Defined at [`files/aliases.odin:7`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L7).

### `Walk_Entry`

```odin
Walk_Entry :: w.Walk_Entry
```

Defined at [`files/aliases.odin:97`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L97).

### `Walk_Options`

```odin
Walk_Options :: w.Walk_Options
```

Directory traversal.

Defined at [`files/aliases.odin:96`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L96).

### `Walker`

```odin
Walker :: w.Walker
```

Defined at [`files/aliases.odin:98`](https://github.com/hectormiguel1/weave/blob/main/files/aliases.odin#L98).

