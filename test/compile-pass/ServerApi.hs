{-# LANGUAGE OverloadedStrings #-}
module ServerApi where

import Data.ByteString (ByteString)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Word (Word32)
import LibTmux qualified as Tmux
import LibTmux.Environment (TmuxEnvError, TmuxEnvHint, parseTmuxEnv, parseTmuxPaneEnv)

envCheck :: ByteString -> Either TmuxEnvError TmuxEnvHint
envCheck = parseTmuxEnv

paneEnvCheck :: ByteString -> Either Tmux.IdError Tmux.PaneId
paneEnvCheck = parseTmuxPaneEnv

opsCheck :: Tmux.Server -> Tmux.PaneRef -> Tmux.PaneRef -> Tmux.WindowSlot -> Tmux.WindowSlot
  -> Tmux.Dimension -> Tmux.OptionTarget -> IO ()
opsCheck server p1 p2 s1 s2 amount optTarget = do
  _ <- Tmux.runCommand server ("display-message" :| ["-p", "ok"])
  _ <- Tmux.runCommandWith Tmux.defaultRawCommandOptions server ("list-sessions" :| [])
  Tmux.resizePaneRelative server p1 Tmux.ResizeRight amount
  Tmux.resizePaneRelativeWith Tmux.defaultMutationOptions server p1 Tmux.ResizeUp amount
  Tmux.togglePaneZoom server p1
  Tmux.togglePaneZoomWith Tmux.defaultMutationOptions server p1
  Tmux.swapPane server p1 p2
  Tmux.swapPaneWith Tmux.defaultMutationOptions server p1 p2
  Tmux.swapWindow server s1 s2
  Tmux.swapWindowWith Tmux.defaultMutationOptions server s1 s2
  buffers <- Tmux.listBuffers server
  let _ = buffers :: [Tmux.BufferInfo]
  Tmux.deleteBuffer server "buf"
  Tmux.deleteBufferWith Tmux.defaultMutationOptions server "buf"
  arr <- Tmux.readOptionArray server optTarget Tmux.LocalOption "user-keys"
  let _ = arr :: Maybe [(Word32, ByteString)]
  Tmux.setOptionArrayIndex server optTarget "user-keys" 0 "a"
  Tmux.setOptionArrayIndexWith Tmux.defaultMutationOptions server optTarget "user-keys" 0 "a"
  Tmux.appendOptionArray server optTarget "user-keys" "b"
  Tmux.appendOptionArrayWith Tmux.defaultMutationOptions server optTarget "user-keys" "b"
  Tmux.unsetOptionArrayIndex server optTarget "user-keys" 0
  Tmux.unsetOptionArrayIndexWith Tmux.defaultMutationOptions server optTarget "user-keys" 0
