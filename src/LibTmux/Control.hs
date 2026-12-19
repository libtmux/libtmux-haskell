-- | Observe tmux control notifications from 'LibTmux.Server.withControl'.
-- Read from the bounded queue in STM. The enclosing Server retains ownership
-- of the daemon.
--
-- t'ControlError' is a subtype of t'LibTmux.Server.TmuxException': catch it
-- directly or through 'LibTmux.Server.tryTmux' (as
-- 'LibTmux.Server.ControlFailed').
module LibTmux.Control
  ( Control
  , ControlOptions (..), defaultControlOptions
  , ControlEvent (..), ControlEnd (..), ControlError (..)
  , readControlEvent, pollControlEvent
  ) where

import LibTmux.Internal.Control
