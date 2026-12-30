# Weave source graphs

Snapshot of [`61b6e202`](https://github.com/hectormiguel1/weave/tree/61b6e202143519324d3108a788c8d8f81aee57c4). The Odin parser reported 89 errors in eight files. See [missing symbols and call sites](coverage.md) before tracing Linux networking, futures or streams.

Download an HTML file and open it locally. Both viewers work offline.

- [Source graph](graph.html) includes all 14,304 indexed nodes and 20,391 edges in 162 files. Search by symbol or filter by source group.
- [Semantic graph](semantic.html) connects 45 concepts through 79 relationships. Select a node or arrow to see the source line behind each interpretation.

Query the snapshots from the repository root with Graphify.

```sh
graphify query "queue_push_locked scheduler" --graph graphs/graph.json
graphify query "Task scheduler" --graph graphs/semantic.json
```

The local post-commit hook updates the working index in `graphify-out/`. These snapshots stay at the revision above until republished. Keep memories and reflections local.

See [NOTICE](NOTICE) for the viewer licenses.
