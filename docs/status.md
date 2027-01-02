# Implementation status

The API is experimental. Start from the public operations and the tested
configuration below.

| Component | Available to consumers |
| --- | --- |
| Entity ID parsing/rendering | Yes, through `LibTmux.Id` |
| Checked dimensions and indices | Yes, through `LibTmux.Value` (including checked `Int` interop) |
| Pure `TMUX` / `TMUX_PANE` env hints | `parseTmuxEnv`, `parseTmuxPaneEnv` in `LibTmux.Environment` |
| Release parsing, ordering and floor admission | Yes, through `LibTmux.Version` |
| Unified operational and pure errors | `TmuxException` (nests `ControlError`, `ProgramError`, `CapabilityError`) and `LibTmux.Error.DomainError` |
| Server, captures and generation-bound refs | `LibTmux.Server`, `LibTmux.Snapshot`, contextual helpers (`linkSlot`, `activePane`, `createdSlot`) |
| Bounded scope cleanup and correlated recovery | Implemented; keep exception context when catching failures |
| Validated offline fixtures | Implemented through `LibTmux.Snapshot.Fixture` |
| Shared Runtime ownership | `withRuntime`, `withServerIn`; up to 3 concurrent complete captures in 128 MiB `Budget` |
| Typed predicates, relations and selective fetch | `LibTmux.Query`: indexed window-link and session-client relations, `limit 0` zero-IO, selective `serverInfo`/`sessions` |
| Session/window rename and pane title | Implemented through `LibTmux.Server`; see [mutations](mutations.md) |
| Detached session/window/pane creation and removal | `LibTmux.Server` and `LibTmux.Creation`; see [creation](creation.md) |
| Pane input, bounded capture and text waits | `sendKeys`, `capturePane`, `waitForText` with separate RPC timeout and total deadline |
| Scoped terminal programs | Initial Linux slice through `LibTmux.Program` (tmux 3.8+); see [programs](programs.md) |
| Contextual links, selection, layouts, relocation, swap | `WindowSlot`, `movePane`, `joinPane`, `breakPane`, `swapPane`, `swapWindow` |
| Named global and session environment entries | `getEnvironment`, `setEnvironment`, `markEnvironmentRemoved`, `unsetEnvironment` |
| Named binary buffers and paste | `loadBuffer`, `readBuffer`, `listBuffers`, `deleteBuffer` (tmux 3.4+), `pasteBuffer` |
| Absolute, relative and zoom-toggle resizing | `resizePane`, `resizePaneRelative`, `togglePaneZoom`, `resizeWindow`; see [resizing](resizing.md) |
| Built-in options, hooks and option arrays | Typed `OptionKey` tokens, dynamic lookup, `readOption`/`setOption`, array ops, `readHook`/`setHook` |
| Bounded raw command escape hatch | `runCommand`, `runCommandWith` in `LibTmux.Server` |
| Start and retire a private daemon | `withOwnedServer` (Linux x86_64 and aarch64); `killServer` |
| Wait for death, removal, focus or predicate | `waitForPaneState`, `waitForPane` in `LibTmux.Server` |
| Bounded control notifications | `withControl`, typed `ControlEvent` (tmux 3.3a–3.8) with lossless fallbacks |
| Agent discovery and pane inspection | `libtmux-mcp` adapter; see [MCP setup](agents.md) |
| Preview and apply tmuxp YAML | Separate `libtmux-haskell-workspace` package; see [workspaces](workspaces.md) |

The [capture program](../examples/capture-graph/Main.hs) exercises the public
interface. The repository's [decisions](decisions/README.md) and
[contract notes](https://github.com/libtmux/libtmux-haskell/tree/master/docs/contracts)
record the settled designs and wire invariants.

## Package policy

The core favors GHC boot libraries and ordinary `IO` (only `async` outside boot
libraries). See the
[package policy](../.github/CONTRIBUTING.md#package-and-dependency-policy).

## Tested configurations

- CI runs on Linux x86_64 with GHC 9.14.2 (`-N1` and `-N2`) and checks full
  workspace compilation plus `specs` and `unit` on GHC 9.12.2 (`base >=4.21`).
  Linux aarch64 is supported by `cbits/guardian.c` and verified locally; CI
  runs `ubuntu-24.04` x86_64 only. Windows (ConPTY) and macOS are unsupported.
- CI tests tmux 3.3a (minimum) and 3.8 (newest tested). Releases newer than
  3.8 are admitted using the latest catalogued table, not yet run in CI.
- Exercises owned fixtures, scalar framing, socket pins, public capture and
  mutations, scope recovery, concurrent captures, and process ownership.

See the [workflow](../.github/workflows/ci.yml) and
[test guide](../.github/TESTING.md).

[Performance](performance.md) reports 25-sample captures, a 50-operation
sequential burst, and [ADR 0002](decisions/0002-transport-evaluation.md).
