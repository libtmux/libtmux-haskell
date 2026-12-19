-- | Discover daemon-dependent application operations before creating resources.
-- The table describes the complete Haskell operation, including its required
-- exit observation. The general library admission floor remains separate.
--
-- t'CapabilityError' is a subtype of t'LibTmux.Server.TmuxException':
-- catch it directly or through 'LibTmux.Server.tryTmux' (as
-- 'LibTmux.Server.CapabilityFailed').
module LibTmux.Capabilities
  ( Capability (..), CapabilityInfo (..), CapabilityHandling (..)
  , Capabilities, CapabilityError (..)
  , capabilitiesFor, daemonVersion, capabilityInfo, capabilityRegistry
  , supports, requireCapability, breakPaneDefaultNameQuirk, capabilityManifest
  ) where

import LibTmux.Internal.Capabilities
import LibTmux.Internal.Scope (CapabilityError (..))

-- | Refuse an unavailable operation without performing external effects.
requireCapability :: Capabilities -> Capability -> Either CapabilityError ()
requireCapability available selected
  | supports available selected = Right ()
  | otherwise = Left (CapabilityUnavailable selected (daemonVersion available))
