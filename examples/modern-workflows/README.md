<!-- libtmux-logo -->
<div align="center">
  <picture>
    <source srcset="../../assets/logo.svg" type="image/svg+xml">
    <img src="../../assets/logo.png" width="128" height="128" alt="libtmux for Haskell">
  </picture>
</div>
<!-- /libtmux-logo -->

# Modern workflows

[Main.hs](Main.hs) exercises `liftDomain`, `parseTmuxEnv`,
`serverConfigFromEnv`, `mkDimensionInt`, `shellCommand`, typed `OptionKey`
access (`setTypedOption`, `readTypedOption`), `runCommand`, `activePane`,
`splitOccurrence`, `swapPane`, `resizePaneRelative`, `togglePaneZoom`,
`waitForPane`, and `listBuffers`.

Run from the repository root.

```console
$ cabal run --verbose=0 modern-workflows
```

Compare the result with [expected.stdout](expected.stdout).

## Source

<!-- example: modern-workflows -->
```haskell
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Data.ByteString.Char8 qualified as Bytes
import Data.List.NonEmpty (NonEmpty (..))
import LibTmux qualified as Tmux
import LibTmux.Creation qualified as C

main :: IO ()
main = do
  let parsedEnv :: Either Tmux.DomainError Tmux.TmuxEnvHint
      parsedEnv = Tmux.liftDomain (Tmux.parseTmuxEnv "/tmp/demo,42,0")
  step <- either (fail . show) pure (Tmux.liftDomain (Tmux.mkDimensionInt 2))
  putStrLn ("env parsed: " <> show (either (const False) (const True)
    parsedEnv))
  let cfgOk = either (const False) (const True)
        (Tmux.serverConfigFromEnv "/tmp/demo,42,0")
  putStrLn ("env config: " <> show cfgOk)
  Tmux.withOwnedServer Tmux.defaultOwnedServerConfig $ \server -> do
    created <- Tmux.createSession server $ C.defaultSessionOptions
      { C.process = C.shellCommand "exec /bin/cat -" }
    Tmux.setTypedOption server (Tmux.SessionStoreAt created.session)
      Tmux.optMouse True
    mouse <- Tmux.readTypedOption server (Tmux.SessionStoreAt created.session)
      Tmux.LocalOption Tmux.optMouse
    putStrLn ("typed mouse: " <> show mouse)
    out <- Tmux.runCommand server ("display-message" :| ["-p", "raw-ok"])
    putStrLn ("raw command: " <> Bytes.unpack (Bytes.takeWhile (/= '\n') out))
    snap <- Tmux.capture server
    active <- either (fail . show) pure (Tmux.activePane snap created.window)
    putStrLn ("active pane present: " <> show (maybe False (const True) active))
    occ <- either (fail . show) pure
      (Tmux.lookupPaneOccurrence snap (C.createdSlot created) created.pane)
    split <- Tmux.splitOccurrence server occ $ C.defaultSplitOptions
      { C.splitProcess = C.shellCommand "exec /bin/cat -" }
    Tmux.swapPane server created.pane split.pane
    Tmux.resizePaneRelative server created.pane Tmux.ResizeLeft step
    Tmux.togglePaneZoom server created.pane
    let isZoomed s = either (const False) (.zoomed)
          (Tmux.lookupWindow s created.window)
    waited <- Tmux.waitForPane server (C.createdSlot created) created.pane
      isZoomed Tmux.defaultPaneStateWait
    case waited of
      Tmux.PaneStateMatched _ -> putStrLn "zoom predicate matched: True"
      other -> fail ("unexpected wait result: " <> show other)
    bufs <- Tmux.listBuffers server
    putStrLn ("buffer count: " <> show (length bufs))
```

## Expected output

<!-- example-output: modern-workflows -->
```text
env parsed: True
env config: True
typed mouse: Just True
raw command: raw-ok
active pane present: True
zoom predicate matched: True
buffer count: 0
```
