# Package `fsmodel`

Filesystem entry metadata, open flags, and mutation request models.

Source: [`fsmodel/`](https://github.com/hectormiguel1/weave/blob/main/fsmodel).

| Constants | Types | Procedures | Groups | Variables | Total |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | 5 | 0 | 0 | 0 | 5 |

## Types

### `Dir_Entry`

```odin
Dir_Entry :: distinct struct {name: string, using info: FS_Info}
```

Defined at [`fsmodel/fs.odin:7`](https://github.com/hectormiguel1/weave/blob/main/fsmodel/fs.odin#L7).

### `FS_Change`

```odin
FS_Change :: distinct struct {
	op: FS_Op,
	path: string,
	destination: string,
	bytes: []u8,
	offset: i64,
}
```

Defined at [`fsmodel/fs.odin:10`](https://github.com/hectormiguel1/weave/blob/main/fsmodel/fs.odin#L10).

### `FS_Info`

```odin
FS_Info :: distinct struct {kind: FS_Kind, size: i64}
```

Defined at [`fsmodel/fs.odin:6`](https://github.com/hectormiguel1/weave/blob/main/fsmodel/fs.odin#L6).

### `FS_Kind`

```odin
FS_Kind :: distinct enum int {
	File,
	Directory,
	Symlink,
	Other,
}
```

Defined at [`fsmodel/fs.odin:5`](https://github.com/hectormiguel1/weave/blob/main/fsmodel/fs.odin#L5).

### `FS_Op`

```odin
FS_Op :: distinct enum int {
	Mkdir,
	Mkdir_All,
	Create,
	Write,
	Write_At,
	Append,
	Truncate,
	Rename,
	Remove,
}
```

Defined at [`fsmodel/fs.odin:9`](https://github.com/hectormiguel1/weave/blob/main/fsmodel/fs.odin#L9).

