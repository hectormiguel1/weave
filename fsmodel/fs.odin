package fsmodel

// Plain data for path operations. No runtime or scheduler dependency.

FS_Kind :: enum { File, Directory, Symlink, Other }
FS_Info :: struct { kind: FS_Kind, size: i64 }
Dir_Entry :: struct { name: string, using info: FS_Info }

FS_Op :: enum { Mkdir, Mkdir_All, Create, Write, Write_At, Append, Truncate, Rename, Remove }
FS_Change :: struct {
	op: FS_Op,
	path, destination: string,
	bytes: []byte, // read-only, borrowed through completion
	offset: i64,   // length for Truncate
}
