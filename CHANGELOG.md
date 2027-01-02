# Changelog

## Unreleased

### Added

- List the shared `program-argv`, `program-owned` and `pane-exit-event` claims
  in `capabilities.json` and `capabilityManifest`. Each starts at tmux 3.8,
  names `CapabilityUnavailable` (raised below 3.8), and states the Linux 6.9,
  procfs and Bash host requirements with `ProgramHostUnsupported` and
  `ProgramBootstrapUnavailable` in its summary. ([#41], [#132])
- Add the minimal `examples/run-program` example showing a `Cap.supports` gate
  and single `runProgram` call, displayed at the start of `docs/programs.md`.
  ([#132])
- Add `docs/capabilities-haskell.json` (`libtmux-haskell.capabilities/1`,
  checked byte for byte against `haskellCapabilityManifest`), document the
  capability registry in a table in `docs/capabilities.md`, add an entry-point
  table and manifest link to `docs/agents.md`, streamline `README.md`, extract
  `decideWaitDeadline`, add mocked `transport_probe.py` tests, wrap non-URL
  `>80`-col prose, and advance pinned tags to `1af4c01`. ([#109])
- Parse optional reserved tokens in `%extended-output` and add
  `SubscriptionChanged`, `ServerMessage`, and `ConfigError` variants to
  `ControlEvent`. ([#106], [#107])
- Check in `scripts/capture_benchmark/transport_probe.py` (using `bounded.popen`
  and `bounded.run`) and `bench/results/transport-2026-12-19.json`, update ADR
  0002 to cite them, advance pinned `cabal.project.vcs` and doc tags to
  `b41d5f2`, add `examples/modern-workflows`, switch `README.md`,
  `examples/existing-server`, and `examples/quick-start` to `C.shellCommand`,
  and fill gaps in `docs/agents.md`, `docs/api.md`, `docs/README.md`,
  `CONTRIBUTING.md`, and `REVIEW.md`. ([#106], [#107])
- Reorder `README.md` with a Quick start section covering existing-server
  capture, private-server send-keys/wait/capture, and typed queries.
  ([#104], [#105])
- Add ADRs `0003`–`0006` under `docs/decisions/` and refresh `docs/status.md`
  and `REVIEW.md`. ([#104], [#105])
- Add compile-time API contract checks for `ControlEvent`, selective `Q.fetch`,
  `runCommand`, buffers, and `liftDomain` rejection of arbitrary errors.
  ([#104], [#105])
- Lower `cabal-version` to `3.12` and widen `base` (`>=4.21 && <4.23`) plus
  boot-library bounds across the library, workspace package, and examples to
  support GHC 9.12–9.14 without CPP or warning suppressions. ([#102], [#103])
- Expand `bench/Capture.hs` and `scripts/capture_benchmark/` to default to 25
  samples per topology with p95 reporting and a 50-operation sequential
  `setPaneTitle` burst workload. ([#100], [#101])
- Record the December 2026 aarch64 benchmark receipt and document the
  `pidfd_spawn` vs `tmux -C` transport evaluation in
  `docs/decisions/0002-transport-evaluation.md`. ([#100], [#101])
- Pre-index window links by window and attached clients by session on
  `EntityGraph` and `Snapshot` (`linksForWindow`, `clientsForSession`) for
  O(log n + k) traversal in `window.windowLinks` and `session.clients` queries.
  ([#98], [#99])
- Add selective `ServerInfo` and `Sessions` capture profiles in `Q.fetch` and
  short-circuit `limit 0` queries without tmux IO after validation and
  handle-liveness checks. ([#98], [#99])
- Size per-capture construction reservations to 28 MiB (`captureReserveBytes`)
  so three concurrent ordinary captures fit in a shared `Runtime` while a
  fourth is rejected synchronously at admission. ([#98], [#99])
- Add contextual and UTF-8 helpers in `LibTmux.Snapshot` (`linkSlot`,
  `occurrenceSlot`, `lookupWindowLink`, `activeWindowLink`, `activePane`,
  `activePaneInSession`), `LibTmux.Creation` (`createdSlot`, `posixFromText`,
  `posixPathFromText`, `shellCommand`, `directCommand`), and `LibTmux.Server`
  (`serverConfigFromText`, `serverConfigFromEnv`, `splitOccurrence`,
  `selectOccurrence`, `selectLink`). ([#96], [#97])
- Separate per-RPC caps (`waitRpcTimeout`, `stateRpcTimeout`, up to 10 s via
  `WaitRpcTimeout`) from whole wait deadlines (up to 300 s) in
  `PaneWaitOptions` and `PaneStateWaitOptions`, and add predicate-based
  `waitForPane`. ([#96], [#97])
- Add checked `Int` interop helpers (`mkDimensionInt`, `mkWindowIndexInt`,
  `mkPaneIndexInt`, `dimensionInt`, `windowIndexInt`, `paneIndexInt`) in
  `LibTmux.Value`. ([#96], [#97])
- Parse `TMUX` and `TMUX_PANE` hints purely with `parseTmuxEnv` and
  `parseTmuxPaneEnv` in `LibTmux.Environment`, adding `TmuxEnvFailure` to
  `DomainError`. ([#94], [#95])
- Add `resizePaneRelative`, `togglePaneZoom`, `swapPane`, `swapWindow`,
  `listBuffers`, `deleteBuffer`, and built-in array option operations
  (`readOptionArray`, `setOptionArrayIndex`, `appendOptionArray`,
  `unsetOptionArrayIndex`, plus `*With` variants). ([#94], [#95])
- Add bounded, handle-liveness-checked raw command execution with `runCommand`,
  `runCommandWith`, `RawCommandOptions`, `RawCommandTimeout` and
  `RawCommandTooLarge`. ([#94], [#95])
- Use typed `OptionKey` tokens (`optBufferLimit`, `optMouse`, `optStatusLeft`,
  `optRemainOnExit`, `userOption`, and peers) with `readTypedOption`,
  `setTypedOption` and `unsetTypedOption` for compile-time scope and value
  checks alongside the dynamic option API. ([#92], [#93])
- Import `LibTmux.Error` for the unified operational exception hierarchy and
  the pure `DomainError` adapter (`ToDomainError`, `liftDomain`). Existing
  narrow `Either` signatures remain unchanged. ([#90], [#91])
- Run `withOwnedServer` on Linux `aarch64` as well as `x86_64`. Other
  architectures keep the early `HostUnsupported [GuardianHelper]` refusal.
  ([#88], [#89])
- Start an empty private daemon with `withOwnedServer`. Scope exit waits for
  its descendants and retires its directory. Use `killServer` for explicit
  retirement of the admitted daemon, including through a borrowed handle with
  a verified process descriptor. Both paths require Linux peer pidfds.
  ([#34], [#28])
- Create sessions with `createSession`, windows with `createWindow`, and panes
  with `splitPane`. Keep the returned references for later commands. Creation
  recovery preserves identities reported before a deadline, cancellation or
  failed hook. ([#19], [#33], [#26])
- Remove an exact pane, window or session with `killPane`, `killWindow` or
  `killSession`. Removing a physical window removes all its links. ([#28])
- Link, unlink and select exact session/index slots. Select a pane through
  its slot and apply a named layout to the physical window. ([#12])
- Use `lookupPaneOccurrence`, `movePane`, `joinPane` and `breakPane` to
  relocate a running pane through exact session links. Capture its placement
  again after the move. Relocation recovery retains the native receipt when
  available. ([#57])
- Use `sendKeys` for literal text or validated named keys on an explicit
  `PaneRef`. Read visible or historical rows with `capturePane`, including
  blank rows and optional ANSI styling. ([#24], [#25])
- Use `waitForText` for text already present or newly observed since a
  baseline. Timeout and pane exit retain the last complete capture when
  available. ([#47])
- Use `waitForPaneState` to wait for pane removal, retained death or focus
  through a selected session/window slot. A match includes the snapshot that
  confirms it. Timeout, control overflow and daemon loss have distinct outcomes.
- Observe native changes through `withControl` and a bounded STM queue. The
  stream reports overflow, daemon exit and malformed framing, and keeps a
  cleanup owner if retirement cannot finish. ([#48])
- Run an application with literal argv using `withProgram` or `runProgram`.
  Observe its rendered output and leader exit, send input, and recover
  incomplete cleanup. Program operations require tmux 3.8, Linux 6.9
  process-group pidfds and the Bash features described in the guide. ([#41])
- Check the connected release with `serverCapabilities`. `capabilityRegistry`
  lists the Haskell gates for Program, control and raw paste. Older daemons
  that refuse the client's protocol raise `IncompatibleTmuxClientProtocol`.
  ([#15], [#48])
- Read and change individual global and session environment entries, preserving
  empty values, removal markers and absence. Load, read and paste
  named buffers as bytes up to 64 KiB. ([#12])
- Look up built-in options and hooks by daemon release. Read or change a
  scalar option at an explicit store, or set numeric entries of a built-in
  hook and inspect its native listing. ([#29], [#30], [#31], [#32])
- Resize panes and windows to an absolute width, height or both. The library
  refuses axes above 10000 cells before dispatch. Capture the resulting
  geometry to observe tmux's layout constraints. ([#27])
- Capture session groups, unzoomed layouts, zoom state, contextual link
  flags, base-screen cursors, pane modes and client tty sizes. ([#12])
- Preview tmuxp YAML with `LibTmux.Workspace` and apply it explicitly to a
  new session. The companion package keeps the session or its creation
  owner when apply is interrupted. ([#3])

### Changed

- Parse tmux 3.3a through 3.8 control notifications into typed `ControlEvent`
  constructors with octal-unescaped `PaneOutput` and `ExtendedPaneOutput`
  payloads, replacing `ControlNotification` with lossless
  `UnknownNotification`. ([#92], [#93])
- Allow `settingCatalogue` to use the latest catalogued table on tmux releases
  newer than 3.8 instead of refusing them with `UnqualifiedOptionVersion`.
  Move the tmux 3.7 `break-pane` receipt quirk check into
  `LibTmux.Capabilities.breakPaneDefaultNameQuirk`. ([#92], [#93])
- Catch `ControlError`, `ProgramError` and `CapabilityError` through
  `tryTmux` as `ControlFailed`, `ProgramFailed` and `CapabilityFailed`.
  Narrow exception handlers, `ExceptionWithContext`, recovery annotations and
  async/callback propagation remain intact. ([#90], [#91])
- Type warnings in the Python release and Haddock scripts now fail CI.
  ([#71](https://github.com/libtmux/libtmux-haskell/pull/71))
- The Python release and Haddock scripts require ruff 0.17.8 or newer.
- Import `LibTmux.Query.Fields` for row-prefixed tokens such as `paneActive`
  and `sessionWindowLinks`. It replaces the eight row-specific field modules
  and preserves field types, relationships and requirement names. ([#12])
- Import `LibTmux.Recovery` to inspect and resume retained operations. Catch
  contextual library failures with `tryTmux`. Match configuration, target,
  operand and observation failures by constructor. `OperationFailed`
  retains the underlying synchronous exception. ([#12])
- Provide the metadata fields when building `Session`, `Window`, `WindowLink`,
  `Pane`, `Client` or `Fixture.AttachedClient` values offline. Client tty
  height is optional. ([#12])
- Expect `CreatedEntities` in derived `Show` output for `CreatedSession`,
  `CreatedWindow` and `CreatedPane`. Their references identify the actual
  new entities and their parents. ([#19], [#33], [#26])
- Admit tmux 3.3a and later releases, including patch letters. `parseVersion`
  also recognizes `next-X.Y`, `X.Y-rc` and numbered release candidates.
  Use `renderVersion` for user-facing text. ([#15])
- Find session, window and pane operations by task in their API reference
  directories, including resizing, named paste and session settings.
  ([#52], [#55])

### Fixed

- `terminateProgram`, `waitProgram` and `waitProgramFor` raise
  `ProgramObservationLost` without waiting `commandTimeout` when another
  client removed or respawned the Program's pane before its exit was read,
  whether the program was still running or had exited. Later calls on the same
  `Program` raise the same loss. For a running program `terminateProgram`
  raised `ProgramCleanupIncomplete` after `commandTimeout`. For an exited one
  these calls raised `OperationFailed`, then waited `commandTimeout` for
  `ProgramCleanupIncomplete` or `MutationTimedOut`. Match
  `ProgramObservationLost` where a handler matched one of those (alpha
  breaking change). ([#132])
- Closing a `Program` after a verified external `respawn-pane -k` or
  `respawn-pane -k -E` stops the library's waiters, removes private files and
  descriptors, leaves the replacement pane running and returns cleanly with no
  `ProgramRecovery`. It previously raised `MutationAppliedWithErrors` with an
  unretriable `ProgramRecovery` (alpha breaking change). ([#132])
- A live or same-command respawn during a slow silent `after-display-message`
  hook on `readProgramScreen`, or a respawn causing `ESRCH` from `openGroup`
  during startup, raises sticky `ProgramObservationLost` with no
  `ProgramRecovery` instead of `MutationAppliedWithErrors` or `OperationFailed`
  (`No such process`). ([#132])
- Document that on tmux 3.5 to 3.7c, stopping a client (including `capture`
  hitting `ServerConfig.captureTimeout`, default 2 s) while a user hook's
  `run-shell` prints or exits non-zero ends the server (fixed in tmux 3.8).
  ([#132])
- `waitProgram`, `runProgram` and `terminateProgram` return the exit of a
  program whose child keeps writing to the terminal. They waited for the child,
  and `terminateProgram` raised `ProgramCleanupIncomplete`. They still wait for
  a `pipe-pane` command that is behind, for at most 30 seconds. ([#132])
- Cleanup that has begun finishes when an exception or a `timeout` reaches
  `withProgram`, `runProgram` or `resumeProgramCleanup`. It stopped there and
  could leave the pane, the program, descriptors and threads. ([#132])
- `readProgramScreen` and `runProgram` work on a server with
  `pane-border-status` or `pane-scrollbars`. They raised
  `MutationAppliedWithErrors`, because the pane is smaller than `columns` by
  `rows`. ([#132])
- A cancelled start, `readProgramScreen`, `sendProgramInput` or `waitProgram`
  gives its tmux request up, also when more exceptions follow. Later calls on
  the same `Program` raised `OperationFailed ResourceLimit` or
  `MutationTimedOut`, and closing could leave a `ProgramRecovery` that no
  `resumeProgramCleanup` cleared, with the session and a directory in `/tmp`.
  ([#132])
- Closing a `Program` removes its own pane by ID, also when the session holds
  other panes or another client has moved the pane. Other panes stay, and they
  keep the session. Closing raised with a `ProgramRecovery` and left the
  program's pane in tmux. ([#132])
- Cleanup removes a Program's private directory in `/tmp` when the bootstrap
  opens its gate after cleanup removed the pipe. It left the directory behind
  and failed with `Directory not empty`. ([#132])
- A refused `readProgramScreen` or `sendProgramInput` no longer blocks the
  next ones: a read works again once a resized window has its size back. The
  first refusal made every later read and input on the `Program` raise
  `OperationFailed ResourceLimit`. ([#132])
- `readProgramScreen` returns the screen of a running program that closed its
  terminal. It raised `MutationAppliedWithErrors`, because tmux 3.8 reports no
  process ID for such a pane. ([#132])
- `historyTruncated` is `True` when earlier rows can be missing: once rows have
  left the retained history, after the history was cleared or rewrapped by a
  new width, on the alternate screen, on a server whose global `history-limit`
  is 0, and while a child still writes after the program's exit. It was mostly
  `False` after such a loss. ([#132])
- `withProgram` and `runProgram` start beside the panes and windows that a hook
  or another client brings into the new session, for example an
  `after-new-session` hook that splits a layout. Every such start was refused,
  and the session stayed behind. ([#132])
- `withProgram` and `runProgram` no longer refuse a start because the host is
  busy or other control-mode clients are notified at the same time. Overlapping
  starts raised `InvalidCommandReply`, and a start that took longer than one
  second raised `ProgramObservationLost`. Operations that create, move or
  capture entities read their replies past such notifications too. ([#132])
- A start that a failing hook refuses leaves no `ProgramRecovery` behind when
  its pane ended by itself. ([#132])
- A start or a `readProgramScreen` that fails by a hook raises
  `MutationAppliedWithErrors` with the hook's message, also when a later hook of
  the same event works. It then raised `OperationFailed InvalidCommandReply`.
  ([#132])
- A `Program` whose environment names a locale that is not installed starts.
  It raised `ProgramBootstrapUnavailable`. ([#132])
- `terminateProgram` directly after the start returns `ProgramSignalled`. When
  the signal came before the program ran, it returned
  `ProgramStartFailed (StartFailure Bootstrap 0)`. ([#132])
- Align `breakPaneDefaultNameQuirk` wording across `Capabilities`,
  `docs/capabilities-haskell.json`, and `docs/capabilities.md` with
  `Command.hs`, check `knownEnd` before `evalPredicate` in `waitForPane`'s
  `observe` loop, wrap long prose lines in `docs/`, and advance pinned tags
  to `bc44a71`. ([#110])
- Restore the `### Fixed` / `### Removed` split in `CHANGELOG.md`, sync
  `docs/control.md` with the 26 `ControlEvent` constructors, evaluate the
  fresh snapshot before timing out when `waitForPane` hits its deadline,
  record probe provenance and raw samples in `transport-2026-12-19.json`,
  use `Creation.shellCommand` across docs and examples, and advance pinned
  tags to `82aa176`. ([#108])
- Extract `LibTmux.Internal.Version.mkRelease` and replace the remaining
  partial `error` calls in `LibTmux.Internal.Capabilities` and
  `LibTmux.Options`. ([#106], [#107])
- Check handle liveness and target generation (`ServerClosed` / `InvalidTarget`)
  before setting validation in `LibTmux.Server`, and retain the latest captured
  snapshot when `waitForPane` (shared by `waitForPaneState`) expires right after
  a capture. ([#106], [#107])
- Preserve the capture deadline result and original read receipt when the
  runtime deadline arrives before the capture timer. ([#12])
- Decode an overlapping command's complete reply when tmux 3.3a appends a
  client-detached notification after its exit record. ([#48])
- Refuse insertion after index 2147483647 before dispatch, where tmux 3.3a
  can terminate the daemon. ([#33])
- Refuse invalid creation contexts and oversized command operands before
  dispatch. ([#19])
- Refuse `withOwnedServer` before any startup step on a build for an
  unsupported architecture (prior to `aarch64` support in [#89]).
  `OperationFailed` names the missing guardian helper instead of a later
  unsupported-operation error. ([#84])
- Report the client's exit status and up to 512 bytes of its diagnostic
  when `withServer`, `withServerIn` or `withOwnedServer` selects an
  executable that does not answer the version check, such as a
  version-manager shim. ([#84])
- Load the library component in `cabal repl` on glibc 2.34 or newer. The
  package no longer links `libdl` separately. ([#84])
- Keep borrowed-server PID verification hook-free through `run-shell -C` and
  align admission recovery with `CaptureRecovery`, so `withServer` and
  `withServerIn` succeed when `after-display-message` prints output.
  ([#86], [#87])

### Removed

- Remove unused `UnqualifiedOptionVersion` constructor from `OptionError`
  (alpha breaking change). ([#106], [#107])

## 0.0.1.0

- Capture detached tmux observations and navigate them after closing the
  Server scope. Typed references preserve generation and link context. ([#4])
- Share a `Runtime` across independent Server scopes and retain incomplete
  cleanup after failure or cancellation. Build validated offline snapshots
  with `LibTmux.Snapshot.Fixture`. ([#4])
- Filter and order observations with typed queries. Use `exactlyOne` and
  `atMostOne` when the operation needs a unique target. ([#6])
- Rename sessions and windows and set pane titles through `LibTmux.Server`,
  with generation checks, deadlines and correlated recovery. ([#10])
- Follow Cabal examples for capture, queries and a shared Runtime. ([#9])

[#3]: https://github.com/libtmux/libtmux-haskell/issues/3
[#4]: https://github.com/libtmux/libtmux-haskell/pull/4
[#6]: https://github.com/libtmux/libtmux-haskell/pull/6
[#9]: https://github.com/libtmux/libtmux-haskell/pull/9
[#10]: https://github.com/libtmux/libtmux-haskell/pull/10
[#12]: https://github.com/libtmux/libtmux-haskell/issues/12
[#15]: https://github.com/libtmux/libtmux-haskell/issues/15
[#19]: https://github.com/libtmux/libtmux-haskell/pull/19
[#24]: https://github.com/libtmux/libtmux-haskell/issues/24
[#25]: https://github.com/libtmux/libtmux-haskell/issues/25
[#26]: https://github.com/libtmux/libtmux-haskell/issues/26
[#27]: https://github.com/libtmux/libtmux-haskell/issues/27
[#28]: https://github.com/libtmux/libtmux-haskell/issues/28
[#29]: https://github.com/libtmux/libtmux-haskell/issues/29
[#30]: https://github.com/libtmux/libtmux-haskell/issues/30
[#31]: https://github.com/libtmux/libtmux-haskell/issues/31
[#32]: https://github.com/libtmux/libtmux-haskell/issues/32
[#33]: https://github.com/libtmux/libtmux-haskell/issues/33
[#34]: https://github.com/libtmux/libtmux-haskell/issues/34
[#41]: https://github.com/libtmux/libtmux-haskell/issues/41
[#47]: https://github.com/libtmux/libtmux-haskell/issues/47
[#48]: https://github.com/libtmux/libtmux-haskell/issues/48
[#52]: https://github.com/libtmux/libtmux-haskell/issues/52
[#55]: https://github.com/libtmux/libtmux-haskell/issues/55
[#57]: https://github.com/libtmux/libtmux-haskell/pull/57
[#84]: https://github.com/libtmux/libtmux-haskell/pull/84
[#86]: https://github.com/libtmux/libtmux-haskell/issues/86
[#87]: https://github.com/libtmux/libtmux-haskell/pull/87
[#88]: https://github.com/libtmux/libtmux-haskell/issues/88
[#89]: https://github.com/libtmux/libtmux-haskell/pull/89
[#90]: https://github.com/libtmux/libtmux-haskell/issues/90
[#91]: https://github.com/libtmux/libtmux-haskell/pull/91
[#92]: https://github.com/libtmux/libtmux-haskell/issues/92
[#93]: https://github.com/libtmux/libtmux-haskell/pull/93
[#94]: https://github.com/libtmux/libtmux-haskell/issues/94
[#95]: https://github.com/libtmux/libtmux-haskell/pull/95
[#96]: https://github.com/libtmux/libtmux-haskell/issues/96
[#97]: https://github.com/libtmux/libtmux-haskell/pull/97
[#98]: https://github.com/libtmux/libtmux-haskell/issues/98
[#99]: https://github.com/libtmux/libtmux-haskell/pull/99
[#100]: https://github.com/libtmux/libtmux-haskell/issues/100
[#101]: https://github.com/libtmux/libtmux-haskell/pull/101
[#102]: https://github.com/libtmux/libtmux-haskell/issues/102
[#103]: https://github.com/libtmux/libtmux-haskell/pull/103
[#104]: https://github.com/libtmux/libtmux-haskell/issues/104
[#105]: https://github.com/libtmux/libtmux-haskell/pull/105
[#106]: https://github.com/libtmux/libtmux-haskell/issues/106
[#107]: https://github.com/libtmux/libtmux-haskell/pull/107
[#108]: https://github.com/libtmux/libtmux-haskell/pull/108
[#109]: https://github.com/libtmux/libtmux-haskell/pull/109
[#110]: https://github.com/libtmux/libtmux-haskell/pull/110
[#132]: https://github.com/libtmux/libtmux-haskell/pull/132
