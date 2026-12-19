{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module ControlAndFetchApi where

import Data.ByteString (ByteString)
import Data.List.NonEmpty (NonEmpty (..))
import LibTmux.Control qualified as Control
import LibTmux.Query qualified as Q
import LibTmux.Server qualified as Server
import LibTmux.Snapshot qualified as Snapshot

classifyEvent :: Control.ControlEvent -> String
classifyEvent = \case
  Control.PaneOutput _ _ -> "output"
  Control.ExtendedPaneOutput _ _ _ -> "ext-output"
  Control.WindowAdd _ -> "win-add"
  Control.UnlinkedWindowAdd _ -> "uwin-add"
  Control.WindowClose _ -> "win-close"
  Control.UnlinkedWindowClose _ -> "uwin-close"
  Control.WindowRenamed _ _ -> "win-ren"
  Control.UnlinkedWindowRenamed _ _ -> "uwin-ren"
  Control.WindowPaneChanged _ _ -> "win-pane"
  Control.LayoutChange _ _ _ _ -> "layout"
  Control.SessionChanged _ _ -> "sess-chg"
  Control.SessionRenamed _ _ -> "sess-ren"
  Control.SessionWindowChanged _ _ -> "sess-win"
  Control.SessionsChanged -> "sessions"
  Control.ClientSessionChanged _ _ _ -> "cli-sess"
  Control.ClientDetached _ -> "cli-det"
  Control.PaneModeChanged _ -> "mode"
  Control.PasteBufferChanged _ -> "buf-chg"
  Control.PasteBufferDeleted _ -> "buf-del"
  Control.PanePaused _ -> "paused"
  Control.PaneContinued _ -> "continued"
  Control.SubscriptionChanged {} -> "sub-chg"
  Control.ServerMessage _ -> "msg"
  Control.ConfigError _ -> "cfg-err"
  Control.UnknownNotification _ -> "unknown"
  Control.UnframedOutput _ -> "unframed"

fetchSelective :: Server.Server -> IO (Either Q.QueryError [Snapshot.ServerInfo], Either Q.QueryError [Snapshot.Session])
fetchSelective server = (,) <$> Q.fetch server Q.serverInfo <*> Q.fetch server Q.sessions

rawAndBuffers :: Server.Server -> IO (ByteString, [Server.BufferInfo])
rawAndBuffers server = do
  out <- Server.runCommand server ("display-message" :| ["-p", "ok"])
  bufs <- Server.listBuffers server
  mapM_ (Server.deleteBuffer server . (.bufferName)) bufs
  pure (out, bufs)
