{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Data.Text qualified as Text
import LibTmux qualified as Tmux
import LibTmux.Creation qualified as C

main :: IO ()
main = Tmux.withOwnedServer Tmux.defaultOwnedServerConfig $ \server -> do
  created <- Tmux.createSession server $ C.defaultSessionOptions
    { C.process = C.shellCommand "exec /bin/sh" }
  Tmux.sendKeys server created.pane (Tmux.LiteralText "printf 'ready-%s\\n' ok")
  Tmux.sendKeys server created.pane (Tmux.NamedKeys (pure "Enter"))
  result <- Tmux.waitForText server created.pane Tmux.defaultPaneWait "ready-ok"
  case result of
    Tmux.PaneTextMatched text -> do
      let found = Text.isInfixOf "ready-ok" (Tmux.paneText text)
      putStrLn ("Found ready: " <> show found)
    Tmux.PaneTextTimedOut _ _ -> fail "timed out waiting for ready-ok"
    Tmux.PaneTextExited _ -> fail "pane exited before ready-ok"
