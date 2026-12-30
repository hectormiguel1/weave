# Lazy custom decoders for containerfs V1

**Proposed for review**

## Objective

Let archive authors mix plain entries, built-in codecs and external decoders in one mapped container. An application can import its own Odin zstd package and supply a procedure. Weave handles lazy reads and caching without a zstd dependency.

Compression stays with the archive writer. It calls its encoder on logical bytes borrowed through [`visit_tree`](../containerfs/serialize.odin).

## Public contract

Append `custom_compression: []Custom_Compression` to [`Mount_Options`](../containerfs/compression.odin). Each path selects one decoder. Multiple paths may use the same procedure.

```odin
Decoder :: #type proc(
    ctx: ^compress.Context,
    expected_output_size: int,
    options: compress.Options,
    allocator: runtime.Allocator,
) -> compress.Error

Custom_Compression :: struct {
    path:         string,
    decoder:      Decoder,
    decoded_size: i64,
}
```

In this proposed example, `cf` is `containerfs`. The application supplies `decode_zstd`, adapting its package's errors to `compress.Error` if needed. The last row passes a matching Odin SDK procedure directly.

```odin
opts := cf.Mount_Options{
    compression = {{"index", .Gzip, 2048}},
    custom_compression = {
        {"texture", decode_zstd, 8192},
        {"audio", deflate.decompress_zlib_from_context, 4096},
    },
}
```

The archive parser supplies stored ranges in `[]cf.Entry` and exact decoded sizes in the two tables. Entries in neither table are plain. The application maps known format IDs to trusted procedures and rejects unknown formats.

Keep `Entry`, all five `Codec` values, three-field `Compression` rows and mount signatures unchanged. Zero and named options work as before. Full positional `Mount_Options` literals need a migration. Use named fields or append `nil` for the new slice. Document this in the filesystem guide.

### Mounting and ownership

Both tables apply to `mount`, `mount_child`, their async forms and `catalog_mount`. Follow the mount's path rules, including `.Archive` for catalogs. Children supply independent bindings even when sharing a budget. A child mount may decode and pin its parent's backing member.

Callers keep entries, paths and both tables unchanged until the call returns or the future completes. The mount copies each resolved procedure and size. It never consults the tables afterward. Mounting leaves new entries cold. If mounting fails, release acquired resources and leave a fresh target reusable.

### Decoding and export

The first read decodes the whole member, even for a one-byte range. Reads, views, handles, child mounts and export share the result. Metadata reports the declared length. A cold `try_view` returns `.Busy` without decoding.

Reserve `max(1, decoded_size)` bytes under both applicable budgets. Allow one in-flight decode per member. Run callbacks outside the budget lock so different members can decode concurrently. Cache successes until eviction. Views and children pin their bytes.

Weave supplies a slice-backed context over the stored range, empty heap-backed output, the exact expected size, `options.max_output_size = max(1, expected_output_size)` and the thread-safe heap allocator.

- The decoder reads immutable input, advances `ctx.window` by the bytes consumed and rejects trailing data. It appends to `ctx.output` within the supplied limit and returns `nil` on success.
- Weave owns the output even on failure. The decoder frees its own scratch space and retains no borrowed references. Payload limits cannot constrain arbitrary allocations inside a callback.
- The callback runs synchronously on the decoding thread and must support concurrent calls. It must avoid Weave task APIs and reentry into the mount. Cancellation cannot interrupt a running decoder.

Patches decode old bytes when needed. Whole-file replacement can skip decoding. Edits stay in memory. The writer chooses the encoder and records new offsets, lengths and codec metadata. Borrowed data expires when the visitor returns.

### Errors

| Condition | Required result |
| --- | --- |
| Nil decoder, missing entry, duplicate path within or across tables after path matching, or more rows than entries | Mount returns `.Invalid` |
| Zero stored length for a compressed entry, negative decoded length, or expansion over the configured ratio | Mount returns `.Invalid` |
| Unknown built-in codec value | Mount returns `.Unsupported` |
| Declared size exceeds either budget, or a read cannot reserve space after evicting idle entries | Mount or read returns `.Capacity` before calling the decoder |
| Weave allocation failure or a callback error carrying `runtime.Allocator_Error` | Return `.Out_Of_Memory` |
| Other non-nil decoder error, unread input or output length different from the declaration | Return `.IO` |

Preserve the default 256 MiB cache and maximum ratio of 1,032 decoded bytes per stored byte. A lower configured ratio applies equally to both tables. Check the combined row count before allocating slots and validate sizes before narrowing them to `int`. Avoid overflow in both checks. A declared empty payload must produce zero bytes.

After a decode failure, discard partial output, undo both reservations, wake waiters and leave the entry cold. A later attempt can retry. Never expose failed bytes or fall back to a different decoder.

## Testing strategy and success criteria

Use Odin `core:testing`, counters and barriers. All existing suites must still pass. No test requires zstd.

1. Mix a plain entry, a built-in and two different callbacks in a consumer test. Pass an SDK decoder directly. Bind the same path differently on a second mount and verify isolation.

2. Overwrite the tables after mounting. Stat and cold `try_view` make zero calls. A one-byte read makes one full decode. A warm view and whole-file read return matching bytes without another call.

3. Concurrent cold reads of one member share one successful decode. With sufficient space, a second member finishes while the first callback waits.

4. Cover every error row, normalized path collisions, the exact ratio boundary and empty output. A pinned member survives pressure. After release, eviction permits another decode. Unmount restores the shared budget in an isolated test.

5. A decoder writes partial bytes and fails. Readers never see partial data. Waiters wake, the failed reservation disappears and a retry succeeds.

6. Exercise async parent and child mounts, catalog lookup and cancellation during a read. Verify cleanup releases pins. Patch a file and round-trip its edited bytes through a writer-owned encoder in `visit_tree`.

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

- [Container compression](../containerfs/compression.odin) owns metadata validation, decoder dispatch and cache accounting. Keep [async lifetime comments](../containerfs/async.odin) and the [filesystem guide](../docs/FILESYSTEMS.md#compressed-members-and-nested-packs) consistent.
- Keep cache and failure cases beside [compression tests](../containerfs/compression_test.odin) and [limit tests](../containerfs/limits_test.odin). Put public API coverage in [consumer tests](../tests/consumer/).
- Follow the types above and the [compressed pack example](../examples/compressed_pack/main.odin). Use `Upper_Snake_Case` types, `lower_snake_case` procedures and fields, named mount options and short error returns.

## Boundaries

- **Always** preserve the existing cache, lease and cancellation rules. Validate input before invoking application code. Run the relevant tests before committing changes.
- **Ask first** before changing public signatures, adjusting limits or adding dependencies or build requirements.
- **Never** vendor or import zstd into Weave, register decoders globally, mutate a mapped backing file or bypass validation for custom rows.

## Out of scope for V1

- Encoder registration and automatic repacking. Archive writers already control persistence.
- Codec IDs, discovery and global registries. A path already identifies the member and its decoder.
- Stateful callback data and dictionary management. These need a separate lifetime contract.
- Streaming or partial decoding. The cache leases complete members.
- New TAR or ZIP methods. [`archivefs`](../archivefs/archive.odin) delegates those formats to Odin.

## Open questions

None. The proposed API awaits approval.
