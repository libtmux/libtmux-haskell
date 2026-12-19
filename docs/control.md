# Observe control notifications

Open [`withControl`](../src/LibTmux/Server.hs) with a session reference from
the connected server. Use [`readControlEvent`](../src/LibTmux/Control.hs)
in STM to receive notifications as tmux sends them. The callback starts
after tmux acknowledges the selected session.

Run from a [provisioned checkout](../.github/CONTRIBUTING.md#toolchain).

```console
$ cabal run --verbose=0 watch-window
```

<!-- example-output: watch-window -->
```text
window renamed to control-demo
split pane removed
```

## Wait for pane state

Call [`waitForPaneState`](../src/LibTmux/Server.hs) with the pane reference and
a `WindowSlot`. `PaneActive` checks the selected link in that session and the
active pane of its window. `PaneDead` observes a retained dead pane.
`PaneAbsent` observes that the physical pane is gone from the daemon.

The waiter confirms the result in a fresh snapshot. Control notifications
wake it promptly. Bounded rechecks cover silent changes such as pane death
and window-link swaps. `stateTimeout` bounds the whole wait (up to 300 s),
while `stateRpcTimeout` caps each individual capture or attach RPC (up to
10 s); exceeding `stateRpcTimeout` ends the wait immediately as
`PaneStateTimedOut` with any retained recovery owner. Control cleanup has a
separate budget. Use [`waitForPane`](../src/LibTmux/Server.hs) for a custom
`Snapshot -> Bool` predicate over the same control-backed loop.

`PaneStateMatched` carries the confirming snapshot. On timeout, daemon loss or
observer failure, keep any returned capture owner and use
[recovery](capture.md#errors-and-recovery) to inspect it. A full observer queue
returns `PaneStateObserverEnded ControlOverflow`. The waiter observes current
state, so a change that reverses before the next capture can go unseen.

## Queue and terminal state

The default queue holds 32 events. Set `eventCapacity` from 1 through 128.
Inspect an available result with `pollControlEvent` or combine a blocking
read with other STM actions.

`ControlEvent` parses tmux 3.3a through 3.8 notifications into typed
constructors (`WindowRenamed`, `UnlinkedWindowRenamed`, `WindowAdd`,
`UnlinkedWindowAdd`, `WindowClose`, `UnlinkedWindowClose`,
`WindowPaneChanged`, `LayoutChange`, `SessionChanged`, `SessionRenamed`,
`SessionWindowChanged`, `SessionsChanged`, `ClientSessionChanged`,
`ClientDetached`, `PaneModeChanged`, `PasteBufferChanged`,
`PasteBufferDeleted`, `PanePaused`, `PaneContinued`, `SubscriptionChanged`,
`ServerMessage`, `ConfigError`). Set `includePaneOutput` to receive
octal-unescaped `PaneOutput` and `ExtendedPaneOutput` payloads. Unrecognized or
malformed `%` notifications keep their exact bytes in `UnknownNotification`,
and non-`%` lines keep theirs in `UnframedOutput`.
The stream exposes only observations.
The attached client does not count toward layout sizing or update the session
environment. tmux counts the attachment and can run attach hooks.

Each line is bounded to 64 KiB. A slow consumer receives its queued prefix,
then `ControlOverflow` when the next event would exceed the queue. Malformed
framing and daemon loss also end the stream explicitly. `ControlExited`
carries the native exit reason when supplied.

Finish the callback to retire the client and its reader. The borrowed
daemon stays running. `ControlError` is a subtype of `TmuxException`, so
`tryTmux` catches it as `ControlFailed`; narrow `ControlError` handlers also
work. If cleanup is incomplete, retain the exception context with `tryTmux`
or `tryWithContext` and import `LibTmux.Recovery` to inspect and resume the
original control owner.

## Complete program

<!-- example: watch-window -->
```haskell
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Control.Concurrent.STM (atomically)
import Control.Exception (bracket)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as Ascii
import Data.List.NonEmpty (NonEmpty (..))
import LibTmux qualified as Tmux
import LibTmux.Creation qualified as Creation
import System.Exit (die)
import System.OsString.Posix qualified as Os
import System.Timeout (timeout)

main :: IO ()
main = do
  let cat = Creation.DirectCommand
            (Os.fromBytestring "/bin/cat")
            (Os.fromBytestring "-" :| [])
      options = Creation.defaultSessionOptions {Creation.process = cat}
  Tmux.withOwnedServer Tmux.defaultOwnedServerConfig $ \server ->
    bracket
      (Tmux.createSession server options)
      (Tmux.killSession server . (.session))
      $ \created -> do
        Tmux.withControl
          server
          created.session
          Tmux.defaultControlOptions
          $ \stream -> do
            Tmux.renameWindow server created.window "control-demo"
            observed <- timeout
              1000000
              (waitForRename stream (Tmux.windowId created.window))
            label <- maybe (die "No window rename arrived") pure observed
            Ascii.putStrLn ("window renamed to " <> label)

        let slot = Creation.WindowSlot created.session created.windowIndex
        split <- Tmux.splitPane server slot created.pane
          Creation.defaultSplitOptions {Creation.splitProcess = cat}
        Tmux.sendKeys server split.pane (Tmux.NamedKeys ("C-d" :| []))
        Tmux.waitForPaneState
          server
          slot
          split.pane
          Tmux.PaneAbsent
          Tmux.defaultPaneStateWait
          >>= \case
            Tmux.PaneStateMatched _ -> putStrLn "split pane removed"
            _ -> die "The split pane was not observed leaving"

waitForRename :: Tmux.Control -> Tmux.WindowId -> IO ByteString
waitForRename stream expected =
  atomically (Tmux.readControlEvent stream) >>= \case
    Right (Tmux.WindowRenamed window label) | window == expected -> pure label
    Right _ -> waitForRename stream expected
    Left terminal ->
      die ("Control stream ended before the rename: " <> show terminal)
```
