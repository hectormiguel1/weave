# Per-member codecs and encoded export for containerfs V1

**Proposed for review**

## Objective

Edit one member of a pack and export it without decoding or recompressing the others. The application can mix plain files, built-in codecs and external Odin packages such as zstd. Weave handles lazy reads and explicit per-member encoding without a zstd dependency.

For a TAR-like pack with independent zstd payloads, Weave supplies stored bytes and sizes. The writer records each member's codec, headers, padding, offsets and checksums, builds the index and publishes the archive. Compressing an entire TAR stream is a separate operation.

## Public contract

### Per-mount bindings

Append `custom_compression: []Custom_Compression` to [`Mount_Options`](../containerfs/compression.odin). Each row binds a path to one codec. Multiple members can share a codec. There is no global registration step.

```odin
Decoder :: #type proc(
    ctx: ^compress.Context,
    expected_output_size: int,
    options: compress.Options,
    allocator: runtime.Allocator,
) -> compress.Error

Encoder :: #type proc(
    output: ^[dynamic]byte,
    input: []byte,
    options: compress.Options,
    allocator: runtime.Allocator,
) -> compress.Error

Compression_Codec :: struct {
    tag:    u64,
    decode: Decoder,
    encode: Encoder,
}

Custom_Compression :: struct {
    path:         string,
    codec:        Compression_Codec,
    decoded_size: i64,
}
```

The writer maps the application's `tag` to an archive method. Weave preserves the tag across renames. Tags are local to the application. Never serialize procedure addresses.

Here `cf` means `containerfs`. Pass matching procedures directly or supply adapters that select a compression level and translate errors into `compress.Error`.

```odin
zstd_codec := cf.Compression_Codec{
    tag    = 1,
    decode = decode_zstd,
    encode = encode_zstd,
}
decode_only := cf.Compression_Codec{
    tag    = 2,
    decode = deflate.decompress_zlib_from_context,
}
opts := cf.Mount_Options{
    compression = {{"index", .Gzip, 2048}},
    custom_compression = {
        {"texture", zstd_codec, 8192},
        {"audio", decode_only, 4096},
    },
}
```

The parser supplies stored ranges in `[]cf.Entry`, exact decoded sizes in the two tables and trusted callbacks for known formats. Reject unknown formats. Unlisted members are plain. Custom rows require a decoder and may omit the encoder.

Keep `Entry`, all five `Codec` values, three-field `Compression` rows and mount signatures unchanged. Zero and named options still work. Document that full positional `Mount_Options` literals need a trailing `nil` or named fields.

### Mounting and ownership

Apply both tables to `mount`, `mount_child`, their async forms and `catalog_mount`. Use the mount's path rules, including `.Archive` for catalogs. Children can share a budget but supply independent bindings. Mounting a child may decode and pin its parent member.

Keep entries, paths and tables alive and unchanged until return or future completion. Copy the resolved codec and size by value. Never consult the tables afterward. Mounted entries start cold. If mounting fails, release acquired resources and leave a fresh target reusable.

### Lazy reads

The first read decodes the whole member, even for a one-byte range. Reads, views, handles, child mounts and logical export through `visit_tree` share the result. Metadata reports the declared length. A cold `try_view` returns `.Busy` without decoding.

Reserve `max(1, decoded_size)` bytes under both applicable budgets. Allow one in-flight decode per member. Run callbacks outside the budget lock so different members can decode concurrently. Cache successes until eviction. Views and children pin their bytes.

Weave supplies a slice-backed context over the stored range, empty heap-backed output, the exact expected size and `options.max_output_size = max(1, expected_output_size)`. The decoder advances `ctx.window` by the consumed bytes, rejects trailing data and appends to `ctx.output`.

The encoder and decoder receive the thread-safe heap allocator and read-only input. They honor the output cap, release their scratch space, retain no references and return `nil` on success. Weave owns output even on failure. A payload limit cannot bound private allocations by a trusted codec.

Callbacks run synchronously and must support concurrent calls. They must avoid Weave task APIs and reentry into the mount. Cancellation cannot interrupt a running codec.

### Member identity after edits

The binding follows the member when [an edit replaces its original record](../containerfs/mutate.odin). Track it independently of the current path and payload.

| Operation | Result |
| --- | --- |
| Patch, append, truncate or replace | Keep the codec or plain status. Decode old bytes only if needed. |
| Rename file or directory | Move bindings and edit status with each member. |
| Rename over a file | The source binding replaces the destination's. |
| Delete and recreate, or copy to a fresh path | Apply the new-file policy. |
| Copy over an existing file | Keep the destination's binding. |
| Failure or no-op | Keep the previous version and binding. |

A content replacement counts as an edit even if the bytes match. Existing leases and children keep their version. Editing, closing and unmounting never invoke an encoder.

### Explicit encoded export

Keep [`visit_tree`](../containerfs/serialize.odin) for logical bytes. Add `visit_encoded_tree` for stored bytes.

```odin
Member_Codec :: union { Codec, Compression_Codec }

Export_Options :: struct {
    new_files:         Member_Codec,
    max_encoded_bytes: int,
}

Encoded_Member :: struct {
    path:   string,
    info:   w.FS_Info,
    codec:  Member_Codec,
    stored: []byte,
}

Encoded_Visitor :: #type proc(user: rawptr, member: Encoded_Member) -> w.Error
```

`visit_encoded_tree(c: ^Container, user: rawptr, visit: Encoded_Visitor, options: Export_Options = {}) -> w.Error`

```odin
cf.visit_encoded_tree(&pack, &writer, emit, {new_files = zstd_codec}) or_return
```

A nil `Member_Codec` means plain. The two non-nil variants identify built-in and custom codecs. The writer gets the current logical length in `info.size` and the exact stored length before padding in `len(stored)`.

| Member | Visitor receives |
| --- | --- |
| Directory | Nil payload and codec, size zero |
| Unchanged file, including rename only | Original stored range and codec, byte for byte. No codec calls or cache fills. |
| Edited plain file | Current logical bytes |
| Edited compressed file | Current bytes encoded once with the original codec. Built-ins use SDK defaults. |
| New file | Plain by default, or encoded with `options.new_files` for this export |

The example applies zstd to every new file. A custom new-file codec only needs an encoder. Files in `mount_empty` or `mount_populated` count as new. Export leaves all bindings and edits intact, so a later export can choose a different policy for those files.

Export never resets edit status. Re-encode each edited compressed member once per walk. Pass unchanged members through without validating their streams, even when only a decoder exists. This preserves any existing corruption. Read them first if validation is required.

### Export lifetime and failure

Pin one container and visit a stable snapshot in path order under the writer lock. Readers can continue. Release directory and cache mutexes before callbacks. Borrowed paths and bytes are read-only and expire when the visitor returns. The visitor runs synchronously on a worker. It must never mutate the mount or call Weave task APIs.

Give each encoder an empty heap-backed output array. Set `compress.Options.max_output_size` to `max_encoded_bytes` for each encode. Zero selects `compress.COMPRESS_OUTPUT_ALLOCATE_MAX`. The cap excludes plain and reused bytes. Output may exceed logical size. Check the result before visiting and free temporary output before the next member. Encoding reserves no decode-cache space.

Stop on the first error. Never visit a member whose encoding failed. Release temporary output, pins and locks on every exit. Earlier visitor calls cannot be undone. The writer must discard incomplete output and publish only after a successful walk and archive finalization.

### Validation and errors

| Condition | Required result |
| --- | --- |
| Nil mount decoder, missing entry, duplicate normalized path within or across tables, or more rows than entries | Mount returns `.Invalid` |
| Zero stored length for a compressed entry, negative decoded length, or expansion over the configured ratio | Mount returns `.Invalid` |
| Unknown built-in codec value | Return `.Unsupported` |
| Declared size exceeds either budget, or a read cannot reserve space after evicting idle entries | Mount or read returns `.Capacity` before calling the decoder |
| Weave allocation failure or a codec error carrying `runtime.Allocator_Error` | Return `.Out_Of_Memory` |
| Nil container or visitor, partial tree or negative encoded byte limit | Export returns `.Invalid` before visiting any member |
| Edited or new custom member needs an encoder and none is supplied | Export returns `.Unsupported` for that member. Logical reads and `visit_tree` still work |
| Encoder reports `compress.General_Error.Output_Too_Short` or exceeds its output cap | Export returns `.Capacity` |
| Encoder produces zero bytes, even for compressed empty input | Export returns `.IO` |
| Other codec error, unread decoder input or wrong decoded length | Return `.IO` |
| Visitor returns an error | Return that `w.Error` unchanged |

Keep the 256 MiB default decoded cache and maximum ratio of 1,032 decoded bytes per stored byte. Apply the configured ratio to both tables. Check combined row counts, sizes and ratios without overflow before narrowing values.

Reject newly encoded members above the 1,032 ratio ceiling with `.Invalid` so they can pass the default ratio check on remount. The writer checks tighter reader limits and total archive size.

After a decode failure, discard partial output, undo both reservations, wake waiters and leave the entry cold. A later attempt can retry. Never expose failed bytes or fall back to a different decoder.

## Testing strategy and success criteria

Use Odin `core:testing`, counters and barriers. All existing suites must still pass. No test requires zstd.

1. Mix a plain entry, a built-in and two different callbacks in a consumer test. Pass an SDK decoder directly. Bind the same path differently on a second mount and verify isolation.

2. Overwrite the tables after mounting. Stat and cold `try_view` make zero calls. A one-byte read makes one full decode. A warm view and whole-file read return matching bytes without another call.

3. Concurrent cold reads of one member share one successful decode. With sufficient space, a second member finishes while the first callback waits.

4. Cover every error row, normalized path collisions, the exact ratio boundary and empty output. A pinned member survives pressure. After release, eviction permits another decode. Unmount restores the shared budget in an isolated test.

5. A decoder writes partial bytes and fails. Readers never see partial data. Waiters wake, the failed reservation disappears and a retry succeeds.

6. Exercise async parent and child mounts, catalog lookup and cancellation during a read. Verify cleanup releases pins.

7. Mount two independently compressed members in a consumer test. Rename one and patch the other. Export, rebuild the index from offsets, lengths and tags, then remount. Check both paths and contents. Only the patch requires encoding. Export leaves the renamed payload cold and byte-identical.

8. Cover all five built-ins and a custom pair. Prove unchanged decoder-only members pass through cold. After editing a decoder-only member, encoded export returns `.Unsupported` and logical export still works. Test an empty compressed file and a valid encoding larger than its input. An unchanged payload larger than the encoder cap must pass through intact.

9. Exercise replacement, append, truncate, directory rename, rename over a file, delete and recreate. Export twice with different new-file policies. Only new files follow the policy. Unmount never invokes an encoder.

10. Inject encoder and visitor failures partway through traversal. Verify callback order, error propagation, discarded partial output and a successful retry after cleanup. While the visitor waits, a reader can finish and unmount returns `.Busy`.

## Toolchain and commands

Use the [pinned Odin SDK](../odin-version.txt), currently `dev-2026-12-nightly:709b1cf`. Run in a fresh shell from the repository root on Linux amd64 with NASM available through the project helper.

```sh
set -eu
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
scripts/with-nasm.sh odin check containerfs -no-entry-point
scripts/with-nasm.sh odin test containerfs -debug -out:"$work/containerfs-tests"
scripts/with-nasm.sh odin test tests/consumer -debug -out:"$work/consumer-tests"
scripts/with-nasm.sh odin test archivefs -debug -out:"$work/archivefs-tests"
scripts/with-nasm.sh odin run examples/compressed_pack -out:"$work/compressed-pack"
git diff --check
WEAVE_ODIN="$(command -v odin)" scripts/check.sh
```

## Project structure and code style

- [Container compression](../containerfs/compression.odin) owns metadata validation, codec dispatch and cache accounting. Keep [async lifetime comments](../containerfs/async.odin) and the [filesystem guide](../docs/FILESYSTEMS.md#compressed-members-and-nested-packs) consistent.
- [Tree nodes](../containerfs/tree.odin) retain member identity across [edits](../containerfs/mutate.odin). [Serialization](../containerfs/serialize.odin) owns the two snapshot visitors.
- Keep cache and failure cases beside [compression tests](../containerfs/compression_test.odin) and [limit tests](../containerfs/limits_test.odin). Put public API coverage in [consumer tests](../tests/consumer/).
- Follow the types above and the [compressed pack example](../examples/compressed_pack/main.odin). Use `Upper_Snake_Case` types, `lower_snake_case` procedures and fields, named mount options and short error returns.

## Boundaries

- **Always** preserve the existing cache, lease and cancellation rules. Validate input before invoking application code. Run the relevant tests before committing changes.
- **Ask first** before changing public signatures, adjusting limits or adding dependencies or build requirements.
- **Never** vendor or import zstd into Weave, register codecs globally, mutate a mapped backing file or silently fall back to plain bytes.

## Out of scope for V1

- Automatic save, repacking on unmount and recursive child export. The application chooses when to save each container.
- Whole-archive compression and merged catalog export. This API visits one container at member boundaries.
- Global codec IDs or discovery. The writer owns the mapping between tags and archive metadata.
- Stateful callback data and dictionary management. These need a separate lifetime contract.
- Streaming or partial decoding. The cache leases complete members.
- New TAR or ZIP methods. [`archivefs`](../archivefs/archive.odin) delegates those formats to Odin.

## Open questions

None. The proposed API awaits approval.
