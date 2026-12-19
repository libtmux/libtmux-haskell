{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Data.Text.IO qualified as Text
import LibTmux qualified as Tmux
import LibTmux.Creation qualified as C

main :: IO ()
main = Tmux.withOwnedServer Tmux.defaultOwnedServerConfig $ \owned -> do
  _ <- Tmux.createSession owned $ C.defaultSessionOptions
    { C.process = C.shellCommand "exec /bin/cat -" }
  snap <- Tmux.capture owned
  let cfg = Tmux.serverConfig (Tmux.serverInfo snap).socketPath
  Tmux.withServer cfg $ \server -> do
    borrowed <- Tmux.capture server
    case [p | p <- Tmux.panes borrowed, p.active] of
      pane : _ -> Text.putStrLn
        ("Active pane: " <> Tmux.renderPaneId (Tmux.paneId pane.ref))
      [] -> fail "no active pane"
