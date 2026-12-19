module OptionKeyCoercion where

import Data.ByteString (ByteString)
import Data.Coerce (coerce)
import LibTmux.Options (OptionKey, WindowOnly, optStatusLeft)

bad :: OptionKey WindowOnly ByteString
bad = coerce optStatusLeft
