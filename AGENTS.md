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

## Project guides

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

## Python typing

Give callers the most precise signature that covers supported behavior. Use
`object` for a parameter only when every value is valid or when the function
accepts unknown input for validation. Narrow unknown values before using them.
Reserve `Any` for an inherently dynamic interface where Python cannot express
the input contract. Explain the reason there and keep unchecked values out of
the rest of the API.

Before weakening a type, inspect real callers and try a precise alternative.
A union can describe known alternatives, a protocol can name the operations a
caller must provide, and a type parameter can preserve the relationship between
an input and its result. Try both a supported call and a plausible misuse with
ty. Check what downstream callers infer, whether the error is understandable,
and whether existing valid calls still work. Never widen a type, cast a value,
or suppress a diagnostic solely to make the checker pass.
