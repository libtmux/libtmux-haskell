-- | Parse and order tmux release identities, and check the minimum release.
--
-- These functions consume supplied text. They neither execute @tmux -V@
-- nor contact a server. Admission is a floor: every release at or above
-- 3.3a passes, with no upper bound. Admission says nothing about which
-- releases the project has tested, and individual features still need
-- capability and conformance checks.
--
-- Use 'parseVersion' for input, 'requireSupported' for minimum-version
-- admission and 'renderVersion' for the spelling tmux reports.
--
-- >>> :set -XOverloadedStrings
-- >>> fmap renderVersion (parseVersion "tmux 3.3a\n" >>= requireSupported)
-- Right "3.3a"
--
-- Numeric components compare as numbers, and a patch letter follows its
-- release:
--
-- >>> (<) <$> parseVersion "3.9" <*> parseVersion "3.10"
-- Right True
-- >>> (<) <$> parseVersion "3.10" <*> parseVersion "3.10a"
-- Right True
--
-- A development build or release candidate ranks below the release it
-- precedes:
--
-- >>> (<) <$> parseVersion "next-3.10" <*> parseVersion "3.10-rc"
-- Right True
-- >>> (<) <$> parseVersion "3.10-rc2" <*> parseVersion "3.10"
-- Right True
module LibTmux.Version
  ( -- * Release identity and errors
    TmuxVersion
  , VersionError (..)
    -- * Parse and render
  , parseVersion
  , renderVersion
    -- * Admit a release
  , requireSupported
  ) where

import LibTmux.Internal.Version
  ( TmuxVersion
  , VersionError (..)
  , parseVersion
  , renderVersion
  , requireSupported
  )
