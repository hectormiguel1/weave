# Borrowed ranges and queued slices

This optional benchmark imports the sibling `ff13-studio/sdk/asset` and `ff13-studio/sdk/vfs` packages. Weave itself has no dependency on that repository. Run from Weave's root with the two checkouts side by side.

```sh
mkdir -p build
scripts/with-nasm.sh "$HOME/Development/SDK/Odin/odin" build benchmarks/views -o:speed -out:build/views
for i in 1 2 3 4 5; do ./build/views; done
```

## Linux amd64 sample

Each process warms each variant once and reports its median of seven timed passes. The table gives the median and range of those five process medians in ns per request. Odin was `dev-2026-12-nightly:709b1cf`. The host was shared, without CPU pinning.

| Operation | Median | Range |
| --- | ---: | ---: |
| FF13 held Blob slice | 1.15 | 1.14–2.19 |
| Weave held View slice | 1.04 | 1.00–1.76 |
| FF13 generic asset.view and destroy | 47.00 | 43.63–82.99 |
| Weave mapped try_view and release | 17.22 | 16.60–26.49 |
| Weave cached zlib try_view and release | 26.52 | 25.97–43.25 |
| FF13 queued vfs.Slice | 721.51 | 666.36–727.46 |
| Weave queued View_Ring | 144.32 | 143.64–156.38 |

The fixture contains a 1 MiB payload followed by a zlib copy. Both libraries map the same file. Each pass requests the same 100,000 seeded random 4 KiB ranges, checking the first and last byte of each. All variants produced checksum 25483992. Direct acquisitions also assert pointer identity. Mount, warm-up, first inflation and runtime startup are outside timing. This measures access overhead with hot pages. It does not measure full 4 KiB transfers, cold I/O, inflation, game parsing or frame rate.

A held slice needs no new ownership. A fresh FF13 `asset.view` creates a generic Blob, clones its path and retains its backing. Weave's `try_view` searches a two-entry immutable index and returns a small value holding a reference. The queued variants both use one host, one servicing worker, a 32-slot window and the same wake and polling protocol. Each window drains fully before the next. The host releases results directly with `asset.destroy` or `cf.release_view`. FF13 supports multiple submitters, inboxes and typed assets. The Weave ring is single-producer and single-consumer, borrows the path, and publishes batches in FIFO order. The difference includes those API choices.

Keep a view for many related offsets and slice its bytes in place. Use a separate lease for a longer lifetime, and queue when delivery on another thread is useful.
