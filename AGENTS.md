# Agent instructions

Follow the existing project conventions and keep changes scoped to the
requested work.

## Change discipline

- Inspect the current branch, working tree, and relevant files before editing.
  Preserve unrelated changes and existing symlink targets.
- Make the smallest coherent change that solves the requested problem.
- Reuse existing files and APIs before adding helpers or new abstractions.
- Keep new APIs private until a caller outside the library needs them.
- Add files for distinct responsibilities or independent reuse, not one-line
  re-exports or single-use helpers.
- Use language-native conventions. Sibling ports provide behavioral
  references; their tooling and test results do not establish support here.
- Add tests for critical behavior. Demonstrate that a regression test fails
  for the intended reason before relying on its passing result.
- Verify claims against the current source and commands actually run.
- Prefer `rg`, `ag`, and `fd` for discovery; use `jq` for JSON.

## Which policy applies

- Design, planning, and pull request review decisions: [REVIEW.md](REVIEW.md)
- Setup, validation, and tmux isolation:
  [CONTRIBUTING.md](.github/CONTRIBUTING.md).
- Prose, [examples](.github/WRITING.md#examples), comments, and commits:
  [WRITING.md](.github/WRITING.md).
- Support scripts: what may stay, their language, layout and checks:
  [SCRIPTS.md](.github/SCRIPTS.md). They are typed Python in
  `scripts/<name>/`, run with `uv run`; the format, lint, type and test
  commands are in [CONTRIBUTING.md](.github/CONTRIBUTING.md).

Each guide owns its subject. `CLAUDE.md` is a relative symlink to this file.

## Merging pull requests

Use a descriptive subject ending in the actual PR number: `Title (#PRNUM)`.
Follow it with `what:` and `why:` sections describing the change and its
reason. Never use the default `Merge pull request ... from ...` subject.

Pass the subject and body explicitly to the merge command. Read back the
resulting commit message before starting another merge.

## Haskell typing and error handling

Give callers precise algebraic data types and opaque `newtype` wrappers
(`SessionId`, `WindowId`, `PaneId`, `Dimension`, `WindowIndex`) backed by smart
constructors and parsers (`parseSessionId`, `mkDimension`) instead of raw
`Text` or `Int` parameters. Keep pure `Snapshot` queries and validation total:
return `Either` with a domain error (`IdError`, `QueryError`,
`CardinalityError`) rather than calling partial functions (`error`, `head`,
`fromJust`, `read`) or leaving incomplete pattern matches.

Keep external effects in `IO` behind scoped handles (`withOwnedServer`,
`withServer`, `withRuntime`, `withControl`) and surface operational failures
through `TmuxException` and `tryTmux` rather than discarding results. Check
public signature changes against `scripts/check_types/check_types.py` (both
positive and negative GHC compilation cases), and never add `OPTIONS_GHC -Wno-*`
pragmas or widen an ADT solely to silence `-Wall -Werror`. Python support
scripts under `scripts/` follow [SCRIPTS.md](.github/SCRIPTS.md) and must pass
`ty check --error-on-warning`.
