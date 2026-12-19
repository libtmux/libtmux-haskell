{-# LANGUAGE OverloadedStrings #-}

module OptionsApi where

import Data.ByteString (ByteString)
import Data.Int (Int64)
import LibTmux.Options qualified as Opt
import LibTmux.Server qualified as Server
import LibTmux.Snapshot (PaneRef, SessionRef, WindowRef)

exercise :: Server.Server -> SessionRef -> WindowRef -> PaneRef -> IO (Maybe Int64, Maybe Bool, Maybe ByteString)
exercise server session window pane = do
  Server.setTypedOption server Opt.ServerStore Opt.optBufferLimit 50
  Server.setTypedOption server (Opt.SessionStoreAt session) Opt.optMouse True
  Server.setTypedOption server (Opt.WindowStoreAt window) Opt.optRemainOnExit (Opt.OptionChoice "off")
  Server.setTypedOption server (Opt.PaneStoreAt pane) Opt.optSynchronizePanes False
  bufferLimit <- Server.readTypedOption server Opt.ServerStore Opt.LocalOption Opt.optBufferLimit
  mouse <- Server.readTypedOption server (Opt.SessionStoreAt session) Opt.EffectiveOption Opt.optMouse
  custom <- case Opt.userOption "@typed-api" of
    Right key -> do
      Server.setTypedOption server (Opt.PaneStoreAt pane) key "value"
      Server.readTypedOption server (Opt.PaneStoreAt pane) Opt.LocalOption key
    Left _ -> pure Nothing
  pure (bufferLimit, mouse, custom)
