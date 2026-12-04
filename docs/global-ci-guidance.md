## CI and test guidance

- Pin the runner image and every tool version in one file. Run lint tools hermetically from those pins, never from the host.
- Run test groups in parallel by default. Measure first: in one real run (Ubuntu, run 46745739829, `tests/ci/fixtures/timings.txt`) the parity recipe took 670s of a 21m30s wall-clock, and one suite inside it took 588s, so shard the slowest suite before anything else.
- One command serves both local and CI tiers. CI calls the same recipe a developer runs, with a group argument to shard.
- Heavy suites run locally. CI is the pinned-environment check, not the first place a failure shows.
- Push, or re-run remote CI, at gates only (all phases green, review converged, an explicit request). Never push per fixer round; the full local suite still runs every round.
- Schedule a weekly full run, and skip it when the same SHA already has a green run.
- Never install a repo pre-push hook that a release flow must hard-stop on. Use an explicit push recipe instead.
- A push wrapper recipe needs its own deny rule for force flags: `--force`, `--force-with-lease`, mirror, delete and `+refspec`. Scope it to maintainer accidents: it cannot stop a hostile config or `--no-verify`, so document its limits.
- An edit-time format hook should run the repo-pinned formatter, not a host one. Treat that as a target where the hook still uses the host tool.
