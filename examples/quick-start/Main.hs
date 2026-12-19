{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Data.Text qualified as Text
import LibTmux qualified as Tmux
import LibTmux.Creation qualified as Creation

main :: IO ()
main = Tmux.withOwnedServer Tmux.defaultOwnedServerConfig $ \server -> do
  let opts = Creation.defaultSessionOptions
        { Creation.process = Creation.shellCommand "exec /bin/sh" }
  created <- Tmux.createSession server opts
  Tmux.sendKeys server created.pane (Tmux.LiteralText "printf 'ready-%s\\n' ok")
  Tmux.sendKeys server created.pane (Tmux.NamedKeys (pure "Enter"))
  _ <- Tmux.waitForText server created.pane Tmux.defaultPaneWait "ready-ok"
  text <- Tmux.capturePane server created.pane Tmux.defaultPaneCapture
  let found = Text.isInfixOf "ready-ok" (Tmux.paneText text)
  putStrLn ("Found ready: " <> show found)
