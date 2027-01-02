# Mapped entry lookup

This benchmark measures path normalization when entries share a long prefix. It compares exact keys with archive queries that use a leading separator, backslashes and mixed ASCII case.

A hit calls `try_view`, checks the pointer and releases the view. Each query must point to the expected byte in the mapping. A miss changes the first directory from `SHARED` to `ABSENT` and checks for `.Invalid`. Neither case reads the payload.

Build from the repository root with the pinned Odin compiler.

```sh
mkdir -p build
odin run tools/weave-tool -- nasm -- odin build benchmarks/lookup -o:speed -out:build/weave-lookup
build/weave-lookup
```

Each output line gives the mode, entry count and nanoseconds per lookup. Each case warms up for 100,000 queries, then records three passes of 100,000 queries. A fixed seed supplies the same index sequence to each pass. Mounting and building query strings happen outside timing.

## Linux amd64 sample

Median nanoseconds per lookup from three passes on [Weave fcfbf88](https://github.com/hectormiguel1/weave/tree/fcfbf88ba906515ce8c40790ed01ed010292633e). The [raw data](linux-amd64.csv) contains each pass. The CSV names the normalized column `Archive`.

| Entries | Exact hit | Normalized hit | Miss |
|---:|---:|---:|---:|
| 2 | 30.69 | 42.42 | 17.80 |
| 128 | 70.94 | 76.92 | 19.94 |
| 16384 | 248.52 | 271.13 | 21.71 |
