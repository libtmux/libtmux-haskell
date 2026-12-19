{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
module ErgonomicsApi where

import Data.List.NonEmpty (NonEmpty (..))
import Data.Text (Text)
import LibTmux qualified as Tmux
import LibTmux.Creation qualified as Creation

quickFlow :: Text -> IO ()
quickFlow sock = Tmux.withServer (Tmux.serverConfigFromText sock) $ \server -> do
  snap <- Tmux.capture server
  case Tmux.sessions snap of
    (s : _) | Right (Just occ) <- Tmux.activePaneInSession snap s.ref -> do
      _ <- Tmux.splitOccurrence server occ Creation.defaultSplitOptions
      Tmux.selectOccurrence server occ
      Tmux.selectLink server occ.link
      Tmux.sendKeys server occ.pane.ref (Tmux.LiteralText "hi")
      _ <- Tmux.waitForText server occ.pane.ref Tmux.defaultPaneWait "hi"
      _ <- Tmux.waitForPane server (Tmux.occurrenceSlot occ) occ.pane.ref (const True) Tmux.defaultPaneStateWait
      pure ()
    _ -> pure ()

builders :: (Creation.InitialProcess, Either Tmux.ValueError Tmux.Dimension, Maybe Int)
builders =
  let d = Tmux.mkDimensionInt 80
  in ( Creation.directCommand "/bin/cat" ("-" :| [])
     , d
     , either (const Nothing) Tmux.dimensionInt d
     )
