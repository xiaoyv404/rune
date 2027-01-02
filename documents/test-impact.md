# Change-based tests

Run these commands from the repository root in the normal development shell.
The selector is a standalone Dart package. On a fresh checkout, run
`(cd tools/test_impact && dart pub get --enforce-lockfile)` first.

| Command | Scope |
| --- | --- |
| `just test-plan` | Preview changes since the merge base with `origin/master`, plus local edits. |
| `just test-plan --base HEAD` | Preview just the working tree, including staged and non-ignored new files. |
| `just test-plan --json --base <ref>` | Emit the structured plan for tooling. |
| `just test-affected` | Recompute the plan and run selected Flutter and Cargo behavior tests. |
| `just test-affected --base HEAD` | Run only the tests selected for local edits. |
| `just test-all` | Force all Flutter behavior tests and Cargo workspace tests, including the CLI. |
| `just test-flutter` | Run both Flutter test roots in an already prepared checkout. |

Explicit repository-relative file paths **replace the diff** and use the current
snapshot only. Use this to inspect a rule or focus a local run, not as a PR gate:

```sh
just test-plan database/src/connection.rs
just test-affected hand-puppet/tests/acts.rs hand-puppet/tests/rhythm.rs
just test-plan lib/providers/status.dart
just test-affected lib/test/widgets/reveal_update_test.dart
```

## How to read a plan

Each selected target lists a reason. A changed test takes precedence over a
one-hop Dart dependency, which takes precedence over indirect and runtime
matches. `ALL` means the entire suite, not that it passed. A Flutter first
batch is a subset of that suite, **not** an instruction to skip the rest.

Only the two behavior suites are automated here.
Device, E2E, script and platform checks are **manual**. A run with only manual
checks exits 2. In a mixed plan, the exit status covers the automated suites
only. For example, run `scripts/e2e_library_flow.sh` on Linux for the real-app
library lifecycle. A docs-only or empty diff runs no behavior tests.

The runner prepares Flutter dependencies and Rinf for Flutter or Hub changes,
regenerates localizations before Flutter tests and limits Hub to two threads.
The first Flutter batch contains changed test files and tests one edge from a
changed Dart file. Flutter may run these concurrently. Remaining files run in a
separate invocation, without repeating the first batch. Failed preparation stops
execution. A failed batch does not prevent later tests from running. Full local
runs do not inherit CI exclusions, special DST reruns, lint, benchmarks, ignored
tests, or device setup.

## Selection rules

- Git compares the merge base with the working tree. A rename is a removal and
  an addition. Untracked local harness caches and root Rune DMG artifacts are
  excluded; tracked changes are never filtered this way.
- For Dart, union reverse import/export/part closures from the old and new
  snapshots, including conditional imports. Select existing tests in both
  `lib/test/` and `test/`. Keep `integration_test/` callers separate. Generated
  bindings and localizations need not exist when planning.
- Cargo metadata supplies the owning package and transitive local dependents,
  including optional, build and development edges. An unambiguous, ungated test
  root under a crate's `tests/` selects its Cargo target by name. Multiple targets
  in one package use repeated `--test` flags. Helpers, removed targets and
  ambiguous roots select the entire package and its dependents, since fixtures
  can be shared across crates. A whole-package selection always wins over a
  target restriction. Manifest and workspace changes use full runs.
- Runtime edges live in [plan.dart](../tools/test_impact/lib/plan.dart). Examples:
  Hub messages widen Flutter and E2E to all; shaders also select Rust visualizer
  consumers; shared audio fixtures trigger both suites. The playback, library,
  visualizer and sync mappings are conservative heuristics, not measured coverage.
- Missing base, invalid graphs, unknown paths or selector edits fall back to full
  behavior tests. An unmapped application Dart file widens Flutter to all, even
  in a mixed change. Selections reaching 60% of Flutter files or 70% of workspace
  packages widen to the whole corresponding suite. Broad Flutter fan-out keeps
  the first batch and expands the rest to all other discovered test files.
  Explicit full runs and safety fallbacks run both Flutter directories directly.

## JSON plan (version 2)

- Each suite has `all: true` and a reason, or `all: false` and a `targets` map
  from names to explanations.
- Optional `rust.tests` maps restricted packages to Cargo integration target
  names. All other selected packages run in full.
- Optional `flutter.priority.changed` and `flutter.priority.direct` are disjoint
  first-batch lists, even when `flutter.all` is true. They only affect order.
- `e2eManual` and `otherManual` describe checks the runner will not execute.

## CI and maintenance

The shadow job in [the lint workflow](../.github/workflows/linter.yml) requires
locked dependency resolution, formatting, static analysis and selector tests to
pass. Only generating and uploading the `test-impact` artifact are advisory:
a failure in either step produces a warning. A valid full-suite fallback is
still uploaded with its reason. No other job consumes that plan.
Compare the artifact with failures from the existing jobs before using it to
skip tests. In particular, CI's Rust exclusions remain separate from the plan.

When adding a runtime dependency, add a selection regression under
`tools/test_impact/test/`. Verify from the package directory:

```sh
dart format --output=none --set-exit-if-changed bin lib test
dart analyze --fatal-infos
RUNE_VERIFY_DART_GRAPH=1 dart test
```
