{-# LANGUAGE OverloadedStrings #-}

module OptionWrongValue where

import Data.Int (Int64)
import LibTmux.Options qualified as Opt
import LibTmux.Server qualified as Server
import LibTmux.Snapshot (SessionRef)

bad :: Server.Server -> SessionRef -> IO ()
bad server session =
  Server.setTypedOption server (Opt.SessionStoreAt session) Opt.optMouse (1 :: Int64)
