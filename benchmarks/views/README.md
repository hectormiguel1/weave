# Borrowed ranges and queued slices

This optional benchmark imports the `sdk/asset` and `sdk/vfs` packages from an external `ff13-studio` checkout placed beside this repository. Weave itself does not depend on it. Run from the repository root.

```sh
mkdir -p build
scripts/with-nasm.sh "$WEAVE_ODIN" build benchmarks/views -o:speed -out:build/views
for i in 1 2 3 4 5; do ./build/views; done
```

The fixture contains a 1 MiB payload followed by a zlib copy. Both libraries map the same file. Each pass requests the same 100,000 seeded random 4 KiB ranges, checking the first and last byte of each. Direct acquisitions also assert pointer identity. Mount, warm-up, first inflation and runtime startup are outside timing. This measures access overhead with hot pages. It does not measure full 4 KiB transfers, cold I/O, inflation, game parsing or frame rate.

A held slice needs no new ownership. A fresh SDK `asset.view` creates a generic Blob, clones its path and retains its backing. Weave's `try_view` searches a two-entry immutable index and returns a small value holding a reference. The queued variants both use one host, one servicing worker, a 32-slot window and the same wake and polling protocol. Each window drains fully before the next. The host releases results directly with `asset.destroy` or `cf.release_view`. The SDK supports multiple submitters, inboxes and typed assets. The Weave ring is single-producer and single-consumer, borrows the path, and publishes batches in FIFO order. The difference includes those API choices.

Keep a view for many related offsets and slice its bytes in place. Use a separate lease for a longer lifetime, and queue when delivery on another thread is useful.
