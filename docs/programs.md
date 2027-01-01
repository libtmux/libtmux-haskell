# Run a terminal application

[`runProgram`](../src/LibTmux/Server.hs) returns an exact leader outcome and a
bounded rendered screen after cleaning up its owned session. The selected
daemon stays borrowed. Existing sessions, panes and buffers survive.

[`withProgram`](../src/LibTmux/Server.hs) supplies an interactive
[`Program`](../src/LibTmux/Program.hs) inside a scope. Send bytes, observe output
and wait for exit while the callback runs. A detached `ProgramResult` remains
usable after the scopes close; the interactive handle does not.

The [complete example](../examples/managed-program/Main.hs) runs a command,
cancels an observation, sends literal input, reads the screen while the
program still runs, waits again and exercises an owning deadline on its own
daemon. A separate session verifies that the program scope leaves other work
running.

<!-- example: managed-program -->
```haskell
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeApplications #-}

module Main (main) where

import Control.Concurrent.Async (asyncThreadId, wait, withAsync)
import Control.Concurrent.MVar
import Control.Exception
import Control.Monad (unless)
import Data.ByteString.Char8 qualified as Bytes
import LibTmux qualified as Tmux
import LibTmux.Capabilities qualified as Cap
import LibTmux.Creation qualified as Creation
import LibTmux.Program qualified as Program
import System.Exit (die)
import System.OsString.Posix qualified as Os

main :: IO ()
main = Tmux.withOwnedServer Tmux.defaultOwnedServerConfig $ \server -> do
  unless (Cap.supports (Tmux.serverCapabilities server) Cap.ManagedPrograms)
    (die "This example requires connected tmux 3.8 or newer")
  _ <- Tmux.createSession server Creation.defaultSessionOptions
    { Creation.name = Just "bystander"
    , Creation.process = Creation.shellCommand "exec /bin/cat -"
    }
  before <- Tmux.capture server
  -- The exit status carries the result: the last read of an exited pane can
  -- miss the end of what its program wrote.
  let same = "[ \"$1\" = 'literal ; $HOME' ] && exit 7"
  result <- Tmux.runProgram server
    (settings "/bin/sh" ["-c", same, "app", "literal ; $HOME"])
  require (result.programExit == Program.ProgramExited 7) "argv changed"
  putStrLn ("exit: " <> show result.programExit)
  putStrLn "literal argv: True"

  let echo = "IFS= read -r line; printf 'received:%s\\n' \"$line\"; read -r end"
  Tmux.withProgram
    server
    (settings "/bin/sh" ["-c", echo]) {Program.executionTimeout = Just 10}
    $ \program -> do
      observing <- newEmptyMVar
      withAsync
        (try @AsyncException
          (putMVar observing () >> Program.waitProgram program))
        $ \observer -> do
          takeMVar observing
          throwTo (asyncThreadId observer) ThreadKilled
          cancelled <- wait observer
          require
            (cancelled == Left ThreadKilled)
            "observation did not report cancellation"
      Program.sendProgramInput program "literal ; $HOME\n"
      -- Read the screen while the program still runs, then let it exit.
      shown program "received:literal ; $HOME"
      Program.sendProgramInput program "\n"
      Program.waitProgram program >>= \status ->
        require
          (status == Program.ProgramExited 0)
          "interactive exit changed"
  putStrLn "cancelled observation: True"
  putStrLn "interactive retry: True"

  entered <- newEmptyMVar
  expired <- try @Program.ProgramError (Tmux.withProgram server
    (settings "/bin/sh" ["-c", "trap '' HUP TERM; exec /bin/cat -"])
      {Program.executionTimeout = Just 0.5} $ \program ->
        putMVar entered () >> Program.waitProgram program)
  started <- tryTakeMVar entered
  require
    (started == Just () && expired == Left Program.ProgramTimedOut)
    "owning deadline did not clean up active work"
  putStrLn "owning deadline: True"
  after <- Tmux.capture server
  require
    (map (.ref) (Tmux.sessions before) == map (.ref) (Tmux.sessions after)
      && map (.ref) (Tmux.panes before) == map (.ref) (Tmux.panes after))
    "borrowed resources changed"
  putStrLn "borrowed resources preserved: True"

settings :: String -> [String] -> Program.ProgramOptions
settings file args =
  Program.programOptions
    (Os.fromBytestring (Bytes.pack file))
    (map (Os.fromBytestring . Bytes.pack) args)

-- Read the screen until it shows the text; the owning deadline bounds it.
shown :: Program.Program -> Bytes.ByteString -> IO ()
shown program expected = do
  output <- Program.readProgramScreen program
  unless
    (expected `Bytes.isInfixOf` output.screenBytes)
    (shown program expected)

require :: Bool -> String -> IO ()
require condition message = unless condition (die message)
```

<!-- example-output: managed-program -->
```text
exit: ProgramExited 7
literal argv: True
cancelled observation: True
interactive retry: True
owning deadline: True
borrowed resources preserved: True
```

## Check the connected daemon

`serverCapabilities` is a pure report from the daemon release accepted through
the Server's pinned socket. The client executable's release does not enable an
older daemon. `supports` and `requireCapability` use the same
[`capabilityRegistry`](../src/LibTmux/Capabilities.hs) as each operation.
The [capability guide](capabilities.md) explains the separate shared manifest
and the older-daemon protocol refusal.

The complete Program operations require released tmux 3.8. Older versions,
`next-3.8` and 3.8 release candidates refuse before application effects. Each
input, capture and exit operation has a separate registry entry because each
also depends on the generation witness established during startup. A dead pin
cannot route an operation to a replacement daemon.

This initial slice requires a local Linux daemon, process-group pidfd signaling
from Linux 6.9, procfs, and Bash dynamic descriptors and timed reads. Host
requirements are checked separately before creating an application. A private
bootstrap uses positional arguments, direct exec and the actual PTY. It neither
evaluates the executable and argv as shell syntax nor replaces application input
with a line-oriented protocol.

`bootstrapShell` selects Bash, defaulting to `/bin/bash`. The library probes
dynamic descriptors, a timed FIFO read, descriptor closure and `execfail` before
creating a session. Its FIFO opens read/write, so loss of the controller's
writer cannot block the open. The gate read has a separate one-second startup
lease, which the library renews until it grants the claim, so a busy host or a
slow hook does not use it up. Once the library's process is gone, the bootstrap
ends with the lease. Cleanup sends a blank claim to wake an admitted reader
immediately.
`commandTimeout` bounds each native command. Neither bounds whole startup;
use `executionTimeout` for the owning setup and callback. The descriptor closes
before application exec. A native command that exceeds `commandTimeout` refuses
the start without executing the application. Only GNU Bash 5.3.9 has been
exercised locally; these feature checks do not establish another Bash release's
support.

## Configure argv and bounds

Import `LibTmux.Program` qualified for `ProgramOptions` record updates. Start
with `programOptions executable arguments`; an empty tail supports a
zero-argument executable. POSIX paths, argv and environment values retain
non-NUL bytes. A missing cwd and a failed exec have separate `ProgramStartFailed`
phases; normal application exit 127 is still `ProgramExited 127`.

| Option | Contract |
| --- | --- |
| `workingDirectory` | Strict cwd, defaulting to the caller's current directory. |
| `environment` | Overrides the daemon's inherited application environment; the ownership token is reserved. |
| `bootstrapShell` | Absolute path to Bash; unavailable or incompatible binaries refuse before application creation. |
| `columns`, `rows` | Size of the program's window, at most 500 by 200 cells. `pane-border-status` and `pane-scrollbars` take their cells from the program's pane. Capture refuses if the pane's size changes after the start. |
| `historyLines` | At most 10000 lines and one million cells with the screen. No effect on a server whose global `history-limit` is 0. |
| `outputLimit` | Rendered bytes returned, from one byte to 1 MiB. |
| `commandTimeout` | Positive per-command deadline, at most ten seconds. |
| `executionTimeout` | Optional owning setup/callback deadline with a separate cleanup budget. |

The combined argv, environment and cwd limit is 8192 bytes, with at most 4096
argv entries and 4096 environment entries. Invalid inputs refuse before
application creation. Options have no `Show` instance because they may contain
credentials. That keeps them out of logs, not off the host: the argv and each
`NAME=value` override are arguments of the tmux client that creates the
session and of the Bash bootstrap until it execs, and the overrides are also
arguments of the preflight Bash. Linux shows a process's arguments to other
local users in `/proc/<pid>/cmdline` unless procfs is mounted with `hidepid`.

Environment names are ASCII shell identifiers. `_`, `SHLVL`, `POSIXLY_CORRECT`,
`BASH_COMPAT`, `LIBTMUX_PROGRAM_TOKEN` and the `__libtmux_` prefix are reserved.
Readonly or otherwise unassignable Bash names refuse during the preflight.
Assignments apply after the ownership claim and strict cwd change, so tmux's
client-PATH substitution and bootstrap variables cannot alter the requested
application values.

## Observe and send input

| Operation | Meaning |
| --- | --- |
| `sendProgramInput` | At most 1024 literal bytes per call, including NUL. Terminal line discipline and echo still apply. Acceptance does not prove consumption. |
| `readProgramScreen` | A bounded rendered snapshot with retained history, `omittedBytes` for this snapshot and `historyTruncated` when earlier rows can be missing. |
| `waitProgram` | The real leader exit or signal, returned after tmux's last read of the pane's terminal. That read can still miss the end of the output. A process that the program left behind delays the exit by about a quarter of a second. A `pipe-pane` command that is behind delays it by at most 30 seconds. Signal text preserves tmux's name or decimal spelling. |
| `waitProgramFor` | Bounds observation and returns `Nothing` without stopping the program. |
| `terminateProgram` | TERM, up to 100ms for leader exit, then group KILL and the leader outcome. |

`waitProgram`, `waitProgramFor` and `terminateProgram` raise
`ProgramObservationLost` when another client removes or respawns the pane
before the library has read the exit. That holds for a running program, for one
that had already exited, and for a change during the call. None of them waits
`commandTimeout` for a pane that is gone. The `Program` keeps the first answer:
later calls raise the same loss, or return the outcome read before the change.

Removing the pane or its window, or moving the pane to another window,
invalidates exit observation. Other panes and windows that come or go in the
session do not, and neither does a resize; capture still requires the size that
the pane had at the start. At most five native observers are registered at a
time, with their client and retained-byte costs charged to the existing Runtime.

Input and capture transfer a pending pane-generation witness in the same native
queue as the operation. An external respawn refuses the stale operation. An
uncertain submitted input is never replayed. Capture uses an owned named buffer
and bounded local spool; tmux hook stdout cannot become application output. The
native capture guard requires the pane's size from the start before allocating
its buffer. An external resize raises a mutation refusal, reads work again once
the size is back, and owning cleanup works either way. A refused read or input
takes nothing from the calls after it. The selected history and screen cover at
most one million cells, with at most 32 bytes per cell in released tmux 3.8.
Returned bytes have the separate `outputLimit` bound. stdout and stderr share
the PTY. Capture may clip bytes inside a UTF-8 sequence; the result is a
`ByteString` with an exact omission count. The snapshot is `capture-pane -J`
from the retained history down, with no `-e`: text without the escape sequences
that set colour or attributes, wrapped lines joined, and one line for each row
of the screen, empty rows included.

`historyTruncated` is `True` when rows left the retained history, when the
history was cleared, when a change of the window's width rewrapped it, and while
the program is on the alternate screen, which hides the rows of the main screen.
It is always `True` on a server whose global `history-limit` is 0: tmux makes
the pane [without a history](https://github.com/tmux/tmux/blob/3.8/grid.c#L381),
and a later limit does not add one. It is also `True` while tmux has the
program's exit status and not yet the rest of its output. Two losses are not
reported: what a program drew on an alternate screen that it has left, and rows
below the cursor that tmux deletes when the window becomes lower and has its
height back before the next read.

A process that the program started can outlive it and keep writing. While the
pane's terminal has unread bytes, tmux shows the program's exit status and does
[not end the pane](https://github.com/tmux/tmux/blob/3.8/window.c#L495-L502).
`waitProgram`, `runProgram` and `terminateProgram` notice the program's own end,
give the rest of the output a quarter of a second, or less when the caller's
time ends sooner, and return that status.

A `pipe-pane` command that has not taken all of the output keeps the pane in the
same way, and loses the rest when the pane is removed. So while the pane has a
pipe, these calls wait until tmux ends the pane. They return the exit without
that after a limit: `waitProgram` and `runProgram` 30 seconds after the
program's end, `terminateProgram` one `commandTimeout` after it,
`waitProgramFor` when its own time is over, and all of them one `commandTimeout`
before `executionTimeout` is over. Closing does not wait for a pipe: a scope
that ends earlier cuts what the command still had to get.

The end of a program's output can be missing from the snapshot when the
program exits right after writing. tmux marks the pane exited when it
[collects the program](https://github.com/tmux/tmux/blob/3.8/server.c#L491-L515)
and closes the terminal unless it then
[sees bytes pending](https://github.com/tmux/tmux/blob/3.8/window.c#L495-L502).
The shared capability contract, read at
[commit c06b928](https://github.com/libtmux/central/blob/c06b928e680fe5863de7371c118066cf5d6327d6/docs/decisions/0003-capability-claims.md)
of [libtmux/central#32](https://github.com/libtmux/central/pull/32), records
the loss as measured on Linux on every tmux release from
[3.3a](https://github.com/tmux/tmux/blob/3.3a/server.c#L481-L502) through 3.8;
the exit status and signal are exact. This repository has no script that
reproduces the loss. Its example and its output test read the screen while
the program still runs.

A program that closes its standard input, output and error keeps running
without a terminal. `readProgramScreen` still returns what it wrote before, and
`terminateProgram` or the end of the scope stops it, also when it ignores
SIGHUP. `sendProgramInput` has no terminal to write to: it raises
`MutationAppliedWithErrors` with a message that names a `libtmux-refused`
session, as every refused Program command does.

## Cancel and recover

Cancelling a wait leaves its owner running. Cancelling the owning scope or
setting `executionTimeout` initiates cleanup before returning. Async exceptions
keep their original class. Cleanup sends signals only through the retained
identity-bound pidfd; it never reacquires a numeric PGID.

Cleanup that has begun runs to its end. An exception that arrives meanwhile,
such as that of a `timeout` around `withProgram`, is raised afterwards. Each
step has its own limit: TERM 100 ms, a command or a wait `commandTimeout`.

`executionTimeout` also covers the read of the screen in `runProgram`. A program
that ends in the last moments before it can still raise `ProgramTimedOut`.

A `timeout` of your own discards the exception that it raises. If it ended the
callback and cleanup then fails, the `ProgramRecovery` is discarded with it. Use
`executionTimeout`, whose `ProgramTimedOut` carries the recovery.

Completed cleanup proves leader exit and an empty retained process group.
Zombies, uninterruptible members, changed tmux ownership or failed cleanup may
leave an incomplete owner. Processes that create a new group or session escape
this contract. A scope does not claim exhaustive process-tree accounting.

Cleanup removes the program's own pane by its ID, also after another client has
moved it to another window or session, and nothing else. In the same command
tmux checks that the pane was started for this program. tmux ends a window and a
session with their last pane, so the program's session normally ends too, and
so does a session of another client that is grouped with it, unless the group
has another window. Any other pane in the program's session keeps running and
keeps that session: one from a hook or from another client, whether it was
opened there, linked or joined. Closing does not report it. A session that is
left has a name that starts with `libtmux-haskell-program-`. Ending it with
`kill-session` also ends the panes that were opened in it or joined to it. Move
a pane that you want to keep out of it first. A linked window stays in its
other session.

The server's own hooks run for the program's session too. A hook may split its
window or bring other windows and panes in: the program still starts, in a pane
that fills its window at the configured size. In a split window that pane is
zoomed. A split that comes after the start, such as one from a background job of
the hook, is an external resize. A hook that fails, or that takes longer than
`commandTimeout`, refuses the start; `MutationAppliedWithErrors` carries the
message of one that failed. A failed `after-new-session` hook is not noticed
when a later one works. A failing `after-capture-pane` or `after-save-buffer`
hook makes `readProgramScreen` and `runProgram` raise. What a hook prints is
ignored. The exception is an `after-display-message` hook. Every read of this
library uses that command, so a start, and `capture` too, raises when the hook
fails or prints. A refused start leaves nothing of its own behind.

`ProgramError` and `CapabilityError` are subtypes of `TmuxException`, so
`tryTmux` catches both (as `ProgramFailed` and `CapabilityFailed`) while
narrow handlers continue to work. Catch exceptions with their
`ExceptionContext` when cleanup must be retried.
`programRecoveries` retrieves `ProgramRecovery` owners;
`programCleanupFailure` retains the cleanup cause alongside the original body
exception. `inspectProgramCleanup` reads local metadata without tmux IO.
`resumeProgramCleanup` retries through the retained pin and native Runtime,
including after the borrowing Server has closed. It never relaunches an
application or replays input. External replacements remain untouched; a lost
witness may require the external owner to remove its resource before retry.

The initial precreation witness conservatively observes respawns throughout the
daemon until exact pane identity is available. An unrelated respawn during that
short interval can refuse startup. For agent access to ordinary tmux pane
state, see [MCP setup and discovery](agents.md). Program input, rendered
output and exit remain methods on the Haskell `Program` handle.
