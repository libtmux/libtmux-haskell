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
It records this port, its admission floor and the shared claim IDs this port
handles, as the pinned
[capability claims contract](https://github.com/libtmux/central/blob/a774f3b3a74db3dfbe19405bde3294efba37fce7/docs/decisions/0003-capability-claims.md)
defines them. The three program IDs come from
[libtmux/central#32](https://github.com/libtmux/central/pull/32), an open
unmerged draft read at
[commit c06b928](https://github.com/libtmux/central/blob/c06b928e680fe5863de7371c118066cf5d6327d6/docs/decisions/0003-capability-claims.md).
The other Haskell capability IDs are outside the shared vocabulary;
query the [Haskell registry](#haskell-capability-registry) for those
operations.

| Shared ID | Since | Handling | Error | Registry rows read |
| --- | --- | --- | --- | --- |
| `program-argv` | `3.8` | refuse | `CapabilityUnavailable` | `ManagedPrograms` |
| `program-owned` | `3.8` | refuse | `CapabilityUnavailable` | `ManagedPrograms`, `ProgramInput`, `RenderedScreen`, `ProgramExitEvents` |
| `pane-exit-event` | `3.8` | refuse | `CapabilityUnavailable` | `ProgramExitEvents` |

`program-argv` lists the calls that take a whole argv:
[`programOptions`](../src/LibTmux/Program.hs) takes an executable and literal
arguments, a lone executable included, and `withProgram` and `runProgram`
start them. A private Bash bootstrap receives the caller's bytes as positional
parameters and passes them to `exec`, so no shell evaluates them. tmux
[ends a command at an argument that ends in `;`](https://github.com/tmux/tmux/blob/3.3a/cmd-parse.y#L1077-L1083),
so the library escapes that `;` before dispatch. The claim states 3.8 because
those calls are the `program-owned` calls.

[`DirectCommand`](../src/LibTmux/Creation.hs) is not part of the claim. It
starts a pane's program from an executable and at least one literal argument
on every supported release, but it has no lone executable: tmux
[runs two or more arguments directly](https://github.com/tmux/tmux/blob/3.3a/spawn.c#L425-L453)
and gives a single one to a shell. Below 3.8 no call starts a lone executable
without a shell.

`program-owned` states 3.8 because this port's method registers its exit
and loss waiters with `wait-for -E -F`, confirms them with `-l` and guards
each Program command with `-w`. tmux 3.8
[adds those flags](https://github.com/tmux/tmux/blob/3.8/cmd-wait-for.c#L37-L38)
to the
[3.7c command](https://github.com/tmux/tmux/blob/3.7c/cmd-wait-for.c#L37-L38).
Below 3.8, `withProgram` and `runProgram` raise `CapabilityUnavailable`
before they create a session. On 3.8 the same calls also need a local Linux
daemon, process-group pidfd signaling from Linux 6.9, procfs and Bash. A host
without that signaling raises `ProgramHostUnsupported`, and a `bootstrapShell`
that is missing or is not a usable Bash raises `ProgramBootstrapUnavailable`,
both before a session exists. The `libtmux-capabilities/1` schema has no structured field for host
requirements, so each manifest `summary` names the local Linux 6.9, procfs and
Bash preconditions alongside `ProgramHostUnsupported` and
`ProgramBootstrapUnavailable`. Windows (ConPTY) and macOS are unsupported;
CI runs `ubuntu-24.04` x86_64 only, and `aarch64` is verified locally. The
claim covers a bounded screen and not the end of the output:
[Programs](programs.md#observe-and-send-input) states when tmux can lose it.

`pane-exit-event` covers `waitProgram` and `waitProgramFor`. They wait on a
`pane-died` waiter registered for the Program's own pane before the
application starts, then read the dead pane's status once. They do not wait
for a pane the Program does not own. `waitForPane` and `waitForPaneState` use
control notifications and are not part of this claim.

[Control notifications](control.md) use the attach flags introduced in
[tmux 3.2](https://github.com/tmux/tmux/blob/bc4681c83d612a3d9609dd609e7d89b035b25dd5/cmd-attach-session.c).
The library's daemon admission floor remains 3.3a.
`breakPaneDefaultNameQuirk` records tmux 3.7's inverted default window-name
check for `break-pane` in `LibTmux.Capabilities`. `ExactBufferDelete` gates `deleteBuffer` on tmux
3.4 or newer because tmux 3.3a falls back to deleting the top buffer when a
requested name is absent.

The unit suite compares the generated manifest byte for byte. The integration
suite checks daemon-bound discovery and Program refusal before effects. CI
runs that refusal on tmux 3.3a. On 3.7c, the newest release below 3.8, it has
only been run by hand
([issue 135](https://github.com/libtmux/libtmux-haskell/issues/135)).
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
