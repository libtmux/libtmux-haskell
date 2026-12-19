-- | Named entries in the tmux daemon's global or session environment, and pure
-- parsers for the @TMUX@ and @TMUX_PANE@ environment hints.
module LibTmux.Environment
  ( EnvironmentScope (..), EnvironmentVisibility (..), EnvironmentEntry (..)
  , TmuxEnvError (..), TmuxEnvHint (..), parseTmuxEnv, parseTmuxPaneEnv
  ) where

import Control.DeepSeq (NFData (rnf))
import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.ByteString.Char8 qualified as Ascii
import Data.Text.Encoding qualified as Utf8
import LibTmux.Id (IdError (..), PaneId, SessionId)
import LibTmux.Id qualified as Id
import LibTmux.Snapshot (SessionRef)
import System.OsPath.Posix (PosixPath)
import System.OsString.Posix qualified as Os

-- | Select the table itself. A session lookup does not fall back to global.
data EnvironmentScope = GlobalEnvironment | SessionEnvironment !SessionRef
  deriving stock (Eq, Show)

-- | Hidden entries are kept in tmux and omitted when it spawns processes.
data EnvironmentVisibility = Visible | Hidden
  deriving stock (Eq, Show)

instance NFData EnvironmentVisibility where
  rnf visibility = visibility `seq` ()

-- | Literal bytes or a removal marker. An empty value is present.
-- A removal marker stops an inherited value from reaching a new process.
data EnvironmentEntry
  = EnvironmentValue !EnvironmentVisibility !ByteString
  | EnvironmentRemoved !EnvironmentVisibility
  deriving stock (Eq)

-- | Why a raw @TMUX@ environment variable value could not be parsed.
data TmuxEnvError
  = EmptyTmuxEnv
  | InvalidTmuxEnv
  | InvalidTmuxEnvPid
  | InvalidTmuxEnvSession
  deriving stock (Eq, Show)

-- | Parsed fields from tmux's @socket_path,pid,session_idx@ @TMUX@ variable.
-- These are advisory hints from the process environment, not a live pin.
data TmuxEnvHint = TmuxEnvHint
  { tmuxSocketPath :: !PosixPath
  , tmuxServerPid :: !Integer
  , tmuxSessionId :: !(Maybe SessionId)
  }
  deriving stock (Eq, Show)

-- | Parse the @TMUX@ environment variable without IO. Splits from the right on
-- the last two commas so socket paths containing commas remain intact.
-- A session index of @-1@ yields 'Nothing'.
parseTmuxEnv :: ByteString -> Either TmuxEnvError TmuxEnvHint
parseTmuxEnv raw
  | Bytes.null raw = Left EmptyTmuxEnv
  | Bytes.elem 0 raw = Left InvalidTmuxEnv
  | otherwise = do
      (beforeSession, sessionBytes) <- splitLastComma InvalidTmuxEnv raw
      (socketBytes, pidBytes) <- splitLastComma InvalidTmuxEnv beforeSession
      if Bytes.null socketBytes
        then Left InvalidTmuxEnv
        else do
          pid <- parsePositiveDecimal InvalidTmuxEnvPid pidBytes
          session <- parseSessionField sessionBytes
          let socketPath = Os.fromBytestring socketBytes
          pure (TmuxEnvHint socketPath pid session)
  where
    splitLastComma err bytes =
      let (prefix, suffix) = Bytes.breakEnd (== 44) bytes
      in case Bytes.stripSuffix "," prefix of
        Just before -> Right (before, suffix)
        Nothing -> Left err

    parsePositiveDecimal err bytes
      | not (Bytes.null bytes)
        && Bytes.all isAsciiDigit bytes
        && Bytes.head bytes /= 48
        , Just (value, "") <- Ascii.readInteger bytes
        , value > 0 = Right value
      | otherwise = Left err

    parseSessionField "-1" = Right Nothing
    parseSessionField bytes
      | not (Bytes.null bytes)
        && Bytes.all isAsciiDigit bytes
        && (bytes == "0" || Bytes.head bytes /= 48)
        , Right decoded <- Utf8.decodeUtf8' bytes
        , Right sessionId <- Id.parseSessionId ("$" <> decoded) = Right (Just sessionId)
      | otherwise = Left InvalidTmuxEnvSession

    isAsciiDigit byte = byte >= 48 && byte <= 57

-- | Parse the @TMUX_PANE@ environment variable into a checked 'PaneId'.
parseTmuxPaneEnv :: ByteString -> Either IdError PaneId
parseTmuxPaneEnv raw = case Utf8.decodeUtf8' raw of
  Left _ -> Left (InvalidId '%' "")
  Right text -> Id.parsePaneId text
