# Mapped entry lookup

This benchmark measures the cost of normalizing case and path separators when entries share a long prefix. It compares exact keys with archive queries containing a leading separator, backslashes and mixed ASCII case.

A hit includes `try_view`, a pointer check and `release_view`. Each query must point to the expected byte in the mapping. A miss replaces the first directory, `SHARED`, with `ABSENT` and checks for `.Invalid`. Neither case reads the payload.

Build from the repository root with the pinned Odin compiler.

```sh
mkdir -p build
scripts/with-nasm.sh odin build benchmarks/lookup -o:speed -out:build/weave-lookup
build/weave-lookup
```

Each line gives the mode, number of entries and nanoseconds per lookup. Each case warms up for 100,000 queries, then records three more passes of 100,000 each. A fixed seed generates the same index sequence for each pass. Mounting and building strings happen outside the timer.

## Linux amd64 sample

Median nanoseconds per lookup from the three passes on [Weave fcfbf88](https://github.com/hectormiguel1/weave/tree/fcfbf88ba906515ce8c40790ed01ed010292633e). The [raw data](linux-amd64.csv) shows each pass. The CSV labels the normalized column `Archive`.

| Entries | Exact hit | Normalized hit | Miss |
| ---: | ---: | ---: | ---: |
| 2 | 30.69 | 42.42 | 17.80 |
| 128 | 70.94 | 76.92 | 19.94 |
| 16384 | 248.52 | 271.13 | 21.71 |
