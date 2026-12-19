{-# LANGUAGE OverloadedStrings #-}

module OptionWrongScope where

import LibTmux.Options qualified as Opt
import LibTmux.Server qualified as Server
import LibTmux.Snapshot (WindowRef)

bad :: Server.Server -> WindowRef -> IO ()
bad server window =
  Server.setTypedOption server (Opt.WindowStoreAt window) Opt.optStatusLeft "nope"
