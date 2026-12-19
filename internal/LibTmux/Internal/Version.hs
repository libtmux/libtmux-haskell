-- | Internal version constructors shared by "LibTmux.Version" and
-- "LibTmux.Internal.Capabilities" so static release floors avoid partial
-- @error@ calls.
module LibTmux.Internal.Version
  ( TmuxVersion
  , Stage (..)
  , VersionError (..)
  , mkRelease
  , parseVersion
  , renderVersion
  , requireSupported
  ) where

import Control.DeepSeq (NFData (rnf))
import Control.Monad (guard)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as Text
import Text.Read (readMaybe)

-- | A tmux release, release candidate or development build, constructed by
-- 'parseVersion' and rendered by 'renderVersion'. Ordering compares the numeric
-- components, then @next-X.Y < X.Y-rc < X.Y-rcN < X.Y < X.Ya@. Rendering
-- reproduces the accepted spelling, so @X.Y-rc@ and @X.Y-rc1@ are distinct.
data TmuxVersion = TmuxVersion !Integer !Integer !Stage
  deriving stock (Eq, Ord, Show)

instance NFData TmuxVersion where
  rnf (TmuxVersion major minor stage) = rnf major `seq` rnf minor `seq` rnf stage

-- | Position within one numeric release. Constructor order is ascending rank.
data Stage
  = Development -- ^ @next-X.Y@, the development line before @X.Y@.
  | Candidate !(Maybe Integer)
    -- ^ @X.Y-rc@, an unnumbered candidate, or @X.Y-rcN@.
  | Release -- ^ @X.Y@.
  | Patch !Char -- ^ @X.Ya@, a lowercase patch letter.
  deriving stock (Eq, Ord, Show)

instance NFData Stage where
  rnf Development = ()
  rnf (Candidate number) = rnf number
  rnf Release = ()
  rnf (Patch letter) = rnf letter

-- | Invalid release syntax or a release below the supported minimum.
data VersionError
  = MalformedVersion !Text -- ^ Bounded copy of input that is not a tmux release identity.
  | UnsupportedVersion !TmuxVersion -- ^ A release older than 3.3a.
  deriving stock (Eq, Show)

-- | Construct a released or patched version from trusted numeric components
-- without parsing or calling partial functions.
mkRelease :: Integer -> Integer -> Maybe Char -> TmuxVersion
mkRelease major minor = TmuxVersion major minor . maybe Release Patch

-- | Parse a release identity or the output of @tmux -V@, allowing a leading
-- @tmux @ and one final LF. The accepted forms are @X.Y@, @X.Ya@, @X.Y-rc@,
-- @X.Y-rcN@ and @next-X.Y@. Unknown suffixes, including a bare @master@, are
-- rejected rather than assigned a guessed release. Diagnostics retain at most
-- 64 chars.
parseVersion :: Text -> Either VersionError TmuxVersion
parseVersion input
  | Text.length input > 64 = invalid
  | otherwise = maybe invalid Right parsed
  where
    invalid = Left (MalformedVersion (Text.copy (Text.take 64 input)))
    line = fromMaybe input (Text.stripSuffix "\n" input)
    body = fromMaybe line (Text.stripPrefix "tmux " line)
    parsed = case Text.stripPrefix "next-" body of
      Just core -> do
        (major, minor, rest) <- components core
        guard (Text.null rest)
        pure (TmuxVersion major minor Development)
      Nothing -> do
        (major, minor, rest) <- components body
        TmuxVersion major minor <$> stage rest

    components value = do
      let (majorText, rest) = Text.breakOn "." value
      afterDot <- Text.stripPrefix "." rest
      let (minorText, suffixText) = Text.span asciiDigit afterDot
      major <- number majorText
      minor <- number minorText
      pure (major, minor, suffixText)

    stage suffix = case Text.unpack suffix of
      [] -> Just Release
      [c] | c >= 'a' && c <= 'z' -> Just (Patch c)
      _ | Just digits <- Text.stripPrefix "-rc" suffix -> candidate digits
      _ -> Nothing

    candidate digits
      | Text.null digits = Just (Candidate Nothing)
      | otherwise = do
          count <- number digits
          guard (count > 0)
          pure (Candidate (Just count))

    number value = case Text.uncons value of
      Nothing -> Nothing
      Just ('0', remaining) | not (Text.null remaining) -> Nothing
      Just _ | Text.all asciiDigit value -> readMaybe (Text.unpack value)
      _ -> Nothing

    asciiDigit c = c >= '0' && c <= '9'

-- | Render the release as tmux spells it, without the executable name or
-- newline. Parsing the result returns an equal value.
renderVersion :: TmuxVersion -> Text
renderVersion (TmuxVersion major minor stage) = case stage of
  Development -> "next-" <> numbers
  Candidate count -> numbers <> "-rc" <> maybe "" (Text.pack . show) count
  Release -> numbers
  Patch letter -> numbers <> Text.singleton letter
  where
    numbers = Text.pack (show major <> "." <> show minor)

-- | Admit every release at or above 3.3a, including intermediate releases,
-- newer releases and the development builds and candidates ranked above it.
-- Plain 3.3 and older releases fail. The check has no upper bound, so passing
-- it does not mean the project tested that release. Individual features need
-- their own capability checks; passing this check does not qualify an entire
-- release.
requireSupported :: TmuxVersion -> Either VersionError TmuxVersion
requireSupported version
  | version < mkRelease 3 3 (Just 'a') = Left (UnsupportedVersion version)
  | otherwise = Right version
