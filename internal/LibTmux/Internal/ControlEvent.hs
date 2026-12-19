-- | Pure parser for tmux control-mode notifications (tmux 3.3a through 3.8).
-- Unrecognized or malformed @%@ notifications keep their exact native bytes in
-- 'UnknownNotification'.
module LibTmux.Internal.ControlEvent
  ( ControlEvent (..)
  , parseControlNotification
  , unescapeControlOutput
  ) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.ByteString.Char8 qualified as Ascii
import Data.Text.Encoding qualified as Utf8
import Data.Word (Word64, Word8)
import LibTmux.Id
  ( PaneId, SessionId, WindowId, parsePaneId, parseSessionId, parseWindowId )
import LibTmux.Value (WindowIndex, mkWindowIndex)

-- | Typed control-mode event covering tmux 3.3a through 3.8 notifications.
-- Pane output payloads are octal-unescaped to native bytes. Unknown or
-- malformed notifications keep their exact raw line in 'UnknownNotification'.
-- Omits 'Show' to avoid logging raw terminal output bytes.
data ControlEvent
  = PaneOutput !PaneId !ByteString
  | ExtendedPaneOutput !PaneId !Word64 !ByteString
  | WindowAdd !WindowId
  | UnlinkedWindowAdd !WindowId
  | WindowClose !WindowId
  | UnlinkedWindowClose !WindowId
  | WindowRenamed !WindowId !ByteString
  | UnlinkedWindowRenamed !WindowId !ByteString
  | WindowPaneChanged !WindowId !PaneId
  | LayoutChange !WindowId !ByteString !ByteString !ByteString
  | SessionChanged !SessionId !ByteString
  | SessionRenamed !SessionId !ByteString
  | SessionWindowChanged !SessionId !WindowId
  | SessionsChanged
  | ClientSessionChanged !ByteString !SessionId !ByteString
  | ClientDetached !ByteString
  | PaneModeChanged !PaneId
  | PasteBufferChanged !ByteString
  | PasteBufferDeleted !ByteString
  | PanePaused !PaneId
  | PaneContinued !PaneId
  -- | @%subscription-changed name session window index pane : value@.
  | SubscriptionChanged !ByteString !SessionId !(Maybe WindowId) !(Maybe WindowIndex) !(Maybe PaneId) !ByteString
  -- | Server diagnostic from @%message text@.
  | ServerMessage !ByteString
  -- | Configuration error reported by @%config-error text@.
  | ConfigError !ByteString
  | UnknownNotification !ByteString
  | UnframedOutput !ByteString
  deriving stock (Eq)

-- | Parse one unsolicited @%@ notification line into a typed 'ControlEvent'.
-- Any unknown verb or malformed operand preserves the exact input bytes in
-- 'UnknownNotification'.
parseControlNotification :: ByteString -> ControlEvent
parseControlNotification line
  | line == "%sessions-changed" = SessionsChanged
  | Just rest <- Bytes.stripPrefix "%output " line
  , Just (rawPane, payload) <- splitOnce rest
  , Just pane <- parsePane rawPane
  , Just bytes <- unescapeControlOutput payload =
      PaneOutput pane bytes
  | Just rest <- Bytes.stripPrefix "%extended-output " line
  , Just (rawPane, afterPane) <- splitOnce rest
  , Just pane <- parsePane rawPane
  , Just (rawAge, afterAge) <- splitOnce afterPane
  , Just age <- parseWord64 rawAge
  , Just payload <- stripExtendedHeader afterAge
  , Just bytes <- unescapeControlOutput payload =
      ExtendedPaneOutput pane age bytes
  | Just rest <- Bytes.stripPrefix "%subscription-changed " line
  , Just (name, afterName) <- splitOnce rest
  , not (Bytes.null name)
  , Just (rawSession, afterSession) <- splitOnce afterName
  , Just session <- parseSession rawSession
  , Just (rawWindow, afterWindow) <- splitOnce afterSession
  , Just mWindow <- parseOptionalWindow rawWindow
  , Just (rawIndex, afterIndex) <- splitOnce afterWindow
  , Just mIndex <- parseOptionalWindowIndex rawIndex
  , Just (rawPane, afterPane) <- splitOnce afterIndex
  , Just mPane <- parseOptionalPane rawPane
  , Just value <- Bytes.stripPrefix ": " afterPane =
      SubscriptionChanged name session mWindow mIndex mPane value
  | Just msg <- Bytes.stripPrefix "%message " line =
      ServerMessage msg
  | Just err <- Bytes.stripPrefix "%config-error " line =
      ConfigError err
  | Just rawWindow <- Bytes.stripPrefix "%window-add " line
  , Just window <- parseWindow rawWindow =
      WindowAdd window
  | Just rawWindow <- Bytes.stripPrefix "%unlinked-window-add " line
  , Just window <- parseWindow rawWindow =
      UnlinkedWindowAdd window
  | Just rawWindow <- Bytes.stripPrefix "%window-close " line
  , Just window <- parseWindow rawWindow =
      WindowClose window
  | Just rawWindow <- Bytes.stripPrefix "%unlinked-window-close " line
  , Just window <- parseWindow rawWindow =
      UnlinkedWindowClose window
  | Just rest <- Bytes.stripPrefix "%window-renamed " line
  , Just (rawWindow, label) <- splitOnce rest
  , Just window <- parseWindow rawWindow =
      WindowRenamed window label
  | Just rest <- Bytes.stripPrefix "%unlinked-window-renamed " line
  , Just (rawWindow, label) <- splitOnce rest
  , Just window <- parseWindow rawWindow =
      UnlinkedWindowRenamed window label
  | Just rest <- Bytes.stripPrefix "%window-pane-changed " line
  , Just (rawWindow, rawPane) <- splitOnce rest
  , Just window <- parseWindow rawWindow
  , Just pane <- parsePane rawPane =
      WindowPaneChanged window pane
  | Just rest <- Bytes.stripPrefix "%layout-change " line
  , Just (rawWindow, afterWindow) <- splitOnce rest
  , Just window <- parseWindow rawWindow
  , Just (layout, afterLayout) <- splitOnce afterWindow
  , not (Bytes.null layout)
  , Just (visible, flags) <- splitOnce afterLayout
  , not (Bytes.null visible)
  , not (Bytes.elem 32 flags) =
      LayoutChange window layout visible flags
  | Just rest <- Bytes.stripPrefix "%session-changed " line
  , Just (rawSession, name) <- splitOnce rest
  , Just session <- parseSession rawSession =
      SessionChanged session name
  | Just rest <- Bytes.stripPrefix "%session-renamed " line
  , Just (rawSession, name) <- splitOnce rest
  , Just session <- parseSession rawSession =
      SessionRenamed session name
  | Just rest <- Bytes.stripPrefix "%session-window-changed " line
  , Just (rawSession, rawWindow) <- splitOnce rest
  , Just session <- parseSession rawSession
  , Just window <- parseWindow rawWindow =
      SessionWindowChanged session window
  | Just rest <- Bytes.stripPrefix "%client-session-changed " line
  , Just (client, afterClient) <- splitOnce rest
  , not (Bytes.null client)
  , Just (rawSession, name) <- splitOnce afterClient
  , Just session <- parseSession rawSession =
      ClientSessionChanged client session name
  | Just client <- Bytes.stripPrefix "%client-detached " line
  , not (Bytes.null client)
  , not (Bytes.elem 32 client) =
      ClientDetached client
  | Just rawPane <- Bytes.stripPrefix "%pane-mode-changed " line
  , Just pane <- parsePane rawPane =
      PaneModeChanged pane
  | Just name <- Bytes.stripPrefix "%paste-buffer-changed " line
  , not (Bytes.null name) =
      PasteBufferChanged name
  | Just name <- Bytes.stripPrefix "%paste-buffer-deleted " line
  , not (Bytes.null name) =
      PasteBufferDeleted name
  | Just rawPane <- Bytes.stripPrefix "%pause " line
  , Just pane <- parsePane rawPane =
      PanePaused pane
  | Just rawPane <- Bytes.stripPrefix "%continue " line
  , Just pane <- parsePane rawPane =
      PaneContinued pane
  | otherwise = UnknownNotification line

-- | Decode tmux control-mode octal escapes (@\\000@ through @\\377@) back to
-- native bytes. Returns 'Nothing' on a truncated, non-octal, or out-of-range
-- escape sequence.
unescapeControlOutput :: ByteString -> Maybe ByteString
unescapeControlOutput = go []
  where
    go chunks input = case Bytes.break (== 92) input of
      (literal, rest) -> case Bytes.uncons rest of
        Nothing ->
          let allChunks = if Bytes.null literal then chunks else literal : chunks
          in Just (Bytes.concat (reverse allChunks))
        Just (_, afterSlash) -> do
          (d1, r1) <- Bytes.uncons afterSlash
          (d2, r2) <- Bytes.uncons r1
          (d3, r3) <- Bytes.uncons r2
          byte <- decodeOctal d1 d2 d3
          let nextChunks = Bytes.singleton byte :
                (if Bytes.null literal then chunks else literal : chunks)
          go nextChunks r3

decodeOctal :: Word8 -> Word8 -> Word8 -> Maybe Word8
decodeOctal a b c
  | isOct a && isOct b && isOct c
  , let value = (fromIntegral (a - 48) :: Int) * 64
          + fromIntegral (b - 48) * 8
          + fromIntegral (c - 48)
  , value <= 255 = Just (fromIntegral value)
  | otherwise = Nothing
  where
    isOct byte = byte >= 48 && byte <= 55

splitOnce :: ByteString -> Maybe (ByteString, ByteString)
splitOnce bytes = case Bytes.break (== 32) bytes of
  (before, rest) -> case Bytes.uncons rest of
    Nothing -> Nothing
    Just (_, after) -> Just (before, after)

parseSession :: ByteString -> Maybe SessionId
parseSession bytes = case Utf8.decodeUtf8' bytes of
  Right text -> either (const Nothing) Just (parseSessionId text)
  Left _ -> Nothing

parseWindow :: ByteString -> Maybe WindowId
parseWindow bytes = case Utf8.decodeUtf8' bytes of
  Right text -> either (const Nothing) Just (parseWindowId text)
  Left _ -> Nothing

parsePane :: ByteString -> Maybe PaneId
parsePane bytes = case Utf8.decodeUtf8' bytes of
  Right text -> either (const Nothing) Just (parsePaneId text)
  Left _ -> Nothing

stripExtendedHeader :: ByteString -> Maybe ByteString
stripExtendedHeader input = case Bytes.stripPrefix ": " input of
  Just payload -> Just payload
  Nothing -> case splitOnce input of
    Just (token, rest) | not (Bytes.null token) -> stripExtendedHeader rest
    _ -> Nothing

parseOptionalWindow :: ByteString -> Maybe (Maybe WindowId)
parseOptionalWindow "-" = Just Nothing
parseOptionalWindow raw = Just <$> parseWindow raw

parseOptionalWindowIndex :: ByteString -> Maybe (Maybe WindowIndex)
parseOptionalWindowIndex "-" = Just Nothing
parseOptionalWindowIndex raw = do
  num <- parseWord64 raw
  either (const Nothing) (Just . Just) (mkWindowIndex (toInteger num))

parseOptionalPane :: ByteString -> Maybe (Maybe PaneId)
parseOptionalPane "-" = Just Nothing
parseOptionalPane raw = Just <$> parsePane raw

parseWord64 :: ByteString -> Maybe Word64
parseWord64 bytes
  | Bytes.null bytes = Nothing
  | not (Bytes.all (\b -> b >= 48 && b <= 57) bytes) = Nothing
  | otherwise = case Ascii.readInteger bytes of
      Just (value, "") | value >= 0 && value <= toInteger (maxBound :: Word64) ->
        Just (fromInteger value)
      _ -> Nothing
