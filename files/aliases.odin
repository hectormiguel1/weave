package files

import w ".."

// Common result and unit types.
Error :: w.Error
Unit :: w.Unit

// File handles, metadata, and positional I/O.
Transfer :: w.Transfer
File :: w.File
File_Info :: w.File_Info
open_file :: w.open_file
open_file_until :: w.open_file_until
close_file :: w.close_file
close_file_cleanup :: w.close_file_cleanup
read_at :: w.read_at
read_at_until :: w.read_at_until
write_at :: w.write_at
write_at_until :: w.write_at_until
read_full_at :: w.read_full_at
read_full_at_until :: w.read_full_at_until
file_stat :: w.file_stat
file_stat_until :: w.file_stat_until
file_sync :: w.file_sync
file_sync_until :: w.file_sync_until
read_entire_file :: w.read_entire_file
read_entire_file_until :: w.read_entire_file_until

// Batched positional ranges and core:io adapter.
File_Range :: w.File_Range
read_ranges_at :: w.read_ranges_at
read_ranges_concurrent_at :: w.read_ranges_concurrent_at
write_ranges_at :: w.write_ranges_at
file_stream :: w.file_stream

// Reference-counted blobs and batch loads.
Byte_Lease :: w.Byte_Lease
Blob :: w.Blob
Load_Result :: w.Load_Result
blob_adopt :: w.blob_adopt
blob_retain :: w.blob_retain
blob_slice :: w.blob_slice
blob_release :: w.blob_release
load_blob :: w.load_blob
async_load :: w.async_load
load_many :: w.load_many

// Filesystem interface, reads, metadata, and mutations.
FS :: w.FS
FS_Kind :: w.FS_Kind
FS_Info :: w.FS_Info
Dir_Entry :: w.Dir_Entry
FS_Op :: w.FS_Op
FS_Change :: w.FS_Change
FS_Ops :: w.FS_Ops
Read_Range :: w.Read_Range
read_file :: w.read_file
read_file_at :: w.read_file_at
read_files_at :: w.read_files_at
stat_path :: w.stat_path
ls :: w.ls
free_listing :: w.free_listing
fs_change :: w.fs_change
mkdir :: w.mkdir
mkdir_all :: w.mkdir_all
create_file :: w.create_file
write_file :: w.write_file
write_file_at :: w.write_file_at
append_file :: w.append_file
truncate_file :: w.truncate_file
rename_path :: w.rename_path
remove_path :: w.remove_path
copy_file :: w.copy_file

// Receiver-style filesystem methods and provider adapters.
FS_Methods :: w.FS_Methods
fs_methods :: w.fs_methods
bind_fs :: w.bind_fs
native_fs :: w.native_fs
Provider_Ops :: w.Provider_Ops
provider_fs :: w.provider_fs

// Filesystem handles and read/write operations.
Open_Mode :: w.Open_Mode
Open_File :: w.Open_File
FS_Handle :: w.FS_Handle
open_path :: w.open_path
handle_close :: w.handle_close
handle_read :: w.handle_read
handle_write :: w.handle_write
handle_async_read :: w.handle_async_read
handle_async_write :: w.handle_async_write

// Directory traversal.
Walk_Options :: w.Walk_Options
Walk_Entry :: w.Walk_Entry
Walker :: w.Walker
walk :: w.walk
walk_next :: w.walk_next
walk_close :: w.walk_close

// Async file handle and filesystem operations.
async_open_file_into :: w.async_open_file_into
async_close_file :: w.async_close_file
async_file_stat :: w.async_file_stat
async_file_sync :: w.async_file_sync
async_read_at :: w.async_read_at
async_read_full_at :: w.async_read_full_at
async_write_at :: w.async_write_at
async_read_ranges_at :: w.async_read_ranges_at
async_write_ranges_at :: w.async_write_ranges_at
async_read_file :: w.async_read_file
async_read_file_at :: w.async_read_file_at
async_read_files_at :: w.async_read_files_at
async_stat_path :: w.async_stat_path
async_ls :: w.async_ls
async_mkdir :: w.async_mkdir
async_mkdir_all :: w.async_mkdir_all
async_create_file :: w.async_create_file
async_write_file :: w.async_write_file
async_write_file_at :: w.async_write_file_at
async_append_file :: w.async_append_file
async_truncate_file :: w.async_truncate_file
async_rename_path :: w.async_rename_path
async_remove_path :: w.async_remove_path
async_copy_file :: w.async_copy_file
