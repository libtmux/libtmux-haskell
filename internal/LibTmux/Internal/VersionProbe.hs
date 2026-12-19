-- | Observe the daemon version without running command hooks or a shell.
-- A nonce-qualified non-command is expanded by @run-shell -C@ and returned
-- in its parse error. Success or any unrelated diagnostic supplies no evidence.
module LibTmux.Internal.VersionProbe
  ( ProbeError (..), formatArguments, decodeFormatProbe, versionArguments, legacyVersionArguments, decodeVersionProbe ) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Text.Encoding qualified as Utf8
import LibTmux.Internal.Frame qualified as F
import LibTmux.Version qualified as V

-- | 'UnexpectedProbeReply' keeps the client's exit status and at most 512
-- bytes of stderr when a probe reply does not match the expected error form
-- (for example, when a version-manager shim or non-tmux binary is selected).
data ProbeError
  = UnexpectedProbeReply !(Maybe Int) !ByteString | InvalidProbeFrame !F.FrameError
  | InvalidProbeEncoding | InvalidProbeVersion !V.VersionError
  | LegacyProbeRequired | IncompatibleClientProtocol
  deriving stock (Eq, Show)

formatArguments :: F.Nonce -> [ByteString] -> ByteString -> [ByteString]
formatArguments nonce target format =
  ["run-shell", "-C"] <> target <> [F.scalarFormat nonce format]

decodeFormatProbe :: F.Nonce -> Maybe Int -> ByteString -> ByteString -> Either ProbeError ByteString
decodeFormatProbe = decodeProbe ["unknown command: "]

decodeProbe :: [ByteString] -> F.Nonce -> Maybe Int -> ByteString -> ByteString -> Either ProbeError ByteString
decodeProbe prefixes nonce status output diagnostic
  | status /= Just 1 || not (Bytes.null output) || Bytes.length diagnostic > 512 = unexpected
  | otherwise = do
      framed <- maybe unexpected Right (listToMaybe (mapMaybe (`Bytes.stripPrefix` diagnostic) prefixes))
      either (Left . InvalidProbeFrame) Right (F.decodeScalar nonce 64 framed)
  where
    unexpected = Left (unexpectedReply status diagnostic)

unexpectedReply :: Maybe Int -> ByteString -> ProbeError
unexpectedReply status diagnostic = UnexpectedProbeReply status (Bytes.copy (Bytes.take 512 diagnostic))

versionArguments :: F.Nonce -> [ByteString]
versionArguments nonce = formatArguments nonce [] "#{version}"

-- Older daemons expand an unknown option name and fail before the after-hook.
legacyVersionArguments :: F.Nonce -> [ByteString]
legacyVersionArguments nonce = ["show-options", "-g", F.scalarFormat nonce "#{version}"]

decodeVersionProbe :: F.Nonce -> Maybe Int -> ByteString -> ByteString -> Either ProbeError V.TmuxVersion
decodeVersionProbe nonce status output diagnostic
  | status == Just 1 && Bytes.null output && diagnostic == "server version is too old for client\n" =
      Left IncompatibleClientProtocol
  | status == Just 1 && Bytes.null output && diagnostic == "usage: run-shell [-b] [-t target-pane] shell-command\n" =
      Left LegacyProbeRequired
  | otherwise = decode
  where
    decode = do
      payload <- decodeProbe ["invalid option: ", "unknown command: "] nonce status output diagnostic
      text <- either (const (Left InvalidProbeEncoding)) Right (Utf8.decodeUtf8' payload)
      version <- either (Left . InvalidProbeVersion) Right (V.parseVersion text)
      if Utf8.encodeUtf8 (V.renderVersion version) == payload
        then Right version
        else Left (unexpectedReply status diagnostic)
