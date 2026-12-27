# Mapped entry lookup

How much does case and slash normalization cost when many entries share a long path prefix?
The hit cases time a successful `try_view`, a pointer check and `release_view`. It compares exact keys with archive queries that have a leading separator, backslashes and mixed ASCII case. Each query must point at its own byte in the mapped file. The miss case changes the first directory from `SHARED` to `ABSENT` and checks for `.Invalid`. The benchmark does not read the payload.

Build from the repository root with the pinned Odin compiler.

```sh
scripts/with-nasm.sh odin build benchmarks/lookup -o:speed -out:/tmp/weave-lookup
/tmp/weave-lookup
```

Each line gives the mode, number of entries and nanoseconds per lookup. Each case warms up for 100,000 queries, then records three more passes of 100,000 each. A fixed seed generates the same index sequence for each pass. Mounting and building strings happen outside the timer.

## Linux amd64 sample

Median nanoseconds per lookup from the three passes on [Weave fcfbf88](https://github.com/hectormiguel1/weave/tree/fcfbf88ba906515ce8c40790ed01ed010292633e). The [raw data](linux-amd64.csv) shows each pass.

| Entries | Exact hit | Normalized hit | Miss |
| ---: | ---: | ---: | ---: |
| 2 | 30.69 | 42.42 | 17.80 |
| 128 | 70.94 | 76.92 | 19.94 |
| 16384 | 248.52 | 271.13 | 21.71 |
