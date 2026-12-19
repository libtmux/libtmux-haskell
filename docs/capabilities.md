# Check the connected daemon

[`serverCapabilities`](../src/LibTmux/Server.hs) reports the release read
through the opened Server's pinned socket. Use
[`supports`](../src/LibTmux/Capabilities.hs) before starting a Program;
[`requireCapability`](../src/LibTmux/Capabilities.hs) returns the unavailable
operation and daemon release. The [Program example](programs.md) uses this
query before effects. Every operation reads its floor from the same
[`capabilityRegistry`](../src/LibTmux/Capabilities.hs).

The client executable's release never enables a feature on an older daemon.
An incompatible older wire protocol raises
[`IncompatibleTmuxClientProtocol`](../src/LibTmux/Server.hs) through
[`tryTmux`](../src/LibTmux/Server.hs). It supplies no inferred daemon release.
This diagnostic can occur when `withServer` adopts a daemon through a different
client release.

The root [manifest](../capabilities.json) uses `libtmux-capabilities/1`.
It records this port and its admission floor, and projects only shared claim
IDs defined by the pinned [capability claims contract](https://github.com/libtmux/central/blob/a774f3b3a74db3dfbe19405bde3294efba37fce7/docs/decisions/0003-capability-claims.md).
The Haskell runtime capability IDs are outside that vocabulary, so its shared
claim arrays are empty. Query the Haskell registry for those operations.

[Control notifications](control.md) use the attach flags introduced in
[tmux 3.2](https://github.com/tmux/tmux/blob/bc4681c83d612a3d9609dd609e7d89b035b25dd5/cmd-attach-session.c).
The library's daemon admission floor remains 3.3a.
`breakPaneDefaultNameQuirk` records tmux 3.7's inverted default window-name
check for `break-pane` in `LibTmux.Capabilities`. `ExactBufferDelete` gates `deleteBuffer` on tmux
3.4 or newer because tmux 3.3a falls back to deleting the top buffer when a
requested name is absent.

The unit suite compares the generated manifest byte for byte. The integration
suite checks daemon-bound discovery and Program refusal before effects.
Old-daemon lanes independently observe the actual releases 3.0a, 3.1c, 3.2a
and 3.3, then verify refusal, untouched resources and configured hooks.
The 3.0a daemon rejects the 3.3a client's wire protocol before a version query;
the other three report their actual release before floor refusal.

## Haskell capability registry

The full Haskell registry is also projected to
[capabilities-haskell.json](capabilities-haskell.json)
(`libtmux-haskell.capabilities/1`) and checked byte for byte by the unit suite.

| Capability | Identifier | Since | Handling | APIs |
| --- | --- | --- | --- | --- |
| `ManagedPrograms` | `program-execution` | `3.8` | refuse | `withProgram`, `runProgram`, `terminateProgram` |
| `ProgramInput` | `program-input` | `3.8` | refuse | `sendProgramInput` |
| `RenderedScreen` | `program-screen` | `3.8` | refuse | `readProgramScreen` |
| `ProgramExitEvents` | `program-exit` | `3.8` | refuse | `waitProgram`, `waitProgramFor` |
| `RawBufferPasteFlag` | `paste-buffer-no-vis` | `3.7` | fallback | `pasteBuffer`, `pasteBufferWith` |
| `ExactBufferDelete` | `exact-buffer-delete` | `3.4` | refuse | `deleteBuffer`, `deleteBufferWith` |
| `ControlNotifications` | `control-notifications` | `3.2` | refuse | `withControl`, `waitForPane`, `waitForPaneState` |

`breakPaneDefaultNameQuirk` flags tmux `3.7`, which has an inverted default
window-name check in `break-pane`; compilation omits `-n pane` when
`window_panes == 1` and passes `-n pane` when `window_panes /= 1`.
