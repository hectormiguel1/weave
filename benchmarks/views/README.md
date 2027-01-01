# Borrowed ranges and queued slices

This optional benchmark compares mapped range access in Weave and the `ff13-studio` SDK. Place the SDK checkout beside this repository for its `sdk/asset` and `sdk/vfs` packages. Run from the repository root with the pinned compiler.

```sh
mkdir -p build
odin run tools/weave-tool -- nasm -- odin build benchmarks/views -o:speed -out:build/views
for i in 1 2 3 4 5; do ./build/views; done
```

The fixture contains a 1 MiB payload followed by a zlib copy. Both libraries map the same file. Each pass requests the same 100,000 seeded random 4 KiB ranges and checks the first and last byte. Direct acquisitions also assert pointer identity. Mount, warm-up, first inflation and runtime startup are outside timing. The timing measures access to a warm range. It includes just two byte reads per request.

A held slice needs no new ownership. A fresh SDK `asset.view` creates a generic Blob, clones its path and retains its backing. Weave `try_view` searches a two-entry immutable index and returns a small value holding a reference.

Queued variants use one host, one servicing worker, a 32-slot window and the same wake and polling protocol. Each window drains before the next. The host releases results with `asset.destroy` or `cf.release_view`. The SDK supports multiple submitters, inboxes and typed assets. The Weave ring is single-producer and single-consumer, borrows the path and publishes batches in FIFO order, so the comparison includes these API choices.

Keep a view for related offsets and slice its bytes in place. Use a separate lease for a longer lifetime, or queue when another thread should receive the result.
