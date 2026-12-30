# Weave

## Caveman Ultra mandatory

Every agent, coordinator and reviewer. Use Caveman Ultra for replies, progress and handoffs. Short, direct, one fact once. State result, checks and remaining risk. Keep exact commands, paths, errors and safety limits. Use compact Chinese for shared working notes only when shorter and clear to every recipient. Reply in the user's language.

Keep diffs small, complete and readable. No code golf. Preserve required tests, ownership rules and public documentation. Pass this rule to every delegate.

## Pull requests

Start feature, fix, documentation and version bump branches from `origin/next`. Open their PRs against `next`. Only release PRs go from `next` to `main`. Never push directly to either protected branch. See [Releases](CONTRIBUTING.md#releases).

## Graphify

Before coding, work from this checkout's root. This applies to coordinators and delegated agents.

1. When available, read `graphify-out/reflections/LESSONS.md` and the relevant entries in `graphify-out/memory/`. Check prior corrections against current source.
2. On machines with the local AST helper, run `git hook list --show-scope post-commit` and confirm `graphify-ast` appears once. Check `graphify-out/coverage.json` for missing inputs, parser errors, changed source hashes and stale Git pins. If the AST is missing or stale, run `~/.local/bin/graphify-ast "$(git rev-parse --show-toplevel)"`. Recheck freshness after editing source, switching branches or updating submodules.
3. Query the AST with task-specific symbols, for example `graphify query "scheduler queue_push_locked"`. Without a local index, add `--graph graphs/graph.json` and check the snapshot revision in [graphs](graphs/). For design or ownership questions, also run `graphify query "Task scheduler" --graph graphs/semantic.json`. The commit hook refreshes only the AST. Treat the semantic map and HTML views as snapshots. Verify semantic links at their cited file and line before relying on them.
4. After useful, verified work, save one concise source-backed decision or correction with `graphify save-result --question "..." --answer "..." --nodes NODE_ID --outcome useful`, then run `graphify reflect`. For a correction use `--outcome corrected --correction "..."`. Keep both outputs in this checkout under `graphify-out/memory/` and `graphify-out/reflections/`. Exclude secrets, conversations and speculation.

Use verified parsers on tracked production code, its tests and exact recursive Git pins. Include generated production source only at declared output paths. Exclude other untracked files, docs, examples, tools, build copies, scratch, archives and agent artifacts. Never edit the AST JSON or feed Graphify outputs, memories or model text into AST extraction.
