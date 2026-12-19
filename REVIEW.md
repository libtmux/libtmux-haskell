# Code and architecture review

Posture: `experimental` (pre-1.0 Haskell library for `tmux`; align observable
semantics, capability claims, error categories, and target resolution with the
libtmux ports documented at [libtmux.org](https://libtmux.org) while expressing
APIs in native GHC2024 types and `IO` scopes).

[Posture](https://github.com/libtmux/.github/blob/HEAD/CONTRIBUTING.md#posture)
defines `experimental`, `stable` and `private`.

Review the complete change against `<base>`, including untracked files. Report
all findings in one pass without editing files. Keep total Markdown links in
this file at `64` or fewer and do not add symbolic links. See
[WRITING.md](.github/WRITING.md) and
[AI_POLICY.md](https://github.com/libtmux/.github/blob/HEAD/AI_POLICY.md).

## 1. Layer ownership

| Layer | Paths | Owns | Must not own |
| --- | --- | --- | --- |
| Detached snapshots and values | `src/LibTmux.hs`, `src/LibTmux/Snapshot.hs`, `src/LibTmux/Snapshot/Fixture.hs`, `src/LibTmux/{Id,Value,Version,Capabilities,Options,Environment,Error}.hs`, `internal/LibTmux/Internal/{Graph,Topology,Record,Field,TmuxText,OptionTable}.hs` | Immutable `Snapshot` graphs, opaque entity IDs (`SessionId`, `WindowId`, `PaneId`), checked scalars, release floor admission, option and hook metadata, `DomainError` adapter | Subprocess execution, live socket handles, or workspace YAML parsing |
| Typed queries | `src/LibTmux/Query.hs`, `src/LibTmux/Query/Fields.hs`, `internal/LibTmux/Internal/Query.hs` | Typed predicates (`Expr`, `Query`), indexed relational traversal, ordering, cardinality checks (`exactlyOne`), `FetchPlan` selective acquisition | Direct `tmux` process spawning outside `Q.fetch` delegation to `LibTmux.Server` |
| Server scopes, mutations, and control mode | `src/LibTmux/{Server,Creation,Pane,Program,Control,Recovery}.hs`, `internal/LibTmux/Internal/Server/{Core,Settings,PaneOps,Wait}.hs`, `internal/LibTmux/Internal/Process/{Backend,Native,Guardian}.hs`, `internal/LibTmux/Internal/{Capabilities,Capture,Entropy,Process,Runtime,Scope,OwnedServer,SocketPin,Command,Mutation,Creation,Relocation,Buffer,Program,Control,ControlEvent,ControlFrames,Frame,Budget,Scheduler,Version,VersionProbe}.hs`, `cbits/{process,guardian,guardian-client,owned-socket}.c` | Scoped daemon and client handles (`withOwnedServer`, `withServer`, `withRuntime`, `withControl`), wire framing, octal escape decoding, `%begin`/`%end`/`%error` pairing, pidfd child ownership (x86_64/aarch64), bounded deadlines, and interrupted-operation recovery | Workspace file schemas (`tmuxp` YAML) or caller-specific CLI presentation |
| Workspace loader | `workspace/src/LibTmux/Workspace.hs`, `workspace/src/LibTmux/Workspace/{Yaml,Plan,Apply}.hs` | Decoding `tmuxp` workspace YAML/JSON into typed plans and applying them through the `libtmux-haskell` public API | Importing `LibTmux.Internal.*` or spawning raw `tmux` subprocesses |
| Test fixtures and support scripts | `test/`, `test-support/`, `scripts/` | Isolated `withSandbox` daemons, pidfd retirement guards (`guardRetained`), QuickCheck/Hspec/Tasty suites, and typed Python verification helpers | Leaking sockets, touching the default `tmux` server, or shipping comparison oracles |

### Changing the map

Do not `BLOCK` against `<base>:REVIEW.md`'s prior owner row when a pull request
migrates an invariant cleanly to a single owner, updates callers, tests, and
`REVIEW.md` in the same diff, and states the old and new owner in the pull
request description. Before blocking on placement, state the strongest case
that the change is a valid boundary adapter or ownership transfer and explain
why that case fails.

### Rejected here

- **Pythonic class hierarchies, untyped string maps, or stale Python typing
  rules**: Express the contracts the ports share, documented at
  [libtmux.org](https://libtmux.org), with Haskell ADTs, opaque `newtype`
  identifiers, detached `Snapshot` values, and `Either` / `TmuxException` error
  paths. Keep `## Python typing` instructions out of library guides.
- **Partial functions, unchecked pattern matches, or suppressed warnings in
  library code**: Block `error`, `head`, `fromJust`, `read`, discarded fallible
  results, and `OPTIONS_GHC -Wno-*` workarounds in `src/`, `internal/`, and
  `workspace/src/`.
- **Fixed `threadDelay` / `sleep` synchronization or default-socket access**:
  Isolate live `tmux` runs with private sockets (`tmux -L <socket> -f /dev/null`
  or `withOwnedServer` / `withSandbox`), wait on format queries, control
  frames, or pidfds instead of sleeping, and verify child reaping on teardown
  and cancellation.
- **Unverified capability claims**: `README.md`, Haddock comments,
  [docs/status.md](docs/status.md), and [capabilities.json](capabilities.json)
  must claim only features implemented and exercised by tests in this
  repository.
- **Lower-layer format leaks**: Core modules in `src/` and `internal/` must not
  parse workspace YAML/JSON, inspect test-runner environment flags, or carry
  test-only fields on public types.

## 2. Interoperability and runtime checks

1. **Rule, owner, and siblings**: Derive the invariant from `<base>` before
   trusting the diff's framing. Trace to the first module where the rule breaks
   and check sibling operations (`createSession` / `createWindow` /
   `splitPane`, `renameSession` / `renameWindow` / `setPaneTitle`,
   `withOwnedServer` / `withServer` / `withRuntime`, single and batch queries).
2. **Control-mode and subprocess lifecycle**: Check split-frame reads, lossless
   byte and octal decoding, `%begin`/`%end`/`%error` pairing, concurrent pipe
   draining, pidfd process cleanup, and partial multi-step failure state (what
   `tmux` state already changed if step `N` fails and what `LibTmux.Recovery`
   or the error value reports to callers).
3. **Clean-room specification discipline**: Derive wire and control-mode
   parsers from `tmux(1)` documentation, black-box `tmux -C` runs, and
   permissive (`MIT`, `ISC`, `BSD`, `Apache-2.0`) workspace specifications.

## 3. Regression baseline and decision

- **Baseline selection (for bug fixes and behavioral changes)**: Reproduce the
  failure on `<base>` before the fix. When a follow-up commit fixes a defect
  introduced earlier in the same open pull request that did not exist on
  `<base>`, cite `<pre_fix_head>` and prove the regression test fails there.
- **Test bite and real owners**: Exercise the real owning module rather than
  mocking it. Confirm that reverting non-test production changes in `src/`,
  `internal/`, `cbits/`, and `workspace/src/` while keeping the new test makes
  that test fail for the expected reason.
- **Decision**: Emit `BLOCK` or `NO FINDINGS` (plus optional non-blocking
  `NOTE` items). Every `BLOCK` must cite the file and invariant or failing
  input, and state a concrete test, command, or code observation that would
  prove the finding wrong.

## 4. Verdict

These rules decide which findings block.

- **Base run**: A finding that code misbehaves shows its check run on `<base>`
  and on the change, with one line of output from each.
- **Existing and separate**: Behavior `<base>` already has does not block.
  Report it as a `NOTE`, unless the change adds a promise the behavior breaks;
  then the broken promise is the finding.
- **Unverified**: A gate nobody ran is unverified. Name the command that would
  run it. It holds the merge until someone runs it, and it does not make the
  verdict `BLOCK`.
- **Behavior defects**: A behavior defect blocks when a caller can reach it in
  a supported environment, or when it breaks a promise in the pull request
  description, a docstring, help text or the changelog. Otherwise it is a
  `NOTE`.
- **Checks and claims**: A weakened check, a rule written in a second place and
  a behavior claimed as tested with no test that bites block whether or not a
  caller reaches them.
